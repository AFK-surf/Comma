defmodule CommaWeb.ProactiveAttentionV2 do
  @moduledoc """
  Dormant, shadow-only Oban worker for personal Proactive V2.
  `CommaWeb.MemberSourceIngest` does not enqueue this worker.

  Runs on `:comma_recommendations` at low priority (`3`) so shadow evaluation
  yields to Routine generation and never contends with `:comma_external`
  polling. Coalesces active-hour (`09:00-22:00` local) wakes to the next local
  hour boundary plus a deterministic per-profile stagger (`0-599s`), and runs
  gated daily Dreaming during night quiet hours (`22:00-09:00` local, scheduling
  at `max(03:00 + stagger, now, last_dream_at + 24h)` strictly before
  quiet-hours end) only when notes are dirty (or before an active-hour wake for
  non-local/UTC timezones).

  Produces zero Home messages, zero `MailInteraction` writes, zero `proactive_tr`
  writes, zero `MemberSourceItem.attention` mutations, and zero external IM sends.
  """
  use Oban.Worker,
    queue: :comma_recommendations,
    priority: 3,
    max_attempts: 2,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      states: :incomplete
    ]

  require Logger

  alias Comma.{MemberSourceItems, ProactiveText, ProactiveV2, Repo}
  alias Comma.Data.{MemberSourceItem, ProactiveV2State, RecommendationProfile}
  alias CommaProduct.Telemetry

  alias CommaWeb.{
    HomeMail,
    ProactiveCheck,
    ProactiveOwner,
    ProactiveTrust,
    RecommendationRenderer,
    RecommendationRuntime
  }

  alias CommaWeb.ProactiveAttentionV2.Guards
  alias SalixIM.{Conversations, MailInteraction}

  @wake_item_limit 200
  @station_row_limit 30
  @dream_raw_limit 200
  @wake_max_tokens 8_192
  @dream_max_tokens 16_384
  @llm_timeout_ms 60_000
  @dream_target_hour 3
  @stagger_window_seconds 600

  @impl Oban.Worker
  def timeout(_job), do: 150_000

  @doc """
  Enqueues a coalesced, deterministically staggered shadow run for `profile`
  when it has at least one enabled source and (when `:workspace` is supplied)
  belongs to a single-owner personal Workspace outside active billing cooldown.
  """
  def maybe_enqueue(profile, opts \\ [])

  def maybe_enqueue(
        %RecommendationProfile{id: profile_id, user_id: user_id} = profile,
        opts
      )
      when is_binary(profile_id) and is_list(opts) do
    workspace = Keyword.get(opts, :workspace)

    cond do
      MemberSourceItems.enabled_source_ids(profile) == [] ->
        emit_outcome(:enqueue_skipped)
        {:ok, :no_sources}

      not is_nil(workspace) and not ProactiveOwner.personal_workspace_owner?(workspace, user_id) ->
        emit_outcome(:enqueue_skipped)
        {:ok, :not_personal_owner}

      true ->
        now = SystemsClock.utc_now()
        now_ms = DateTime.to_unix(now, :millisecond)
        bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true

        if not bypass_billing? and ProactiveCheck.billing_cooldown_active?(profile_id, now) do
          emit_outcome(:enqueue_skipped)
          {:ok, :billing_cooldown}
        else
          case next_schedule(profile_id, profile.timezone, now_ms, opts) do
            {phase, scheduled_ms} ->
              schedule_job(profile_id, phase, scheduled_ms)

            nil ->
              emit_outcome(:enqueue_skipped)
              {:ok, :outside_dream_window}
          end
        end
    end
  end

  def maybe_enqueue(_other, _opts), do: :ok

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"profile_id" => profile_id} = args}) when is_binary(profile_id) do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    with %RecommendationProfile{} = profile <- Repo.get(RecommendationProfile, profile_id),
         true <- MemberSourceItems.enabled_source_ids(profile) != [],
         {:ok, %{"status" => "active"} = user} <- Comma.Accounts.get_user(profile.user_id),
         {:ok, workspace} <-
           Comma.Workspaces.authorize_capability(
             user,
             %{},
             profile.workspace_id,
             :personal_recommendations
           ),
         true <- ProactiveOwner.personal_workspace_owner?(workspace, profile.user_id),
         {:ok, workspace, ctx, home} <- HomeMail.context(user, %{}, workspace["default_group_id"]),
         {:ok, conversation} <- Conversations.get_group_conversation_record(ctx.group_id, home),
         true <- MailInteraction.enabled?(conversation, profile.user_id),
         :ok <- check_billing(profile.id, workspace, now) do
      tz = profile.timezone || "Etc/UTC"
      local_date = local_date(now, tz)
      quiet_end_ms = ProactiveCheck.quiet_hours_until_ms(tz, %{}, "ordinary", now_ms)
      force_dream? = args["force_dream"] == true
      phase = args["phase"]

      cond do
        is_integer(quiet_end_ms) ->
          handle_quiet_hours(
            workspace,
            profile,
            tz,
            local_date,
            now,
            now_ms,
            quiet_end_ms,
            force_dream?,
            phase
          )

        phase == "dream" ->
          # Local-timezone Dreaming jobs delayed past quiet hours skip until the next night.
          if is_nil(ProactiveCheck.quiet_hours_from_ms(tz, now_ms)) do
            run_dream(workspace, profile, tz, local_date, now)
          else
            emit_outcome(:skipped_gate)
            Logger.info("proactive_v2_shadow kind=dream_skip reason=outside_quiet_hours")
            :ok
          end

        true ->
          handle_active_hours(workspace, ctx, profile, tz, local_date, now, now_ms)
      end
    else
      _ ->
        emit_outcome(:skipped_gate)
        :ok
    end
  end

  def perform(_job) do
    emit_outcome(:skipped_gate)
    :ok
  end

  # --- Phases

  defp handle_quiet_hours(
         workspace,
         profile,
         tz,
         local_date,
         now,
         now_ms,
         quiet_end_ms,
         force_dream?,
         phase
       ) do
    state = ProactiveV2.get_state(profile.id)
    dirty? = ProactiveV2.dream_dirty?(state)
    target = dream_slot_ms(profile.id, tz, now_ms, quiet_end_ms, state)

    cond do
      phase != "dream" ->
        # A delayed regular wake landing inside quiet hours hands off Dreaming to the dedicated phase job.
        if dirty? and is_integer(target) do
          schedule_job(profile.id, "dream", target)
        end

        emit_outcome(:skipped_gate)
        :ok

      not dirty? or is_nil(target) ->
        emit_outcome(:skipped_gate)
        Logger.info("proactive_v2_shadow kind=dream_skip reason=not_due")
        :ok

      not force_dream? and now_ms < target ->
        emit_outcome(:skipped_gate)
        snooze_s = max(div(target - now_ms + 999, 1_000), 1)

        if now_ms + snooze_s * 1_000 < quiet_end_ms do
          {:snooze, snooze_s}
        else
          Logger.info("proactive_v2_shadow kind=dream_skip reason=not_due")
          :ok
        end

      not ProactiveV2.dream_due?(state, now) ->
        emit_outcome(:skipped_gate)
        Logger.info("proactive_v2_shadow kind=dream_skip reason=not_due")
        :ok

      true ->
        run_dream(workspace, profile, tz, local_date, now)
    end
  end

  defp handle_active_hours(workspace, ctx, profile, tz, local_date, now, now_ms) do
    # For non-local timezones (e.g. UTC) where quiet hours do not apply, run
    # overdue gated Dreaming before the wake so daily consolidation still occurs.
    if is_nil(ProactiveCheck.quiet_hours_from_ms(tz, now_ms)) do
      state = ProactiveV2.get_state(profile.id)

      if ProactiveV2.dream_due?(state, now) do
        _ = run_dream(workspace, profile, tz, local_date, now)
      end
    end

    run_wake(workspace, ctx, profile, tz, local_date, now, now_ms)
  end

  defp run_dream(workspace, profile, tz, local_date, now) do
    emit_outcome(:dream_started)

    outcome =
      try do
        do_run_dream(workspace, profile, tz, local_date, now)
      rescue
        e ->
          emit_outcome(:dream_failed)
          reraise e, __STACKTRACE__
      catch
        kind, reason ->
          emit_outcome(:dream_failed)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    emit_outcome(outcome)
    :ok
  end

  defp do_run_dream(workspace, profile, tz, local_date, now) do
    fences = profile_fences(profile)
    enabled = MemberSourceItems.enabled_source_ids(profile)
    enabled_tks = ProactiveV2.enabled_toolkits(profile)
    allowed_sources = MapSet.new(ProactiveV2.builtin_sources() ++ enabled)
    allowed_toolkits = MapSet.new(ProactiveV2.builtin_sources() ++ enabled_tks)

    %{state: state, open_notes: open_notes} =
      ProactiveV2.load_context(profile.id,
        include_notes: true,
        allowed_sources: allowed_sources,
        allowed_toolkits: allowed_toolkits,
        now: now,
        local_date: local_date
      )

    reserve_payload =
      Map.merge(fences, %{
        expected_state_generation: state_generation(state),
        local_date: local_date
      })

    case ProactiveV2.reserve_call(profile.id, :dream, reserve_payload, now) do
      {:error, reason} ->
        Logger.info("proactive_v2_shadow kind=dream_skip reason=#{error_tag(reason)}")
        :dream_skipped

      {:ok, reserved} ->
        since = DateTime.add(now, -ProactiveV2.dream_raw_lookback_hours() * 3600, :second)

        raw_events =
          profile.id
          |> ProactiveV2.recent_raw_items(enabled, since, @dream_raw_limit)
          |> Enum.map(&item_to_event/1)

        alias_map = Guards.build_alias_map(raw_events)

        recalled =
          ProactiveV2.recall_warm(profile.id, raw_events, enabled,
            enabled_toolkits: enabled_tks,
            today: local_date,
            open_notes: open_notes
          )

        messages =
          Guards.dream_messages(%{
            timezone: tz,
            now: now,
            local_date: local_date,
            open_notes: open_notes,
            recalled_archived: recalled.archived,
            recalled_invalidated: recalled.invalidated,
            raw_events: alias_map.ordered
          })

        try do
          with {:ok, raw_decoded} <-
                 invoke_llm(workspace, messages, @dream_max_tokens, "comma_proactive_v2_dream"),
               {:ok, %{note_ops: raw_ops}} <- Guards.decode_dream_response(raw_decoded) do
            {ops, note_redacted_rejected} = Guards.sanitize_note_ops(raw_ops)

            commit_payload = %{
              expected_reset_generation: reserved.reset_generation,
              expected_revocation_generation: reserved.revocation_generation,
              expected_source_revision: reserved.source_revision,
              expected_state_generation: reserved.state_generation,
              local_date: local_date,
              call_increment: 0,
              note_ops: ops,
              events_by_alias: alias_map.by_alias,
              redact_text: &Guards.redact_text/1,
              redact_url: &Guards.redact_url/1,
              reset_dirty: true
            }

            case ProactiveV2.commit_dream(profile.id, commit_payload, now) do
              {:ok, res} ->
                n = res.notes

                Logger.info(
                  "proactive_v2_shadow kind=dream added=#{n.added} corrected=#{n.corrected} closed=#{n.closed} invalidated=#{n.invalidated} merged=#{n.merged} rejected=#{n.rejected + note_redacted_rejected} truncated=#{n.truncated}"
                )

                :dream_committed

              {:error, reason}
              when reason in [
                     :profile_reset,
                     :source_revoked,
                     :stale_state,
                     :profile_not_found
                   ] ->
                release_quietly(profile.id, :dream, reserved.lease_until, failed: false)

                Logger.info(
                  "proactive_v2_shadow kind=dream_discarded reason=#{error_tag(reason)}"
                )

                :discarded

              {:error, reason} ->
                release_quietly(profile.id, :dream, reserved.lease_until, failed: true)

                Logger.warning(
                  "proactive_v2_shadow kind=dream_failed reason=#{error_tag(reason)}"
                )

                :dream_failed
            end
          else
            {:error, reason} ->
              release_quietly(profile.id, :dream, reserved.lease_until, failed: true)

              if shadow_skip_reason?(reason) do
                Logger.info("proactive_v2_shadow kind=dream_skip reason=#{error_tag(reason)}")
                :dream_skipped
              else
                Logger.warning(
                  "proactive_v2_shadow kind=dream_failed reason=#{error_tag(reason)}"
                )

                :dream_failed
              end
          end
        rescue
          _ ->
            release_quietly(profile.id, :dream, reserved.lease_until, failed: true)
            Logger.warning("proactive_v2_shadow kind=dream_failed reason=exception")
            :dream_failed
        end
    end
  end

  defp run_wake(workspace, ctx, profile, tz, local_date, now, now_ms) do
    emit_outcome(:wake_started)

    {outcome, post_action} =
      try do
        do_run_wake(workspace, ctx, profile, tz, local_date, now, now_ms)
      rescue
        e ->
          emit_outcome(:wake_failed)
          reraise e, __STACKTRACE__
      catch
        kind, reason ->
          emit_outcome(:wake_failed)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    emit_outcome(outcome)

    case post_action do
      {:schedule_dream_safe, state} ->
        schedule_tonight_dream_safely(profile.id, tz, state, now_ms)

      {:schedule_dream, state} ->
        maybe_schedule_tonight_dream(profile.id, tz, state, now_ms)

      nil ->
        :ok
    end

    :ok
  end

  defp do_run_wake(workspace, ctx, profile, tz, local_date, now, now_ms) do
    fences = profile_fences(profile)
    enabled = MemberSourceItems.enabled_source_ids(profile)
    enabled_tks = ProactiveV2.enabled_toolkits(profile)
    allowed_sources = MapSet.new(ProactiveV2.builtin_sources() ++ enabled)
    allowed_toolkits = MapSet.new(ProactiveV2.builtin_sources() ++ enabled_tks)

    %{state: state, open_notes: open_notes} =
      ProactiveV2.load_context(profile.id,
        include_notes: true,
        allowed_sources: allowed_sources,
        allowed_toolkits: allowed_toolkits,
        now: now,
        local_date: local_date
      )

    if ProactiveV2.daily_calls_for(state, ProactiveV2.budget_date(now)) >=
         ProactiveV2.daily_call_cap() do
      Logger.info("proactive_v2_shadow kind=wake_skip reason=daily_cap")
      {:wake_skipped_policy, nil}
    else
      cursor_at = state && state.cursor_at
      cursor_item_id = state && state.cursor_item_id

      last_wake_ms =
        state && state.last_wake_at && DateTime.to_unix(state.last_wake_at, :millisecond)

      new_items =
        ProactiveV2.recent_items_since(
          profile.id,
          enabled,
          cursor_at,
          cursor_item_id,
          now,
          @wake_item_limit
        )

      new_item_events = Enum.map(new_items, &item_to_event/1)
      station_events = load_station_events(ctx.group_id, profile.user_id, workspace, now_ms)

      fresh_station? =
        Enum.any?(station_events, fn ev ->
          is_nil(last_wake_ms) or (is_integer(ev.ts_ms) and ev.ts_ms > last_wake_ms)
        end)

      recalled =
        ProactiveV2.recall_warm(profile.id, new_item_events ++ station_events, enabled,
          enabled_toolkits: enabled_tks,
          today: local_date,
          open_notes: open_notes
        )

      has_due_note? =
        Enum.any?(open_notes ++ recalled.archived, fn n ->
          n.check_at != nil and Date.compare(n.check_at, local_date) != :gt
        end)

      if new_items == [] and not fresh_station? and not has_due_note? do
        Logger.info("proactive_v2_shadow kind=wake_skip reason=idle")
        {:wake_skipped_idle, {:schedule_dream, state}}
      else
        reserve_payload =
          Map.merge(fences, %{
            expected_state_generation: state_generation(state),
            local_date: local_date
          })

        case ProactiveV2.reserve_call(profile.id, :wake, reserve_payload, now) do
          {:error, reason} ->
            Logger.info("proactive_v2_shadow kind=wake_skip reason=#{error_tag(reason)}")
            {:wake_skipped_policy, nil}

          {:ok, reserved} ->
            execute_reserved_wake(
              workspace,
              profile,
              tz,
              local_date,
              now,
              now_ms,
              allowed_sources,
              allowed_toolkits,
              reserved,
              open_notes,
              recalled,
              new_items,
              new_item_events ++ station_events
            )
        end
      end
    end
  end

  defp execute_reserved_wake(
         workspace,
         profile,
         tz,
         local_date,
         now,
         now_ms,
         allowed_sources,
         allowed_toolkits,
         reserved,
         open_notes,
         recalled,
         new_items,
         new_events
       ) do
    alias_map = Guards.build_alias_map(new_events)

    recent_decisions =
      ProactiveV2.recent_shadow_decisions(reserved.state, allowed_sources, allowed_toolkits, now)

    current_event_versions =
      MapSet.new(new_events, &{ProactiveV2.normalize_event_id(&1.id), &1.ts_ms})

    messages =
      Guards.wake_messages(%{
        locale: Comma.Accounts.locale(profile.user_id),
        timezone: tz,
        now: now,
        local_date: local_date,
        new_events: alias_map.ordered,
        recent_decisions: recent_decisions,
        current_event_versions: current_event_versions,
        open_notes: open_notes,
        recalled_archived: recalled.archived,
        recalled_invalidated: recalled.invalidated
      })

    try do
      with {:ok, raw_decoded} <-
             invoke_llm(workspace, messages, @wake_max_tokens, "comma_proactive_v2_shadow"),
           {:ok, %{notifications: raw_notifs, note_ops: note_ops}} <-
             Guards.decode_wake_response(raw_decoded) do
        all_notes = open_notes ++ recalled.archived ++ recalled.invalidated
        notes_by_id = Map.new(all_notes, &{&1.id, &1})
        existing_digests = reserved.state.sent_digests || []
        existing_today = reserved.daily_decisions
        proposed_target_note_ids = Guards.extract_proposed_target_note_ids(raw_notifs)
        {safe_note_ops, note_redacted_rejected} = Guards.sanitize_note_ops(note_ops)

        {decisions, new_digests, rejected_count} =
          Enum.reduce(raw_notifs, {[], [], 0}, fn raw, {ds, digs, rej} ->
            case Guards.validate_notification(raw, %{
                   events_by_alias: alias_map.by_alias,
                   notes_by_id: notes_by_id,
                   allowed_sources: allowed_sources,
                   allowed_toolkits: allowed_toolkits,
                   sent_digests: existing_digests ++ digs,
                   current_event_versions: current_event_versions,
                   today: local_date,
                   timezone: tz,
                   now_ms: now_ms,
                   today_accepted_count: existing_today + length(ds)
                 }) do
              {:ok, decision, digest_entry} -> {[decision | ds], [digest_entry | digs], rej}
              {:reject, _reason} -> {ds, digs, rej + 1}
            end
          end)

        advance_cursor =
          case List.last(new_items) do
            %MemberSourceItem{changed_at: at, id: id} -> {at, id}
            nil -> nil
          end

        commit_payload = %{
          expected_reset_generation: reserved.reset_generation,
          expected_revocation_generation: reserved.revocation_generation,
          expected_source_revision: reserved.source_revision,
          expected_state_generation: reserved.state_generation,
          local_date: local_date,
          call_increment: 0,
          advance_cursor: advance_cursor,
          apply_notes: true,
          note_ops: safe_note_ops,
          events_by_alias: alias_map.by_alias,
          redact_text: &Guards.redact_text/1,
          redact_url: &Guards.redact_url/1,
          proposed_target_note_ids: proposed_target_note_ids,
          shadow_decisions: Enum.reverse(decisions),
          new_digests: Enum.reverse(new_digests)
        }

        case ProactiveV2.commit_wake(profile.id, commit_payload, now) do
          {:ok, res} ->
            n = res.notes

            Logger.info(
              "proactive_v2_shadow kind=wake events=#{length(new_events)} accepted=#{res.accepted_decisions} rejected=#{rejected_count + res.dropped_cap_decisions} retired=#{n.retired} note_added=#{n.added} note_rejected=#{n.rejected + note_redacted_rejected} note_overflow=#{n.overflowed}"
            )

            {wake_commit_outcome(raw_notifs, res.accepted_decisions),
             {:schedule_dream_safe, res.state}}

          {:error, reason}
          when reason in [
                 :profile_reset,
                 :source_revoked,
                 :stale_state,
                 :profile_not_found
               ] ->
            release_quietly(profile.id, :wake, reserved.lease_until, failed: false)
            Logger.info("proactive_v2_shadow kind=wake_discarded reason=#{error_tag(reason)}")
            {:discarded, nil}

          {:error, reason} ->
            release_quietly(profile.id, :wake, reserved.lease_until, failed: true)
            Logger.warning("proactive_v2_shadow kind=wake_failed reason=#{error_tag(reason)}")
            {:wake_failed, nil}
        end
      else
        {:error, reason} ->
          if shadow_skip_reason?(reason) do
            release_quietly(profile.id, :wake, reserved.lease_until, failed: false)
            Logger.info("proactive_v2_shadow kind=wake_skip reason=#{error_tag(reason)}")
            {:wake_skipped_policy, nil}
          else
            release_quietly(profile.id, :wake, reserved.lease_until, failed: true)
            Logger.warning("proactive_v2_shadow kind=wake_failed reason=#{error_tag(reason)}")
            {:wake_failed, nil}
          end
      end
    rescue
      _ ->
        release_quietly(profile.id, :wake, reserved.lease_until, failed: true)
        Logger.warning("proactive_v2_shadow kind=wake_failed reason=exception")
        {:wake_failed, nil}
    end
  end

  # --- Helpers

  defp release_quietly(profile_id, kind, lease_until, opts) do
    ProactiveV2.release_reservation(profile_id, kind, lease_until, SystemsClock.utc_now(), opts)
  rescue
    _ -> :ok
  end

  defp profile_fences(%RecommendationProfile{} = profile) do
    %{
      expected_reset_generation: profile.proactive_reset_generation,
      expected_revocation_generation: profile.proactive_v2_revocation_generation,
      expected_source_revision: profile.source_revision
    }
  end

  defp invoke_llm(workspace, messages, max_tokens, entrypoint) do
    case SystemsRuntime.get_env(:comma_web, :proactive_v2_runner) do
      fun when is_function(fun, 4) ->
        fun.(workspace, messages, max_tokens, entrypoint)

      _ ->
        with {:ok, model} <- RecommendationRuntime.model(workspace["router_agent_id"]) do
          RecommendationRenderer.proactive_attention_v2(
            workspace,
            model,
            messages,
            max_tokens,
            @llm_timeout_ms,
            entrypoint: entrypoint
          )
        end
    end
  end

  defp check_billing(profile_id, workspace, now) do
    case ProactiveCheck.billing_cooldown_state(profile_id, now) do
      %{remaining_s: remaining_s} when remaining_s > 0 ->
        if ProactiveCheck.billing_recovered?(workspace), do: :ok, else: :billing_cooldown

      _ ->
        :ok
    end
  end

  defp state_generation(%ProactiveV2State{state_generation: g}), do: g
  defp state_generation(_), do: 0

  defp load_station_events(group_id, user_id, workspace, now_ms) do
    case ProactiveOwner.owner_station_rows_result(
           group_id,
           user_id,
           @station_row_limit,
           workspace
         ) do
      {:ok, rows} ->
        Enum.map(rows, fn row ->
          ts_ms = row.last_activity_at || row.created_at || now_ms
          status = ProactiveText.blank_to_nil(row.status) || "active"

          text =
            join_unique_parts(Guards.redact_text(row.title), Guards.redact_text(row.note))
            |> Guards.redact_text()

          url =
            if is_binary(row.url) and String.starts_with?(row.url, "https://"),
              do: Guards.redact_url(row.url),
              else: nil

          %{
            id: "station:#{row.station_id}:#{row.thread}",
            source_id: "station_task",
            toolkit: "station_task",
            channel: "station_task",
            speaker: "task(#{status})",
            owner: false,
            trust: "trusted",
            public: false,
            ts_ms: ts_ms,
            url: url,
            text: text
          }
        end)

      _ ->
        []
    end
  end

  @doc false
  def item_to_event(%MemberSourceItem{} = item) do
    untrusted? = ProactiveTrust.untrusted?(item)
    owner? = item.relationship == "authored_by_you" and not untrusted?
    facts = item.facts || %{}

    public? =
      facts["public"] == true or
        (item.relationship == "posted_where_your_work_is" and not owner? and
           facts["groupDm"] != true)

    speaker =
      (ProactiveText.blank_to_nil(facts["author"] || facts["sender"] || facts["from"]) ||
         if(owner?, do: "you", else: "other"))
      |> Guards.redact_text()

    channel =
      (ProactiveText.blank_to_nil(
         facts["channel"] || facts["channelName"] || facts["repo"] || item.app || item.toolkit
       ) || "source")
      |> Guards.redact_text()

    url =
      if not untrusted? and is_binary(item.url) and String.starts_with?(item.url, "https://"),
        do: Guards.redact_url(item.url),
        else: nil

    %{
      id: "msi:#{item.id}",
      source_id: item.source_id,
      toolkit: item.toolkit,
      channel: channel,
      speaker: speaker,
      owner: owner?,
      trust: if(untrusted?, do: "external_untrusted", else: "trusted"),
      public: public?,
      ts_ms: occurred_at_ms(facts, item.changed_at),
      url: url,
      text:
        join_unique_parts(Guards.redact_text(item.title), Guards.redact_text(item.excerpt))
        |> Guards.redact_text()
    }
  end

  defp occurred_at_ms(facts, fallback_dt) do
    raw = facts["occurredAt"] || facts["messageTimestamp"]

    case parse_ts_ms(raw) do
      ms when is_integer(ms) -> ms
      nil -> DateTime.to_unix(fallback_dt, :millisecond)
    end
  end

  defp parse_ts_ms(ms) when is_integer(ms) and ms > 0, do: ms

  defp parse_ts_ms(value) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp parse_ts_ms(_), do: nil

  defp join_unique_parts(first, second) do
    case {ProactiveText.blank_to_nil(first), ProactiveText.blank_to_nil(second)} do
      {nil, nil} -> ""
      {a, nil} -> a
      {nil, b} -> b
      {a, b} -> if b == a or String.starts_with?(b, a), do: b, else: "#{a} — #{b}"
    end
  end

  defp next_schedule(profile_id, timezone, now_ms, opts) do
    quiet_end_ms = ProactiveCheck.quiet_hours_until_ms(timezone, %{}, "ordinary", now_ms)

    cond do
      is_integer(quiet_end_ms) ->
        state = ProactiveV2.get_state(profile_id)

        case dream_slot_ms(profile_id, timezone, now_ms, quiet_end_ms, state) do
          slot_ms when is_integer(slot_ms) -> {"dream", slot_ms}
          nil -> nil
        end

      Keyword.get(opts, :immediate, false) == true ->
        {nil, now_ms}

      true ->
        {nil, next_hour_ms(now_ms, timezone) + stagger_ms(profile_id)}
    end
  end

  defp schedule_tonight_dream_safely(profile_id, tz, state, now_ms) do
    maybe_schedule_tonight_dream(profile_id, tz, state, now_ms)
  rescue
    _ ->
      Logger.warning("proactive_v2_shadow kind=dream_schedule_failed reason=exception")
      :ok
  catch
    _, _ ->
      Logger.warning("proactive_v2_shadow kind=dream_schedule_failed reason=exception")
      :ok
  end

  defp maybe_schedule_tonight_dream(profile_id, tz, state, now_ms) do
    with true <- ProactiveV2.dream_dirty?(state),
         quiet_from_ms when is_integer(quiet_from_ms) and quiet_from_ms > now_ms <-
           ProactiveCheck.quiet_hours_from_ms(tz, now_ms),
         quiet_end_ms <-
           ProactiveCheck.quiet_hours_until_ms(tz, %{}, "ordinary", quiet_from_ms + 1_000) ||
             quiet_from_ms + 11 * 3_600_000,
         target_ms when is_integer(target_ms) <-
           dream_slot_ms(profile_id, tz, quiet_from_ms + 1_000, quiet_end_ms, state) do
      schedule_job(profile_id, "dream", target_ms)
    else
      _ -> :ok
    end
  end

  defp schedule_job(profile_id, phase, target_ms) do
    scheduled_at = DateTime.from_unix!(target_ms * 1_000, :microsecond)

    args =
      if phase,
        do: %{"profile_id" => profile_id, "phase" => phase},
        else: %{"profile_id" => profile_id}

    result =
      try do
        args
        |> new(scheduled_at: scheduled_at)
        |> then(&Oban.insert(Comma.Oban, &1))
      rescue
        e ->
          emit_outcome(:enqueue_failed)
          reraise e, __STACKTRACE__
      catch
        kind, reason ->
          emit_outcome(:enqueue_failed)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    case result do
      {:ok, %Oban.Job{conflict?: true}} -> emit_outcome(:coalesced)
      {:ok, %Oban.Job{}} -> emit_outcome(:enqueued)
      {:error, _} -> emit_outcome(:enqueue_failed)
      _ -> :ok
    end

    result
  end

  defp emit_outcome(outcome), do: Telemetry.emit_proactive_v2_outcome(outcome)

  defp wake_commit_outcome(_raw_notifs, accepted) when is_integer(accepted) and accepted > 0,
    do: :wake_committed_accepted

  defp wake_commit_outcome([], _accepted), do: :wake_committed_empty
  defp wake_commit_outcome(_raw_notifs, _accepted), do: :wake_committed_all_rejected

  @doc false
  def stagger_ms(profile_id) when is_binary(profile_id) do
    :erlang.phash2({:proactive_v2, profile_id}, @stagger_window_seconds) * 1_000
  end

  @doc false
  def next_hour_ms(now_ms, timezone) when is_integer(now_ms) do
    hour_ms = 3_600_000

    with tz when is_binary(tz) and tz != "" <- timezone,
         {:ok, utc} <- DateTime.from_unix(now_ms, :millisecond),
         {:ok, local} <- DateTime.shift_zone(utc, tz) do
      sub_ms = Integer.mod(now_ms, 1_000)
      delta_ms = hour_ms - local.minute * 60_000 - local.second * 1_000 - sub_ms
      now_ms + if(delta_ms <= 0, do: hour_ms, else: delta_ms)
    else
      _ -> (div(now_ms, hour_ms) + 1) * hour_ms
    end
  end

  defp dream_slot_ms(profile_id, timezone, now_ms, quiet_end_ms, state) do
    with {:ok, end_utc} <- DateTime.from_unix(quiet_end_ms, :millisecond),
         {:ok, end_local} <- DateTime.shift_zone(end_utc, timezone),
         {:ok, base_dt} <-
           build_local_dt(DateTime.to_date(end_local), @dream_target_hour, timezone) do
      base_ms = DateTime.to_unix(base_dt, :millisecond) + stagger_ms(profile_id)
      due_ms = ProactiveV2.dream_due_at_ms(state) || base_ms
      slot_ms = Enum.max([base_ms, now_ms, due_ms])
      if slot_ms < quiet_end_ms, do: slot_ms, else: nil
    else
      _ -> nil
    end
  end

  defp build_local_dt(date, hour, timezone) do
    case DateTime.new(date, Time.new!(hour, 0, 0), timezone) do
      {:ok, dt} -> {:ok, dt}
      {:ambiguous, dt, _} -> {:ok, dt}
      {:gap, _before, after_dt} -> {:ok, after_dt}
      other -> other
    end
  end

  defp local_date(now, tz) do
    case DateTime.shift_zone(now, tz) do
      {:ok, local} -> DateTime.to_date(local)
      _ -> DateTime.to_date(now)
    end
  end

  @policy_skip_reasons ~w(model_not_in_plan hosted_model_policy_conflict hosted_model_policy_unavailable)

  defp shadow_skip_reason?({:shadow_route_ineligible, _}), do: true
  defp shadow_skip_reason?({:billing_unavailable, r}) when r in @policy_skip_reasons, do: true
  defp shadow_skip_reason?({:provider_unavailable, r, _}) when r in @policy_skip_reasons, do: true
  defp shadow_skip_reason?(_), do: false

  @doc false
  def error_tag(:daily_cap), do: "daily_cap"
  def error_tag(:not_due), do: "not_due"
  def error_tag(:already_reserved), do: "already_reserved"
  def error_tag(:profile_reset), do: "profile_reset"
  def error_tag(:source_revoked), do: "source_revoked"
  def error_tag(:stale_state), do: "stale_state"
  def error_tag(:profile_not_found), do: "profile_not_found"
  def error_tag(:invalid_response_shape), do: "invalid_response_shape"
  def error_tag(:invalid_briefing_content), do: "invalid_briefing_content"
  def error_tag(:insufficient_credits), do: "insufficient_credits"
  def error_tag(:model_timed_out), do: "model_timed_out"
  def error_tag(:model_request_failed), do: "model_request_failed"
  def error_tag(:not_found), do: "not_found"
  def error_tag({:shadow_route_ineligible, :non_platform_route}), do: "non_platform_route"
  def error_tag({:shadow_route_ineligible, :platform_deduct_route}), do: "platform_deduct_route"

  def error_tag({:shadow_route_ineligible, :platform_record_unavailable}),
    do: "platform_record_unavailable"

  def error_tag({:shadow_route_ineligible, :billing_owner_missing}), do: "billing_owner_missing"
  def error_tag({:shadow_route_ineligible, :billing_owner_mismatch}), do: "billing_owner_mismatch"

  def error_tag({:billing_unavailable, r}) when r in @policy_skip_reasons, do: r
  def error_tag({:provider_unavailable, r, _}) when r in @policy_skip_reasons, do: r
  def error_tag({:billing_unavailable, "account_inactive"}), do: "account_inactive"
  def error_tag({:billing_unavailable, "missing_account"}), do: "missing_account"
  def error_tag({:billing_unavailable, "sandbox_restricted"}), do: "sandbox_restricted"
  def error_tag({:billing_unavailable, _}), do: "billing_unavailable"
  def error_tag({:provider_unavailable, _, _}), do: "provider_unavailable"
  def error_tag({:model_error, _}), do: "model_error"
  def error_tag(_), do: "unknown_error"
end
