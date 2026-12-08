defmodule Comma.Admin.AccountDeletionStatus do
  @moduledoc """
  Read-only Admin projection unifying pre-deletion eligibility, durable 4-stage
  erasure completion, required manual checks, and sanitized summary-only GDPR
  reply drafts (`Comma.GdprReply`).

  Adds no database tables or domain entities: every read is a primary-key lookup
  or bounded leading-index `EXISTS` across `comma_users`, `comma_workspaces`,
  `comma_external_operations`, `billing_core`, `salix_cutover_markers`, and
  `salix_tenant_purge_queue`.
  """

  import Ecto.Query

  alias Comma.{AccountDeletion, Analytics, GdprReply, Repo}
  alias Comma.Data.{ExternalOperation, Workspace, WorkspaceMembership}
  alias SalixStore.{CutoverMarkers, TenantPurgeQueue}

  @spec get(String.t()) :: {:ok, map()} | {:error, :not_found}
  def get(user_id) when is_binary(user_id) and user_id != "" do
    with {:ok, preflight} <- AccountDeletion.preflight(user_id) do
      personal_workspaces =
        Repo.all(
          from(w in Workspace,
            where: w.owner_user_id == ^user_id and w.kind != "team",
            order_by: [asc: w.id]
          )
        )

      has_team_memberships? = team_memberships?(user_id)

      billing_account_ids =
        personal_workspaces
        |> Enum.map(& &1.billing_owner_id)
        |> Enum.filter(&(is_binary(&1) and &1 != ""))
        |> Enum.uniq()

      billing = billing_facts(billing_account_ids)
      salix_store_available? = salix_repo_available?()

      blob_backfill_complete? =
        if salix_store_available? do
          safe_blob_backfill_complete?()
        else
          :unknown
        end

      capabilities = %{
        "posthog_person_deletion_configured" => Analytics.person_deletion_configured?(),
        "blob_backfill_complete" => blob_backfill_complete? == true
      }

      if preflight["user_status"] != "deleted" do
        manual_checks =
          []
          |> maybe_append(
            not capabilities["posthog_person_deletion_configured"],
            "posthog_console_delete"
          )
          |> maybe_append(billing.has_stripe_customer == true, "stripe_customer")
          |> maybe_append(billing.status != "known", "billing_records_unknown")
          |> maybe_append(blob_backfill_complete? != true, "blob_backfill_incomplete")
          |> maybe_append(not salix_store_available?, "salix_store_unavailable")

        {:ok,
         %{
           "user_id" => user_id,
           "user_status" => preflight["user_status"],
           "user_kind" => preflight["user_kind"],
           "deletion_scheduled_at" => preflight["deletion_scheduled_at"],
           "eligible_for_immediate_deletion" => preflight["eligible_for_immediate_deletion"],
           "blockers" => preflight["blockers"],
           "personal_workspace_count" => length(personal_workspaces),
           "has_team_memberships" => has_team_memberships?,
           "billing_status" => billing.status,
           "has_paid_billing" => billing.has_paid_billing,
           "has_stripe_customer" => billing.has_stripe_customer,
           "erasure_capabilities" => capabilities,
           "overall_status" => "not_deleted",
           "stages" => %{
             "comma_db" => %{"status" => "not_started"},
             "account_deletion_operation" => %{"status" => "not_started"},
             "salix_tenant_erasure" => %{"status" => "not_started", "tenants" => []},
             "clickhouse_purge" => %{"status" => "not_started", "tenants" => []}
           },
           "manual_checks_required" => manual_checks,
           "ready_for_completion_reply" => false,
           "completion_blocked_reasons" => ["not_deleted"],
           "reply_drafts" => %{
             "acknowledgement" => GdprReply.acknowledgement(),
             "completion" => nil
           }
         }}
      else
        build_deleted_status(
          user_id,
          preflight,
          personal_workspaces,
          has_team_memberships?,
          billing,
          capabilities,
          salix_store_available?,
          blob_backfill_complete?
        )
      end
    end
  end

  def get(_user_id), do: {:error, :not_found}

  defp build_deleted_status(
         user_id,
         preflight,
         personal_workspaces,
         has_team_memberships?,
         billing,
         capabilities,
         salix_store_available?,
         blob_backfill_complete?
       ) do
    op = Repo.get(ExternalOperation, "op_account_deletion_" <> user_id)

    op_workspace_ids =
      case op do
        %ExternalOperation{metadata: %{"workspace_ids" => ids}} when is_list(ids) -> ids
        _ -> []
      end

    tracked_workspaces = load_tracked_workspaces(personal_workspaces, op_workspace_ids)

    comma_db = comma_db_stage(user_id, personal_workspaces)
    op_stage = operation_stage(op)

    {salix_stage, clickhouse_stage} =
      salix_and_clickhouse_stages(tracked_workspaces, op_stage["status"], salix_store_available?)

    overall =
      compute_overall_status(
        comma_db["status"],
        op_stage["status"],
        salix_stage["status"],
        clickhouse_stage["status"]
      )

    posthog_deleted? = op_stage["posthog_person_deleted"] == true

    has_salix_tenants? =
      Enum.any?(tracked_workspaces, &(is_binary(&1.salix_tenant_id) and &1.salix_tenant_id != ""))

    manual_checks =
      []
      |> maybe_append(not posthog_deleted?, "posthog_console_delete")
      |> maybe_append(billing.has_stripe_customer == true, "stripe_customer")
      |> maybe_append(billing.status != "known", "billing_records_unknown")
      |> maybe_append(
        has_salix_tenants? and blob_backfill_complete? != true,
        "blob_backfill_incomplete"
      )
      |> maybe_append(
        has_salix_tenants? and not salix_store_available?,
        "salix_store_unavailable"
      )

    blocked_reasons =
      []
      |> maybe_append(overall != "completed", "erasure_" <> overall)
      |> Kernel.++(manual_checks)
      |> Enum.uniq()

    ready? = blocked_reasons == []

    # Once all 4 automated erasure stages are completed and billing facts are
    # known, expose the sanitized summary draft so operators handling accounts
    # with manual pre-send checks (e.g. Stripe customer verification or legacy
    # PostHog console cleanup) can still use the draft after completing those
    # checks, while `ready_for_completion_reply` stays `false` until cleared.
    completion_draft =
      if overall == "completed" and billing.status == "known" do
        GdprReply.completion(
          has_paid_billing: billing.has_paid_billing == true,
          has_team_memberships: has_team_memberships?
        )
      else
        nil
      end

    {:ok,
     %{
       "user_id" => user_id,
       "user_status" => preflight["user_status"],
       "user_kind" => preflight["user_kind"],
       "deletion_scheduled_at" => preflight["deletion_scheduled_at"],
       "eligible_for_immediate_deletion" => false,
       "blockers" => preflight["blockers"],
       "personal_workspace_count" => length(tracked_workspaces),
       "has_team_memberships" => has_team_memberships?,
       "billing_status" => billing.status,
       "has_paid_billing" => billing.has_paid_billing,
       "has_stripe_customer" => billing.has_stripe_customer,
       "erasure_capabilities" => capabilities,
       "overall_status" => overall,
       "stages" => %{
         "comma_db" => comma_db,
         "account_deletion_operation" => op_stage,
         "salix_tenant_erasure" => salix_stage,
         "clickhouse_purge" => clickhouse_stage
       },
       "manual_checks_required" => manual_checks,
       "ready_for_completion_reply" => ready?,
       "completion_blocked_reasons" => blocked_reasons,
       "reply_drafts" => %{
         "acknowledgement" => GdprReply.acknowledgement(),
         "completion" => completion_draft
       }
     }}
  end

  defp load_tracked_workspaces(personal_workspaces, op_workspace_ids) do
    existing_by_id = Map.new(personal_workspaces, &{&1.id, &1})

    missing_ids =
      op_workspace_ids
      |> Enum.filter(&(is_binary(&1) and not Map.has_key?(existing_by_id, &1)))
      |> Enum.uniq()

    extra =
      if missing_ids == [] do
        []
      else
        Repo.all(from(w in Workspace, where: w.id in ^missing_ids, order_by: [asc: w.id]))
      end

    (personal_workspaces ++ extra)
    |> Enum.uniq_by(& &1.id)
    |> Enum.sort_by(& &1.id)
  end

  defp comma_db_stage(user_id, personal_workspaces) do
    sessions_remaining? =
      Repo.exists?(from(s in "comma_auth_sessions", where: s.user_id == ^user_id))

    identities_remaining? =
      Repo.exists?(from(i in "comma_user_identities", where: i.user_id == ^user_id))

    active_personal_ws_remaining? =
      Enum.any?(personal_workspaces, &(&1.status != "deleted"))

    status =
      if sessions_remaining? or identities_remaining? or active_personal_ws_remaining? do
        "incomplete"
      else
        "completed"
      end

    %{
      "status" => status,
      "sessions_remaining" => sessions_remaining?,
      "identities_remaining" => identities_remaining?,
      "active_personal_workspaces_remaining" => active_personal_ws_remaining?
    }
  end

  defp operation_stage(nil) do
    %{
      "status" => "not_started",
      "operation_id" => nil,
      "attempt" => 0,
      "last_error_class" => nil,
      "finished_at" => nil,
      "posthog_person_deleted" => false
    }
  end

  defp operation_stage(%ExternalOperation{} = op) do
    evidence = get_in(op.metadata || %{}, ["terminal_evidence"]) || %{}

    %{
      "status" => op.status,
      "operation_id" => op.operation_id,
      "attempt" => op.attempt,
      "last_error_class" => op.last_error_class,
      "finished_at" => iso(op.finished_at),
      "posthog_person_deleted" => evidence["posthog_person_deleted"] == true
    }
  end

  defp salix_and_clickhouse_stages(_workspaces, _op_status, false) do
    {
      %{"status" => "unknown", "tenants" => []},
      %{"status" => "unknown", "tenants" => []}
    }
  end

  defp salix_and_clickhouse_stages(workspaces, op_status, true) do
    {unhandled_non_standard, standard_with_tenant} =
      workspaces
      |> Enum.filter(&(is_binary(&1.salix_tenant_id) and &1.salix_tenant_id != ""))
      |> Enum.split_with(&(&1.kind != "standard"))

    tenant_ids =
      standard_with_tenant
      |> Enum.map(& &1.salix_tenant_id)
      |> Enum.uniq()
      |> Enum.sort()

    cond do
      unhandled_non_standard != [] ->
        unhandled =
          Enum.map(unhandled_non_standard, fn w ->
            %{
              "tenant_id" => w.salix_tenant_id,
              "workspace_kind" => w.kind,
              "status" => "incomplete"
            }
          end)

        {
          %{"status" => "incomplete", "tenants" => unhandled},
          %{"status" => "incomplete", "tenants" => unhandled}
        }

      tenant_ids == [] ->
        status = if op_status == "succeeded", do: "completed", else: "not_started"
        {%{"status" => status, "tenants" => []}, %{"status" => status, "tenants" => []}}

      true ->
        rows =
          Enum.map(tenant_ids, fn tenant_id ->
            {salix_st, ch_st, detail} = classify_purge_row(TenantPurgeQueue.get(tenant_id))
            {tenant_id, salix_st, ch_st, detail}
          end)

        salix_statuses = Enum.map(rows, fn {_tid, st, _ch, _d} -> st end)
        ch_statuses = Enum.map(rows, fn {_tid, _st, ch, _d} -> ch end)

        salix_tenants =
          Enum.map(rows, fn {tid, st, _ch, d} ->
            Map.merge(%{"tenant_id" => tid, "status" => st}, d.salix)
          end)

        ch_tenants =
          Enum.map(rows, fn {tid, _st, ch, d} ->
            Map.merge(%{"tenant_id" => tid, "status" => ch}, d.clickhouse)
          end)

        {
          %{"status" => aggregate_stage_status(salix_statuses), "tenants" => salix_tenants},
          %{"status" => aggregate_stage_status(ch_statuses), "tenants" => ch_tenants}
        }
    end
  end

  defp classify_purge_row(nil) do
    {"not_started", "not_started", %{salix: %{}, clickhouse: %{}}}
  end

  defp classify_purge_row(%TenantPurgeQueue{status: "failed"} = row) do
    detail = %{
      salix: %{"pass" => row.pass, "last_error" => row.last_error},
      clickhouse: %{
        "pass" => row.pass,
        "attempts" => row.attempts,
        "last_error" => row.last_error
      }
    }

    {"failed", "failed", detail}
  end

  defp classify_purge_row(%TenantPurgeQueue{pass: 0} = row) do
    detail = %{
      salix: %{"pass" => 0, "phase1_completed_at" => iso(row.phase1_completed_at)},
      clickhouse: %{"pass" => 0}
    }

    {"in_progress", "waiting_for_salix", detail}
  end

  defp classify_purge_row(%TenantPurgeQueue{status: "completed"} = row) do
    detail = %{
      salix: %{"pass" => row.pass, "phase1_completed_at" => iso(row.phase1_completed_at)},
      clickhouse: %{
        "pass" => row.pass,
        "attempts" => row.attempts,
        "completed_at" => iso(row.completed_at)
      }
    }

    {"completed", "completed", detail}
  end

  defp classify_purge_row(%TenantPurgeQueue{} = row) do
    detail = %{
      salix: %{"pass" => row.pass, "phase1_completed_at" => iso(row.phase1_completed_at)},
      clickhouse: %{
        "pass" => row.pass,
        "queue_status" => row.status,
        "attempts" => row.attempts
      }
    }

    {"completed", "in_progress", detail}
  end

  defp aggregate_stage_status(statuses) do
    cond do
      Enum.any?(statuses, &(&1 == "failed")) -> "failed"
      Enum.any?(statuses, &(&1 == "incomplete")) -> "incomplete"
      Enum.all?(statuses, &(&1 == "completed")) -> "completed"
      Enum.all?(statuses, &(&1 == "not_started")) -> "not_started"
      Enum.all?(statuses, &(&1 == "waiting_for_salix")) -> "waiting_for_salix"
      true -> "in_progress"
    end
  end

  defp compute_overall_status(comma_db, op_status, salix_status, ch_status) do
    all = [comma_db, op_status, salix_status, ch_status]

    cond do
      Enum.any?(all, &(&1 in ["failed", "terminal_failed"])) ->
        "failed"

      comma_db == "completed" and op_status == "succeeded" and
        salix_status == "completed" and ch_status == "completed" ->
        "completed"

      true ->
        "in_progress"
    end
  end

  defp team_memberships?(user_id) do
    Repo.exists?(from(w in Workspace, where: w.owner_user_id == ^user_id and w.kind == "team")) or
      Repo.exists?(
        from(m in WorkspaceMembership,
          join: w in Workspace,
          on: w.id == m.workspace_id,
          where: m.user_id == ^user_id and w.kind == "team"
        )
      )
  end

  defp billing_facts([]),
    do: %{status: "known", has_paid_billing: false, has_stripe_customer: false}

  defp billing_facts(billing_account_ids) do
    if SystemsRuntime.Proc.whereis(BillingCore.Repo) != nil do
      %{rows: [[paid?]]} =
        Ecto.Adapters.SQL.query!(
          BillingCore.Repo,
          """
          SELECT
            EXISTS (SELECT 1 FROM billing_subscriptions WHERE billing_account_id = ANY($1))
            OR EXISTS (SELECT 1 FROM billing_one_time_purchases WHERE billing_account_id = ANY($1))
            OR EXISTS (SELECT 1 FROM billing_m2square_orders WHERE billing_account_id = ANY($1))
          """,
          [billing_account_ids]
        )

      %{rows: [[stripe?]]} =
        Ecto.Adapters.SQL.query!(
          BillingCore.Repo,
          """
          SELECT EXISTS (
            SELECT 1
            FROM billing_provider_customers
            WHERE billing_account_id = ANY($1)
              AND provider = 'stripe'
          )
          """,
          [billing_account_ids]
        )

      %{status: "known", has_paid_billing: paid? == true, has_stripe_customer: stripe? == true}
    else
      %{status: "unknown", has_paid_billing: nil, has_stripe_customer: nil}
    end
  rescue
    _exception -> %{status: "unknown", has_paid_billing: nil, has_stripe_customer: nil}
  catch
    :exit, _reason -> %{status: "unknown", has_paid_billing: nil, has_stripe_customer: nil}
  end

  defp salix_repo_available?, do: SystemsRuntime.Proc.whereis(SalixStore.Repo) != nil

  defp safe_blob_backfill_complete? do
    CutoverMarkers.completed_cleanly?(CutoverMarkers.forwarded_blob_isolation_marker())
  rescue
    _exception -> :unknown
  catch
    :exit, _reason -> :unknown
  end

  defp maybe_append(list, true, item), do: list ++ [item]
  defp maybe_append(list, false, _item), do: list

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
end
