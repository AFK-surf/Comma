defmodule Comma.Admin.Organizations do
  @moduledoc """
  Comma Admin read projection of Comma for Teams Organizations for platform
  operations: identity and topology from CFT (`Comma.Ports.CftBridge`), the
  Team Workspace flag (`Comma.TeamWorkspaces.Availability`), and billing,
  pool, and pool-window facts from `BillingCore`. It adds no entity and
  writes nothing.

  CFT owns the Organization: when it cannot be reached, every read fails
  closed with `{:error, :bft_subsystem_unavailable}`. When billing cannot be
  read, the Organization still shows with `billing_unavailable: true` and no
  billing or pool figures.

  Monthly pool grants that Comma Admin issued carry the allocation key
  `comma_admin:<command_id>:YYYY-MM`, where `command_id` is the
  `Comma.Admin.AuditEvent` of the grant (`grant_org_monthly_pool`).
  """

  import Ecto.Query

  alias BillingCore.{TeamsAccess, TeamWorkspacePools}
  alias Comma.Accounts.User
  alias Comma.Admin.AuditEvent
  alias Comma.Ports.CftBridge
  alias Comma.Repo
  alias Comma.TeamWorkspaces.Availability

  @grant_action "grant_org_monthly_pool"
  @void_action "void_org_monthly_pool"
  @target_type "organization"
  @manual_ref_root "comma_admin"
  @past_windows 12
  @upcoming_windows 36
  @lookup_limit 8

  def grant_action, do: @grant_action
  def void_action, do: @void_action
  def target_type, do: @target_type

  @doc "The allocation key prefix of the monthly pool grant of Admin command `command_id`."
  @spec manual_ref_prefix(String.t()) :: String.t()
  def manual_ref_prefix(command_id) when is_binary(command_id),
    do: "#{@manual_ref_root}:#{command_id}"

  @doc "Whether `command_id` is a succeeded Admin monthly pool grant of Organization `org_id`."
  @spec grant_command?(String.t(), String.t()) :: boolean()
  def grant_command?(org_id, command_id) when is_binary(org_id) and is_binary(command_id) do
    Repo.exists?(
      from(event in AuditEvent,
        where:
          event.id == ^command_id and event.action == @grant_action and
            event.target_type == @target_type and event.target_id == ^org_id and
            event.outcome == "succeeded"
      )
    )
  end

  @doc """
  One page of Organizations (`q`, `cursor`, `limit`), each with its counts,
  Team Workspace flag, billing summary, and pool summary. Billing is read
  once for the page.
  """
  @spec list(keyword()) :: {:ok, map()} | {:error, term()}
  def list(opts \\ []) do
    params = %{
      q: Keyword.get(opts, :q),
      cursor: Keyword.get(opts, :cursor),
      limit: Keyword.get(opts, :limit)
    }

    with {:ok, %{orgs: orgs, next_cursor: next_cursor}} <-
           CftBridge.list_orgs_for_admin(params) do
      billing =
        case TeamWorkspacePools.admin_org_billing_summaries(orgs) do
          {:ok, summaries} -> summaries
          {:error, _reason} -> :unavailable
        end

      {:ok,
       %{
         "data" => Enum.map(orgs, &list_item(&1, billing)),
         "next_cursor" => next_cursor,
         "has_more" => not is_nil(next_cursor)
       }}
    end
  end

  @doc """
  The full operational view of one Organization: identity, counts, Team
  Workspace flag, billing coverage, pool snapshot, pool windows (at most
  #{@past_windows} ended and #{@upcoming_windows} current or upcoming), every
  Admin monthly grant batch of the org over all of its months, and whether a
  monthly pool grant is allowed now. The billing account is the one CFT
  records for the org, checked against billing's ownership
  (`TeamWorkspacePools.resolve_admin_org_billing_account/3`).
  """
  @spec get(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get(org_id, opts \\ []) when is_binary(org_id) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)

    with {:ok, org} <- CftBridge.get_org_for_admin(org_id) do
      billing = detail_billing(org, now)

      {:ok,
       %{
         "organization" =>
           org
           |> public_org()
           |> Map.merge(%{
             "updated_at" => iso8601(org[:updated_at]),
             "cft_console_url" => org[:cft_console_url]
           }),
         "counts" => public_counts(org.counts),
         "team_workspaces_visibility" => visibility(org.id),
         "billing" => billing.billing,
         "pool" => billing.pool,
         "pool_windows" => billing.windows,
         "pool_grant_batches" => billing.batches,
         "monthly_pool_grant_eligibility" => eligibility(billing)
       }}
    end
  end

  @doc """
  Whether Organization `org` (as `CftBridge.get_org_for_admin/1` answers)
  still pays through a valid `unlimited_metered` grant: its Agent Swarms get
  no always-on seat until it is cut over to its pool. False when billing
  names no account of the org (as `get/2` shows it), nil when billing
  cannot answer.
  """
  @spec legacy_unlimited(map(), DateTime.t()) :: boolean() | nil
  def legacy_unlimited(org, now \\ SystemsClock.utc_now()) do
    case TeamWorkspacePools.resolve_admin_org_billing_account(org.id, org.billing_account_id) do
      {:ok, account_id} -> TeamWorkspacePools.unlimited_metered_account?(account_id, now)
      {:error, _reason} -> false
    end
  rescue
    _ -> nil
  catch
    _kind, _reason -> nil
  end

  @doc """
  At most #{@lookup_limit} Organizations a search term names, for the Admin
  lookup. `{:error, reason}` when CFT cannot answer.
  """
  @spec lookup(String.t()) :: {:ok, [map()]} | {:error, term()}
  def lookup(term) when is_binary(term) do
    with {:ok, %{orgs: orgs}} <-
           CftBridge.list_orgs_for_admin(%{q: term, limit: @lookup_limit, include_counts: false}) do
      {:ok, Enum.map(orgs, &public_org/1)}
    end
  end

  # ---- list ----

  defp list_item(org, billing) do
    summary = if is_map(billing), do: Map.get(billing, org.id), else: nil

    org
    |> public_org()
    |> Map.merge(%{
      "counts" => public_counts(org.counts),
      "team_workspaces_visibility" => visibility(org.id),
      "billing" => list_billing(summary),
      "pool" => list_pool(summary)
    })
  end

  defp list_billing(nil), do: unavailable_billing()

  defp list_billing(summary) do
    coverage = summary.coverage || %{}

    %{
      "billing_unavailable" => false,
      "org_billing_account_id" => summary.org_billing_account_id,
      "account_error" => summary.account_error && Atom.to_string(summary.account_error),
      "mode" => billing_mode(coverage, summary.legacy_unlimited, summary.pool.exists),
      "managed" => coverage[:managed] == true,
      "purchased_seats" => coverage[:licensed_seats] || 0,
      "legacy_unlimited" => summary.legacy_unlimited
    }
  end

  defp list_pool(nil), do: nil

  defp list_pool(%{pool: pool}) do
    %{
      "exists" => pool.exists,
      "pool_billing_account_id" => pool.pool_billing_account_id,
      "granted_credits" => pool.granted_credits,
      "used_credits" => pool.used_credits,
      "remaining_credits" => pool.remaining_credits,
      "period_start" => iso8601(pool.period_start),
      "period_end" => iso8601(pool.period_end)
    }
  end

  # ---- detail ----

  defp detail_billing(org, now) do
    org_id = org.id

    account =
      TeamWorkspacePools.resolve_admin_org_billing_account(org_id, org.billing_account_id)

    {coverage, legacy_unlimited} =
      case account do
        {:ok, account_id} ->
          {coverage!(account_id, now),
           TeamWorkspacePools.unlimited_metered_account?(account_id, now)}

        {:error, _reason} ->
          {nil, false}
      end

    {:ok, %{pool: snapshot}} =
      TeamWorkspacePools.get_org_usage_snapshot(org_id, now, bft_user_ids: [])

    {:ok, windows} =
      TeamWorkspacePools.list_org_pool_windows(org_id,
        at: now,
        past: @past_windows,
        upcoming: @upcoming_windows
      )

    batches = TeamWorkspacePools.admin_manual_grant_batches(org_id, at: now)

    audits =
      grant_audits(
        org_id,
        Enum.map(batches, & &1.command_id) ++
          Enum.flat_map(windows.windows, fn window ->
            Enum.map(window.allocations, &admin_command_id/1)
          end)
      )

    {account_id, account_error} =
      case account do
        {:ok, account_id} -> {account_id, nil}
        {:error, reason} -> {nil, reason}
      end

    %{
      unavailable: false,
      account_error: account_error,
      coverage: coverage,
      credits_per_seat: snapshot.credits_per_seat,
      billing: %{
        "billing_unavailable" => false,
        "org_billing_account_id" => account_id,
        "account_error" => account_error && Atom.to_string(account_error),
        "mode" => billing_mode(coverage || %{}, legacy_unlimited, snapshot.exists),
        "legacy_unlimited" => legacy_unlimited,
        "coverage" => public_coverage(coverage)
      },
      pool: public_pool(snapshot, account_id),
      windows: Enum.map(windows.windows, &public_window(&1, now, audits)),
      batches: grant_batches(batches, audits)
    }
  rescue
    _ -> unavailable_detail()
  catch
    _kind, _reason -> unavailable_detail()
  end

  defp unavailable_detail do
    %{
      unavailable: true,
      coverage: nil,
      billing: unavailable_billing(),
      pool: nil,
      windows: [],
      batches: []
    }
  end

  defp coverage!(account_id, now) do
    case TeamsAccess.coverage(account_id, now) do
      {:ok, coverage} -> coverage
      # Billing has no account for the org yet: nothing is paid.
      {:error, :billing_account_not_found} -> nil
      {:error, reason} -> throw({:billing, reason})
    end
  end

  defp eligibility(%{unavailable: true}),
    do: %{"allowed" => false, "blocked_reason" => "billing_unavailable"}

  defp eligibility(%{account_error: reason}) when not is_nil(reason),
    do: %{"allowed" => false, "blocked_reason" => Atom.to_string(reason)}

  defp eligibility(%{coverage: coverage, credits_per_seat: credits_per_seat}) do
    cond do
      paid_coverage?(coverage) ->
        %{"allowed" => false, "blocked_reason" => "org_has_paid_coverage"}

      not (is_integer(credits_per_seat) and credits_per_seat > 0) ->
        %{"allowed" => false, "blocked_reason" => "invalid_credits_per_seat"}

      true ->
        %{"allowed" => true, "blocked_reason" => nil}
    end
  end

  # The paid coverage that `TeamWorkspacePool.grant_monthly_manual_pool/1` refuses.
  defp paid_coverage?(%{managed: true, active: true}), do: true
  defp paid_coverage?(%{managed: true, has_future_paid_cycle: true}), do: true
  defp paid_coverage?(%{managed: true, has_active_stripe_subscription: true}), do: true
  defp paid_coverage?(_coverage), do: false

  defp public_coverage(nil), do: nil

  defp public_coverage(coverage) do
    %{
      "managed" => coverage.managed,
      "account_active" => coverage.account_active,
      "active" => coverage.active,
      "purchased_seats" => coverage.licensed_seats,
      "expires_at" => iso8601(coverage.expires_at),
      "current_period_end" => iso8601(coverage.current_period_end),
      "next_period_end" => iso8601(coverage.next_period_end),
      "has_future_paid_cycle" => coverage.has_future_paid_cycle,
      "has_active_stripe_subscription" => coverage.has_active_stripe_subscription,
      "provider" => coverage.provider
    }
  end

  # Without a pool, the org account is the one billing would fund: the
  # resolved account, as in `billing`.
  defp public_pool(pool, account_id) do
    %{
      "exists" => pool.exists,
      "pool_billing_account_id" => pool.pool_billing_account_id,
      "org_billing_account_id" =>
        if(pool.exists, do: pool.org_billing_account_id, else: account_id),
      "credits_per_seat" => pool.credits_per_seat,
      "default_member_cap_credits" => pool.default_member_cap_credits,
      "granted_credits" => pool.granted_credits,
      # As in the list: debited from the currently valid pool grants.
      "used_credits" => max(pool.granted_credits - pool.remaining_credits, 0),
      # Usage counted in the current service window (member caps count it).
      # nil without a current window.
      "window_used_credits" => if(pool.period_start, do: pool.used_credits),
      "remaining_credits" => pool.remaining_credits,
      "period_start" => iso8601(pool.period_start),
      "period_end" => iso8601(pool.period_end)
    }
  end

  defp public_window(window, now, audits) do
    %{
      "id" => window.id,
      "cycle_id" => window.cycle_id,
      "window_index" => window.window_index,
      "period_start" => iso8601(window.period_start),
      "period_end" => iso8601(window.period_end),
      "allocations" =>
        Enum.map(window.allocations, fn allocation ->
          %{
            "id" => allocation.id,
            "provider" => allocation.provider,
            "payment_key" => allocation.payment_key,
            "command_id" => admin_command_id(allocation),
            "status" => allocation.status,
            "delta_credits" => allocation.delta_credits,
            "target_seats" => allocation.target_seats,
            "grant_id" => allocation.grant_id,
            "voidable" => voidable?(allocation, window.period_start, now, audits),
            "inserted_at" => iso8601(allocation.inserted_at)
          }
        end)
    }
  end

  # Only a future, unissued month of a succeeded Admin monthly grant of the
  # org: what the void command (`grant_command?/2`, then
  # `void_planned_manual_allocations/1` by prefix) changes.
  defp voidable?(allocation, period_start, now, audits) do
    succeeded_grant?(audits, admin_command_id(allocation)) and
      is_integer(allocation.target_seats) and allocation.target_seats > 0 and
      allocation.status == "planned" and is_nil(allocation.grant_id) and
      DateTime.compare(period_start, now) == :gt
  end

  defp succeeded_grant?(audits, command_id) do
    match?({%AuditEvent{outcome: "succeeded"}, _email}, Map.get(audits, command_id))
  end

  defp admin_command_id(%{provider: "manual", payment_key: @manual_ref_root <> ":" <> rest}) do
    with [command_id, _month] <- String.split(rest, ":", parts: 2),
         {:ok, uuid} <- Ecto.UUID.cast(command_id) do
      uuid
    else
      _ -> nil
    end
  end

  defp admin_command_id(_allocation), do: nil

  # The grant audit events of these Admin commands on the org, by command id.
  defp grant_audits(org_id, command_ids) do
    ids =
      command_ids
      |> Enum.flat_map(fn id ->
        case is_binary(id) && Ecto.UUID.cast(id) do
          {:ok, uuid} -> [uuid]
          _ -> []
        end
      end)
      |> Enum.uniq()

    case ids do
      [] ->
        %{}

      ids ->
        from(event in AuditEvent,
          left_join: actor in User,
          on: actor.id == event.actor_user_id,
          where:
            event.id in ^ids and event.action == @grant_action and
              event.target_type == @target_type and event.target_id == ^org_id,
          select: {event, actor.email}
        )
        |> Repo.all()
        |> Map.new(fn {event, email} -> {event.id, {event, email}} end)
    end
  end

  # Every Admin grant batch of the org with the audit of its command. Only a
  # succeeded grant has months to void.
  defp grant_batches(batches, audits) do
    Enum.map(batches, fn batch ->
      audit =
        case Map.get(audits, batch.command_id) do
          {event, email} ->
            %{
              "reason" => event.reason,
              "actor_email" => email,
              "outcome" => event.outcome,
              "issued_at" => iso8601(event.created_at)
            }

          nil ->
            nil
        end

      %{
        "command_id" => batch.command_id,
        "manual_ref_prefix" => manual_ref_prefix(batch.command_id),
        "seats" => batch.seats,
        "months_count" => batch.months_count,
        "first_month" => month_label(batch.first_period_start),
        "last_month" => month_label(batch.last_period_start),
        "status_counts" => batch.status_counts,
        "voidable_months_count" =>
          if(succeeded_grant?(audits, batch.command_id),
            do: batch.voidable_months_count,
            else: 0
          ),
        "audit" => audit
      }
    end)
  end

  defp month_label(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m")
  defp month_label(_at), do: nil

  # ---- shared ----

  defp public_org(org) do
    %{
      "id" => org.id,
      "slug" => org.slug,
      "name" => org.name,
      "status" => org.status,
      "salix_tenant_id" => org.salix_tenant_id,
      "billing_account_id" => org.billing_account_id,
      "inserted_at" => iso8601(org[:inserted_at])
    }
  end

  defp public_counts(counts) do
    Map.new(counts, fn {key, value} -> {to_string(key), value} end)
  end

  defp visibility(org_id) do
    org_id
    |> Availability.org_visibility()
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
  end

  defp billing_mode(coverage, legacy_unlimited, pool_exists) do
    cond do
      coverage[:managed] == true and coverage[:active] == true -> "paid_seats"
      legacy_unlimited -> "legacy_unlimited"
      pool_exists -> "team_pool"
      coverage[:managed] == true -> "subscription_required"
      coverage[:self_serve] == true -> "self_serve"
      true -> "unmanaged"
    end
  end

  defp unavailable_billing do
    %{
      "billing_unavailable" => true,
      "org_billing_account_id" => nil,
      "account_error" => nil,
      "mode" => nil,
      "managed" => nil,
      "purchased_seats" => nil,
      "legacy_unlimited" => nil
    }
  end

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp iso8601(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value) <> "Z"
end
