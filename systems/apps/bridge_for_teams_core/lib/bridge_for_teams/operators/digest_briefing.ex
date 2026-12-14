defmodule BridgeForTeams.Operators.DigestBriefing do
  @moduledoc """
  Server-side authority for an AI colleague's private Slack daily lead briefing
  (`swarm.slack_lead_briefing`) and `operator_digest_schedule` sealing.

  Zero new PostgreSQL tables: persistent toggle, daily atomic delivery claim,
  and per-item delivery receipts live in `SalixStore.CasRecord` under
  `ctl/operator_digest_briefing/...`. Never touches `/REPORTS.md` (which stays
  exclusively for the last 12 Friday three-line weekly reports).
  """

  import Ecto.Query

  alias BridgeForTeams.{Operators, Repo}
  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.Schema.{Agent, Organization, Project, User}
  alias SalixStore.{CasRecord, Keys}

  @snapshot_mod :"Elixir.SalixIM.GroupTriage.SlackDigestSnapshot"
  @slack_provider_mod :"Elixir.SalixIM.Provider.Slack"
  @max_summary_chars 220
  @max_receipt_entries 500

  # ---- 1. Schedule Origin Sealing ----

  @doc """
  Seals a non-human `operator_digest_schedule` origin only when `schedule_id`
  is the exact deterministic `"digest"` schedule of an active, unarchived
  Operator whose Router matches `payload["agent_id"]`.
  """
  @spec seal_schedule(String.t(), map(), integer()) :: {:ok, map()} | :none
  def seal_schedule(schedule_id, payload, scheduled_for_ms)
      when is_binary(schedule_id) and is_map(payload) and is_integer(scheduled_for_ms) do
    agent_id = trim(payload["agent_id"])

    if agent_id == "" do
      :none
    else
      from(a in Agent,
        join: p in Project,
        on: p.id == a.project_id,
        where:
          a.salix_agent_id == ^agent_id and a.role == "router" and a.slot == "router" and
            is_nil(p.archived_at) and not is_nil(p.operator_role_template),
        select: p,
        limit: 1
      )
      |> Repo.one()
      |> case do
        %Project{} = project ->
          if schedule_id == Operators.schedule_id(project, "digest") and
               is_binary(project.salix_group_id) and project.salix_group_id != "" do
            {:ok,
             %{
               "provider" => "operator_digest_schedule",
               "schedule_id" => schedule_id,
               "project_id" => project.id,
               "group_id" => project.salix_group_id,
               "agent_id" => agent_id,
               "scheduled_for_ms" => scheduled_for_ms,
               "timezone" => normalize_timezone(payload["timezone"])
             }}
          else
            :none
          end

        nil ->
          :none
      end
    end
  end

  def seal_schedule(_schedule_id, _payload, _scheduled_for_ms), do: :none

  # ---- 2. Lead Identity Check (used by Friday outbound fence) ----

  @doc "Returns true iff `user_id` on `connect_id` resolves to this Operator's current direct lead."
  @spec lead_slack_user?(String.t(), String.t(), String.t(), String.t()) :: boolean()
  def lead_slack_user?(tenant_id, group_id, connect_id, user_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(connect_id) and
             is_binary(user_id) do
    with {:ok, org, project} <- operator(tenant_id, group_id),
         %User{} = lead <- lead(project),
         {:ok, lead_user_id} <- resolve_lead_slack_user_id(org, project, connect_id, lead) do
      lead_user_id == trim(user_id)
    else
      _ -> false
    end
  end

  def lead_slack_user?(_tenant_id, _group_id, _connect_id, _user_id), do: false

  # ---- 3. Persistent Toggle (default false, direct lead DM only) ----

  @spec set_enabled(map()) :: {:ok, map()} | {:error, term()}
  def set_enabled(%{} = request) do
    connect_id = trim(request["connect_id"])
    enabled = request["enabled"]

    with true <- (connect_id != "" and is_boolean(enabled)) || {:error, :invalid_request},
         {:ok, requester_connect_id, requester_user_id} <-
           principal(request["requester_principal"]),
         {:ok, org, project} <- operator(request["tenant_id"], request["group_id"]),
         %User{} = lead <- lead(project) || {:error, :not_lead},
         :ok <- same_person(org, project, requester_connect_id, requester_user_id, lead),
         :ok <- write_config(project.salix_group_id, connect_id, enabled, lead.id) do
      {:ok,
       %{
         "enabled" => enabled,
         "connect_id" => connect_id,
         "group_id" => project.salix_group_id
       }}
    end
  end

  def set_enabled(_request), do: {:error, :invalid_request}

  @doc false
  def enabled?(group_id, connect_id) when is_binary(group_id) and is_binary(connect_id) do
    case CasRecord.get(config_key(group_id, connect_id)) do
      {:ok, %{"enabled" => true}} -> true
      _other -> false
    end
  end

  # ---- 4. Verified Send + Atomic Claim + Receipt Settlement ----

  @spec send_briefing(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def send_briefing(request, opts \\ [])

  def send_briefing(%{} = request, opts) do
    connect_id = trim(request["connect_id"])
    mode = trim(request["mode"])
    items = request["items"]

    with true <-
           (connect_id != "" and is_list(items) and items != []) || {:error, :invalid_request},
         {:ok, org, project} <- operator(request["tenant_id"], request["group_id"]),
         %User{} = lead <- lead(project) || {:error, :not_lead},
         {:ok, mode_ctx} <- authorize_mode(mode, request, org, project, lead, connect_id),
         {:ok, connect} <- load_slack_connect(project.salix_group_id, connect_id, opts),
         {:ok, lead_user_id} <-
           resolve_lead_slack_user_id(org, project, connect_id, lead, opts),
         {:ok, verified_items, rejected_recurrence?} <- verify_items(connect, items, opts),
         :ok <- check_receipt_reader_hook(project.salix_group_id, connect_id, opts) do
      workspace_id = trim(connect["workspace_id"])

      cond do
        verified_items == [] and rejected_recurrence? ->
          {:error, :recurrence_threshold_not_met}

        verified_items == [] ->
          {:error, :no_eligible_items}

        true ->
          deliver_with_atomic_receipt_claim(
            mode,
            mode_ctx,
            org,
            project,
            connect,
            connect_id,
            workspace_id,
            lead_user_id,
            verified_items,
            opts
          )
      end
    end
  end

  def send_briefing(_request, _opts), do: {:error, :invalid_request}

  defp authorize_mode("digest_schedule", request, _org, project, _lead, connect_id) do
    origin = request["digest_origin"]

    with %{} <- origin,
         true <- origin["provider"] == "operator_digest_schedule",
         true <- origin["project_id"] == project.id,
         true <- origin["group_id"] == project.salix_group_id,
         true <- origin["schedule_id"] == Operators.schedule_id(project, "digest"),
         scheduled_for_ms when is_integer(scheduled_for_ms) <- origin["scheduled_for_ms"],
         {:ok, local_date, dow} <-
           local_date_and_dow(scheduled_for_ms, normalize_timezone(origin["timezone"])) do
      cond do
        dow not in 1..4 ->
          {:error, :outside_mon_thu_window}

        not enabled?(project.salix_group_id, connect_id) ->
          {:error, :briefing_disabled}

        true ->
          {:ok, %{local_date: local_date, schedule_id: origin["schedule_id"]}}
      end
    else
      _ -> {:error, :invalid_digest_origin}
    end
  end

  defp authorize_mode("manual_lead", request, org, project, lead, _connect_id) do
    with {:ok, req_connect_id, req_user_id} <- principal(request["requester_principal"]),
         :ok <- same_person(org, project, req_connect_id, req_user_id, lead) do
      {:ok, %{manual: true}}
    end
  end

  defp authorize_mode(_other, _request, _org, _project, _lead, _connect_id),
    do: {:error, :invalid_request}

  defp deliver_with_atomic_receipt_claim(
         mode,
         mode_ctx,
         org,
         project,
         connect,
         connect_id,
         workspace_id,
         lead_user_id,
         verified_items,
         opts
       ) do
    case claim_receipts_atomically(
           project.salix_group_id,
           connect_id,
           workspace_id,
           verified_items,
           opts
         ) do
      {:ok, %{claimed_items: claimed_items, skipped_count: skipped_count, nonce: claim_nonce}} ->
        dispatch_claimed_items(
          mode,
          mode_ctx,
          org,
          project,
          connect,
          connect_id,
          workspace_id,
          lead_user_id,
          claimed_items,
          skipped_count,
          claim_nonce,
          opts
        )

      {:error, {:all_duplicate, dup_count}} ->
        {:ok,
         %{
           "status" => "skipped_duplicate",
           "mode" => mode,
           "delivered_count" => 0,
           "skipped_count" => dup_count
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp dispatch_claimed_items(
         "digest_schedule",
         %{local_date: local_date, schedule_id: schedule_id},
         org,
         project,
         connect,
         connect_id,
         workspace_id,
         lead_user_id,
         claimed_items,
         skipped_count,
         claim_nonce,
         opts
       ) do
    claim_key = daily_claim_key(project.id, local_date)

    case claim_daily_slot(claim_key, schedule_id) do
      :ok ->
        text = render_briefing_markdown(project.name, claimed_items, local_date)

        case dispatch_dm(org.salix_tenant_id, connect, lead_user_id, text, opts) do
          {:ok, response} ->
            case settle_receipts_delivered(
                   project.salix_group_id,
                   connect_id,
                   workspace_id,
                   claimed_items,
                   claim_nonce,
                   opts
                 ) do
              :ok ->
                case settle_daily_claim(claim_key, "delivered", %{
                       "message_ts" => response["ts"],
                       "delivered_count" => length(claimed_items)
                     }) do
                  :ok ->
                    {:ok,
                     %{
                       "status" => "delivered",
                       "mode" => "digest_schedule",
                       "local_date" => local_date,
                       "delivered_count" => length(claimed_items),
                       "skipped_count" => skipped_count,
                       "message_ts" => response["ts"]
                     }}

                  {:error, _reason} ->
                    _ =
                      settle_daily_claim(claim_key, "pending_verification", %{
                        "reason" => "claim_settle_failed"
                      })

                    {:error, :pending_verification}
                end

              {:error, _reason} ->
                _ =
                  settle_daily_claim(claim_key, "pending_verification", %{
                    "reason" => "receipt_write_failed"
                  })

                {:error, :pending_verification}
            end

          {:error, {:ambiguous, _msg} = reason} ->
            _ =
              settle_daily_claim(claim_key, "pending_verification", %{
                "reason" => inspect(reason)
              })

            {:error, :pending_verification}

          {:error, reason} ->
            _ =
              rollback_pending_receipts(
                project.salix_group_id,
                connect_id,
                workspace_id,
                claimed_items,
                claim_nonce
              )

            _ =
              settle_daily_claim(claim_key, "retryable_failed", %{"reason" => inspect(reason)})

            {:error, reason}
        end

      {:error, reason} ->
        _ =
          rollback_pending_receipts(
            project.salix_group_id,
            connect_id,
            workspace_id,
            claimed_items,
            claim_nonce
          )

        {:error, reason}
    end
  end

  defp dispatch_claimed_items(
         "manual_lead",
         _mode_ctx,
         org,
         project,
         connect,
         connect_id,
         workspace_id,
         lead_user_id,
         claimed_items,
         skipped_count,
         claim_nonce,
         opts
       ) do
    today = SystemsClock.utc_now() |> Date.to_iso8601()
    text = render_briefing_markdown(project.name, claimed_items, today)

    case dispatch_dm(org.salix_tenant_id, connect, lead_user_id, text, opts) do
      {:ok, response} ->
        case settle_receipts_delivered(
               project.salix_group_id,
               connect_id,
               workspace_id,
               claimed_items,
               claim_nonce,
               opts
             ) do
          :ok ->
            {:ok,
             %{
               "status" => "delivered",
               "mode" => "manual_lead",
               "delivered_count" => length(claimed_items),
               "skipped_count" => skipped_count,
               "message_ts" => response["ts"]
             }}

          {:error, _reason} ->
            {:error, :pending_verification}
        end

      {:error, {:ambiguous, _msg}} ->
        {:error, :pending_verification}

      {:error, reason} ->
        _ =
          rollback_pending_receipts(
            project.salix_group_id,
            connect_id,
            workspace_id,
            claimed_items,
            claim_nonce
          )

        {:error, reason}
    end
  end

  # ---- Atomic Daily Claim State Machine (CasRecord) ----

  defp claim_daily_slot(key, schedule_id) do
    now_ms = SystemsClock.system_time(:millisecond)

    payload = %{
      "status" => "in_flight",
      "schedule_id" => schedule_id,
      "claimed_at_ms" => now_ms
    }

    CasRecord.update(key, fn
      nil ->
        payload

      %{"status" => "retryable_failed"} = current ->
        Map.merge(current, payload)

      %{"status" => "delivered"} ->
        {:error, :already_delivered_today}

      %{"status" => "in_flight"} ->
        {:error, :in_flight}

      _other ->
        {:error, :pending_verification}
    end)
    |> case do
      {:ok, _updated} -> :ok
      {:error, :conflict} -> {:error, :in_flight}
      {:error, reason} -> {:error, reason}
    end
  end

  defp settle_daily_claim(key, status, extra) do
    now_ms = SystemsClock.system_time(:millisecond)

    case CasRecord.update(key, fn current ->
           current
           |> Map.merge(extra)
           |> Map.put("status", status)
           |> Map.put("updated_at_ms", now_ms)
         end) do
      {:ok, _rec} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # ---- Receipts & Config Persistence (CasRecord) ----

  defp write_config(group_id, connect_id, enabled, actor_id) do
    key = config_key(group_id, connect_id)
    now_ms = SystemsClock.system_time(:millisecond)

    payload = %{
      "enabled" => enabled,
      "updated_by" => actor_id,
      "updated_at_ms" => now_ms
    }

    case CasRecord.update(key, fn current -> Map.merge(current || %{}, payload) end) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp check_receipt_reader_hook(group_id, connect_id, opts) do
    case Keyword.get(opts, :receipt_reader) do
      fun when is_function(fun, 2) ->
        case fun.(group_id, connect_id) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end

      _default ->
        :ok
    end
  end

  defp partition_items_by_receipts(verified_items, receipts, connect_id, workspace_id) do
    {fresh_rev, dup_rev, pending_rev} =
      Enum.reduce(verified_items, {[], [], []}, fn item, {fresh, dup, pending} ->
        key = receipt_entry_key(connect_id, workspace_id, item["dedupe_key"])

        case Map.get(receipts, key) do
          %{"status" => "pending_verification"} ->
            {fresh, dup, [item | pending]}

          %{"status" => "delivered", "last_ts" => recorded_ts} ->
            if ts_sort_key(item["verified_last_ts"]) > ts_sort_key(recorded_ts) do
              {[item | fresh], dup, pending}
            else
              {fresh, [item | dup], pending}
            end

          recorded_ts when is_binary(recorded_ts) ->
            if ts_sort_key(item["verified_last_ts"]) > ts_sort_key(recorded_ts) do
              {[item | fresh], dup, pending}
            else
              {fresh, [item | dup], pending}
            end

          _none ->
            {[item | fresh], dup, pending}
        end
      end)

    {Enum.reverse(fresh_rev), Enum.reverse(dup_rev), Enum.reverse(pending_rev)}
  end

  # Single atomic CAS callback for deduplication, pending_verification capacity
  # protection, and per-nonce claim: eliminates read-then-claim races and never
  # evicts any `pending_verification` lock.
  defp claim_receipts_atomically(group_id, connect_id, workspace_id, verified_items, opts) do
    if hook = Keyword.get(opts, :before_receipt_claim) do
      if is_function(hook, 0), do: hook.()
    end

    key = receipts_key(group_id, connect_id)
    now_ms = SystemsClock.system_time(:millisecond)
    claim_nonce = "bn_#{SystemsRuntime.Proc.uuid()}"

    updater = fn current ->
      entries = (current || %{}) |> Map.get("entries", %{})

      {fresh, duplicate, pending} =
        partition_items_by_receipts(verified_items, entries, connect_id, workspace_id)

      cond do
        fresh == [] and pending != [] ->
          {:error, :pending_verification}

        fresh == [] ->
          {:error, {:all_duplicate, length(duplicate)}}

        true ->
          existing_pending_count =
            Enum.count(entries, fn
              {_k, %{"status" => "pending_verification"}} -> true
              _ -> false
            end)

          if existing_pending_count + length(fresh) > @max_receipt_entries do
            {:error, :receipt_capacity_exceeded}
          else
            merged =
              Enum.reduce(fresh, entries, fn item, acc ->
                entry_key = receipt_entry_key(connect_id, workspace_id, item["dedupe_key"])

                prev_ts =
                  case Map.get(acc, entry_key) do
                    %{"status" => "delivered", "last_ts" => ts} when is_binary(ts) -> ts
                    ts when is_binary(ts) -> ts
                    _ -> nil
                  end

                Map.put(acc, entry_key, %{
                  "status" => "pending_verification",
                  "last_ts" => item["verified_last_ts"],
                  "prev_delivered_ts" => prev_ts,
                  "claim_nonce" => claim_nonce,
                  "updated_at_ms" => now_ms
                })
              end)
              |> trim_delivered_receipt_entries()

            %{"entries" => merged, "updated_at_ms" => now_ms}
          end
      end
    end

    case CasRecord.update(key, updater, return_previous: true) do
      {:ok, {previous, committed}} ->
        prev_entries = Map.get(previous || %{}, "entries", %{})
        committed_entries = Map.get(committed || %{}, "entries", %{})

        claimed_items =
          Enum.filter(verified_items, fn item ->
            entry_key = receipt_entry_key(connect_id, workspace_id, item["dedupe_key"])

            not match?(%{"status" => "pending_verification"}, Map.get(prev_entries, entry_key)) and
              match?(
                %{"status" => "pending_verification", "claim_nonce" => ^claim_nonce},
                Map.get(committed_entries, entry_key)
              )
          end)

        skipped_count = max(length(verified_items) - length(claimed_items), 0)

        if claimed_items == [] do
          {:error, {:all_duplicate, skipped_count}}
        else
          {:ok,
           %{
             claimed_items: claimed_items,
             skipped_count: skipped_count,
             nonce: claim_nonce
           }}
        end

      {:error, :pending_verification} ->
        {:error, :pending_verification}

      {:error, {:all_duplicate, dup_count}} ->
        {:error, {:all_duplicate, dup_count}}

      {:error, :receipt_capacity_exceeded} ->
        {:error, :receipt_capacity_exceeded}

      {:error, reason} ->
        {:error, {:receipt_read_failed, reason}}
    end
  end

  defp settle_receipts_delivered(group_id, connect_id, workspace_id, items, claim_nonce, opts) do
    case Keyword.get(opts, :receipt_writer) do
      fun when is_function(fun, 4) ->
        fun.(group_id, connect_id, workspace_id, items)

      _default ->
        key = receipts_key(group_id, connect_id)
        now_ms = SystemsClock.system_time(:millisecond)

        updater = fn current ->
          entries = (current || %{}) |> Map.get("entries", %{})

          merged =
            Enum.reduce(items, entries, fn item, acc ->
              entry_key = receipt_entry_key(connect_id, workspace_id, item["dedupe_key"])
              verified_ts = item["verified_last_ts"]

              case Map.get(acc, entry_key) do
                %{"status" => "pending_verification", "claim_nonce" => ^claim_nonce} = existing ->
                  prev_ts = existing["prev_delivered_ts"]

                  final_ts =
                    if is_binary(prev_ts) and ts_sort_key(prev_ts) > ts_sort_key(verified_ts),
                      do: prev_ts,
                      else: verified_ts

                  Map.put(acc, entry_key, %{
                    "status" => "delivered",
                    "last_ts" => final_ts,
                    "prev_delivered_ts" => nil,
                    "updated_at_ms" => now_ms
                  })

                _other ->
                  acc
              end
            end)
            |> trim_delivered_receipt_entries()

          %{"entries" => merged, "updated_at_ms" => now_ms}
        end

        case CasRecord.update(key, updater) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp rollback_pending_receipts(group_id, connect_id, workspace_id, items, claim_nonce) do
    key = receipts_key(group_id, connect_id)
    now_ms = SystemsClock.system_time(:millisecond)

    updater = fn current ->
      entries = (current || %{}) |> Map.get("entries", %{})

      rolled =
        Enum.reduce(items, entries, fn item, acc ->
          entry_key = receipt_entry_key(connect_id, workspace_id, item["dedupe_key"])

          case Map.get(acc, entry_key) do
            %{
              "status" => "pending_verification",
              "claim_nonce" => ^claim_nonce,
              "prev_delivered_ts" => prev_ts
            }
            when is_binary(prev_ts) and prev_ts != "" ->
              Map.put(acc, entry_key, %{
                "status" => "delivered",
                "last_ts" => prev_ts,
                "prev_delivered_ts" => nil,
                "updated_at_ms" => now_ms
              })

            %{"status" => "pending_verification", "claim_nonce" => ^claim_nonce} ->
              Map.delete(acc, entry_key)

            _other ->
              acc
          end
        end)

      %{"entries" => rolled, "updated_at_ms" => now_ms}
    end

    case CasRecord.update(key, updater) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Never evict any `pending_verification` lock: only trim the oldest `delivered` entries.
  defp trim_delivered_receipt_entries(entries) when map_size(entries) <= @max_receipt_entries,
    do: entries

  defp trim_delivered_receipt_entries(entries) do
    {pending_pairs, delivered_pairs} =
      Enum.split_with(entries, fn
        {_k, %{"status" => "pending_verification"}} -> true
        _ -> false
      end)

    delivered_budget = max(@max_receipt_entries - length(pending_pairs), 0)

    kept_delivered =
      delivered_pairs
      |> Enum.sort_by(
        fn
          {_k, %{"updated_at_ms" => ms}} -> ms
          {_k, ts} when is_binary(ts) -> ts_sort_key(ts)
          _ -> 0
        end,
        :desc
      )
      |> Enum.take(delivered_budget)

    Map.new(pending_pairs ++ kept_delivered)
  end

  defp receipt_entry_key(connect_id, workspace_id, dedupe_key),
    do: "#{connect_id}:#{workspace_id}:#{trim(dedupe_key)}"

  defp config_key(group_id, connect_id),
    do: "ctl/operator_digest_briefing/#{group_id}/#{connect_id}/config"

  defp receipts_key(group_id, connect_id),
    do: "ctl/operator_digest_briefing/#{group_id}/#{connect_id}/receipts"

  defp daily_claim_key(project_id, local_date),
    do: "ctl/operator_digest_briefing/#{project_id}/claim/#{local_date}"

  # ---- Server-Side Verification & DM Dispatch ----

  defp verify_items(connect, items, opts) do
    case Keyword.get(opts, :verifier) do
      fun when is_function(fun, 2) ->
        fun.(connect, items)

      _default ->
        if SystemsRuntime.Proc.ensure_loaded?(@snapshot_mod) and
             function_exported?(@snapshot_mod, :verify_briefing_items, 2) do
          apply(@snapshot_mod, :verify_briefing_items, [connect, items])
        else
          {:error, :verifier_unavailable}
        end
    end
  end

  defp dispatch_dm(tenant_id, connect, lead_user_id, text, opts) do
    case Keyword.get(opts, :sender) do
      fun when is_function(fun, 4) ->
        fun.(tenant_id, connect, lead_user_id, text)

      _default ->
        if SystemsRuntime.Proc.ensure_loaded?(@slack_provider_mod) and
             function_exported?(@slack_provider_mod, :post_direct_surface, 6) do
          blocks = [%{"type" => "markdown", "text" => text}]

          apply(@slack_provider_mod, :post_direct_surface, [
            tenant_id,
            connect,
            lead_user_id,
            text,
            blocks,
            [verify_internal_user?: true, ambiguous_write?: true]
          ])
        else
          {:error, :slack_provider_unavailable}
        end
    end
  end

  defp load_slack_connect(group_id, connect_id, opts) do
    case Keyword.get(opts, :connect_loader) do
      fun when is_function(fun, 2) ->
        fun.(group_id, connect_id)

      _default ->
        case CasRecord.get(Keys.ctl_im_connect(group_id, connect_id)) do
          {:ok, %{"provider" => "slack"} = connect} -> {:ok, connect}
          _other -> {:error, :connect_not_found}
        end
    end
  end

  defp render_briefing_markdown(project_name, items, local_date) do
    lines =
      Enum.map(items, fn item ->
        tag =
          case item["kind"] do
            "commitment" -> "Commitment"
            "recurrence" -> "Recurrence (#{item["independent_occurrences"] || 3}x)"
            "rule_change" -> "Team rule"
            _ -> "Item"
          end

        verify = if item["needs_verification"] == true, do: " [needs verification]", else: ""

        link =
          if is_binary(item["permalink"]) and item["permalink"] != "",
            do: " — #{item["permalink"]}",
            else: ""

        summary = truncate_text(trim(item["summary"]), @max_summary_chars)
        "- **#{tag}**: #{summary}#{verify}#{link}"
      end)

    "**Daily briefing (#{project_name}, #{local_date})**\n" <> Enum.join(lines, "\n")
  end

  # ---- Identity & Time Helpers ----

  defp principal(value) when is_binary(value) do
    case String.split(value, "|", parts: 3) do
      ["provider_user", connect_id, user_id] when connect_id != "" and user_id != "" ->
        {:ok, connect_id, user_id}

      _other ->
        {:error, :not_lead}
    end
  end

  defp principal(_), do: {:error, :not_lead}

  defp operator(tenant_id, group_id)
       when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    from(p in Project,
      join: o in Organization,
      on: o.id == p.org_id,
      where:
        p.salix_group_id == ^group_id and o.salix_tenant_id == ^tenant_id and
          is_nil(p.archived_at) and not is_nil(p.operator_role_template),
      select: {o, p},
      limit: 1
    )
    |> Repo.one()
    |> case do
      {org, project} -> {:ok, org, project}
      nil -> {:error, :not_operator}
    end
  end

  defp operator(_tenant_id, _group_id), do: {:error, :invalid_request}

  defp lead(%Project{operator_lead_user_id: nil}), do: nil
  defp lead(%Project{operator_lead_user_id: id}), do: Repo.get(User, id)

  defp same_person(org, project, connect_id, user_id, lead) do
    case resolve_lead_slack_user_id(org, project, connect_id, lead) do
      {:ok, ^user_id} -> :ok
      _ -> {:error, :not_lead}
    end
  end

  defp resolve_lead_slack_user_id(org, project, connect_id, lead, opts \\ []) do
    case Keyword.get(opts, :lead_resolver) do
      fun when is_function(fun, 4) ->
        fun.(org.salix_tenant_id, project.salix_group_id, connect_id, lead.email)

      _default ->
        case Client.call_optional(:data_policy_people, [
               org.salix_tenant_id,
               project.salix_group_id,
               connect_id,
               lead.email
             ]) do
          {:ok, [%{"id" => id} | _]} when is_binary(id) and id != "" ->
            {:ok, id}

          _unresolved ->
            {:error, :lead_unreachable}
        end
    end
  end

  defp local_date_and_dow(ms, timezone) when is_integer(ms) do
    with {:ok, utc} <- DateTime.from_unix(ms, :millisecond),
         {:ok, local} <- shift_timezone(utc, timezone) do
      date = DateTime.to_date(local)
      {:ok, Date.to_iso8601(date), Date.day_of_week(date)}
    end
  end

  defp shift_timezone(utc, "UTC"), do: {:ok, utc}

  defp shift_timezone(utc, timezone) do
    case DateTime.shift_zone(utc, timezone) do
      {:ok, local} -> {:ok, local}
      {:error, _} -> {:ok, utc}
    end
  end

  defp normalize_timezone(tz) when is_binary(tz) do
    case String.trim(tz) do
      "" -> "UTC"
      trimmed -> trimmed
    end
  end

  defp normalize_timezone(_), do: "UTC"

  defp ts_sort_key(ts) when is_binary(ts) do
    case String.split(String.trim(ts), ".", parts: 2) do
      [sec_str, frac_str] ->
        sec = parse_nonneg_int(sec_str)
        frac = frac_str |> String.slice(0, 6) |> String.pad_trailing(6, "0") |> parse_nonneg_int()
        {sec, frac}

      [sec_str] ->
        {parse_nonneg_int(sec_str), 0}
    end
  end

  defp ts_sort_key(_), do: {0, 0}

  defp parse_nonneg_int(str) do
    case Integer.parse(str) do
      {n, ""} when n >= 0 -> n
      _ -> 0
    end
  end

  defp truncate_text(text, max_chars) do
    cleaned = text |> String.replace(~r/\s+/u, " ") |> String.trim()

    if String.length(cleaned) <= max_chars,
      do: cleaned,
      else: String.slice(cleaned, 0, max_chars - 1) <> "…"
  end

  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value |> to_string() |> String.trim()
end
