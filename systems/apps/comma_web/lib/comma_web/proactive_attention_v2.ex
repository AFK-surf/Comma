defmodule CommaWeb.ProactiveAttentionV2 do
  @moduledoc """
  Default-off, strictly shadow-only Oban worker for personal Proactive V2.

  Runs on `:comma_recommendations` so shadow evaluation never contends with
  `:comma_external` polling. Coalesces active-hour (`09:00-22:00` local) wakes
  to the next local hour boundary and runs gated daily Dreaming during night
  quiet hours (`22:00-09:00` local, targeting `03:00`) only when notes are
  dirty (or before an active-hour wake for non-local/UTC timezones).

  Produces zero Home messages, zero `MailInteraction` writes, zero `proactive_tr`
  writes, zero `MemberSourceItem.attention` mutations, and zero external IM sends.
  """
  use Oban.Worker,
    queue: :comma_recommendations,
    max_attempts: 2,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      states: :incomplete
    ]

  require Logger

  alias Comma.{MemberSourceItems, ProactiveText, ProactiveV2, Repo}
  alias Comma.Data.{MemberSourceItem, ProactiveV2State, RecommendationProfile}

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
  @raw_owner_limit 40
  @raw_owner_lookback_days 5
  @dream_raw_limit 200
  @wake_max_tokens 8_192
  @dream_max_tokens 16_384
  @llm_timeout_ms 60_000
  @dream_target_hour 3

  @impl Oban.Worker
  def timeout(_job), do: 150_000

  @doc """
  Enqueues a coalesced shadow run for `profile` when shadow mode is enabled and
  `profile.user_id` is allowlisted. O(1) no-op otherwise (zero DB queries).
  """
  def maybe_enqueue(profile, opts \\ [])

  def maybe_enqueue(
        %RecommendationProfile{id: profile_id, user_id: user_id} = profile,
        opts
      )
      when is_binary(profile_id) and is_list(opts) do
    if not ProactiveV2.shadow_enabled_for?(user_id) do
      :ok
    else
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)
      bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true

      if not bypass_billing? and ProactiveCheck.billing_cooldown_active?(profile_id, now) do
        {:ok, :billing_cooldown}
      else
        {phase, scheduled_ms} = next_schedule(profile.timezone, now_ms, opts)
        schedule_job(profile_id, phase, scheduled_ms)
      end
    end
  end

  def maybe_enqueue(_other, _opts), do: :ok

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"profile_id" => profile_id} = args}) when is_binary(profile_id) do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    with %RecommendationProfile{} = profile <- Repo.get(RecommendationProfile, profile_id),
         true <- ProactiveV2.shadow_enabled_for?(profile.user_id),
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
            Logger.info("proactive_v2_shadow kind=dream_skip reason=outside_quiet_hours")
            :ok
          end

        true ->
          handle_active_hours(workspace, ctx, profile, tz, local_date, now, now_ms)
      end
    else
      _ -> :ok
    end
  end

  def perform(_job), do: :ok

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
    target = dream_slot_ms(tz, now_ms, quiet_end_ms)

    cond do
      phase != "dream" ->
        # A delayed regular wake landing inside quiet hours hands off Dreaming to the dedicated phase job.
        if ProactiveV2.dream_due?(state, DateTime.from_unix!(target * 1_000, :microsecond)) do
          schedule_job(profile.id, "dream", target)
        end

        :ok

      not ProactiveV2.dream_due?(state, now) ->
        Logger.info("proactive_v2_shadow kind=dream_skip reason=not_due")
        :ok

      not force_dream? and now_ms < target ->
        {:snooze, max(div(target - now_ms, 1_000), 60)}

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
        :ok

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
               {:ok, %{note_ops: ops}} <- Guards.decode_dream_response(raw_decoded) do
            commit_payload = %{
              expected_reset_generation: reserved.reset_generation,
              expected_revocation_generation: reserved.revocation_generation,
              expected_source_revision: reserved.source_revision,
              expected_state_generation: reserved.state_generation,
              local_date: local_date,
              call_increment: 0,
              note_ops: ops,
              events_by_alias: alias_map.by_alias,
              reset_dirty: true
            }

            case ProactiveV2.commit_dream(profile.id, commit_payload, now) do
              {:ok, res} ->
                n = res.notes

                Logger.info(
                  "proactive_v2_shadow kind=dream added=#{n.added} corrected=#{n.corrected} closed=#{n.closed} invalidated=#{n.invalidated} merged=#{n.merged} rejected=#{n.rejected} truncated=#{n.truncated}"
                )

                :ok

              {:error, reason}
              when reason in [
                     :profile_reset,
                     :source_revoked,
                     :stale_state,
                     :shadow_disabled,
                     :profile_not_found
                   ] ->
                release_quietly(profile.id, :dream, reserved.lease_until, failed: false)

                Logger.info(
                  "proactive_v2_shadow kind=dream_discarded reason=#{error_tag(reason)}"
                )

                :ok

              {:error, reason} ->
                release_quietly(profile.id, :dream, reserved.lease_until, failed: true)

                Logger.warning(
                  "proactive_v2_shadow kind=dream_failed reason=#{error_tag(reason)}"
                )

                :ok
            end
          else
            {:error, reason} ->
              release_quietly(profile.id, :dream, reserved.lease_until, failed: true)
              Logger.warning("proactive_v2_shadow kind=dream_failed reason=#{error_tag(reason)}")
              :ok
          end
        rescue
          _ ->
            release_quietly(profile.id, :dream, reserved.lease_until, failed: true)
            Logger.warning("proactive_v2_shadow kind=dream_failed reason=exception")
            :ok
        end
    end
  end

  defp run_wake(workspace, ctx, profile, tz, local_date, now, now_ms) do
    notes_enabled? = ProactiveV2.notes_enabled?()
    fences = profile_fences(profile)
    enabled = MemberSourceItems.enabled_source_ids(profile)
    enabled_tks = ProactiveV2.enabled_toolkits(profile)
    allowed_sources = MapSet.new(ProactiveV2.builtin_sources() ++ enabled)
    allowed_toolkits = MapSet.new(ProactiveV2.builtin_sources() ++ enabled_tks)

    %{state: state, open_notes: open_notes} =
      ProactiveV2.load_context(profile.id,
        include_notes: notes_enabled?,
        allowed_sources: allowed_sources,
        allowed_toolkits: allowed_toolkits,
        now: now,
        local_date: local_date
      )

    if ProactiveV2.daily_calls_for(state, ProactiveV2.budget_date(now)) >=
         ProactiveV2.daily_call_cap() do
      Logger.info("proactive_v2_shadow kind=wake_skip reason=daily_cap")
      :ok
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
        if notes_enabled? do
          ProactiveV2.recall_warm(profile.id, new_item_events ++ station_events, enabled,
            enabled_toolkits: enabled_tks,
            today: local_date,
            open_notes: open_notes
          )
        else
          %{archived: [], invalidated: []}
        end

      has_due_note? =
        notes_enabled? and
          Enum.any?(open_notes ++ recalled.archived, fn n ->
            n.check_at != nil and Date.compare(n.check_at, local_date) != :gt
          end)

      if new_items == [] and not fresh_station? and not has_due_note? do
        Logger.info("proactive_v2_shadow kind=wake_skip reason=idle")
        maybe_schedule_tonight_dream(profile.id, tz, state, now_ms)
        :ok
      else
        reserve_payload =
          Map.merge(fences, %{
            expected_state_generation: state_generation(state),
            local_date: local_date
          })

        case ProactiveV2.reserve_call(profile.id, :wake, reserve_payload, now) do
          {:error, reason} ->
            Logger.info("proactive_v2_shadow kind=wake_skip reason=#{error_tag(reason)}")
            :ok

          {:ok, reserved} ->
            execute_reserved_wake(
              workspace,
              profile,
              tz,
              local_date,
              now,
              now_ms,
              notes_enabled?,
              enabled,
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
         notes_enabled?,
         enabled,
         allowed_sources,
         allowed_toolkits,
         reserved,
         open_notes,
         recalled,
         new_items,
         new_events
       ) do
    new_id_set = MapSet.new(new_events, & &1.id)

    owner_events =
      if notes_enabled?,
        do: [],
        else: load_recent_owner_events(profile.id, enabled, now, new_id_set)

    alias_map = Guards.build_alias_map(new_events ++ owner_events)

    new_aliased =
      Enum.filter(alias_map.ordered, fn {_a, ev} -> MapSet.member?(new_id_set, ev.id) end)

    owner_aliased =
      Enum.reject(alias_map.ordered, fn {_a, ev} -> MapSet.member?(new_id_set, ev.id) end)

    messages =
      Guards.wake_messages(%{
        locale: Comma.Accounts.locale(profile.user_id),
        timezone: tz,
        now: now,
        local_date: local_date,
        notes_enabled: notes_enabled?,
        new_events: new_aliased,
        recent_owner_events: owner_aliased,
        open_notes: open_notes,
        recalled_archived: recalled.archived,
        recalled_invalidated: recalled.invalidated
      })

    try do
      with {:ok, raw_decoded} <-
             invoke_llm(workspace, messages, @wake_max_tokens, "comma_proactive_v2_shadow"),
           {:ok, %{notifications: raw_notifs, note_ops: note_ops}} <-
             Guards.decode_wake_response(raw_decoded, notes_enabled?) do
        all_notes = open_notes ++ recalled.archived ++ recalled.invalidated
        notes_by_id = Map.new(all_notes, &{&1.id, &1})
        existing_digests = reserved.state.sent_digests || []
        existing_today = reserved.daily_decisions

        {decisions, new_digests, rejected_count} =
          Enum.reduce(raw_notifs, {[], [], 0}, fn raw, {ds, digs, rej} ->
            case Guards.validate_notification(raw, %{
                   events_by_alias: alias_map.by_alias,
                   notes_by_id: notes_by_id,
                   allowed_sources: allowed_sources,
                   allowed_toolkits: allowed_toolkits,
                   sent_digests: existing_digests ++ digs,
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
          apply_notes: notes_enabled?,
          note_ops: if(notes_enabled?, do: note_ops, else: []),
          events_by_alias: alias_map.by_alias,
          shadow_decisions: Enum.reverse(decisions),
          new_digests: Enum.reverse(new_digests)
        }

        case ProactiveV2.commit_wake(profile.id, commit_payload, now) do
          {:ok, res} ->
            n = res.notes

            Logger.info(
              "proactive_v2_shadow kind=wake notes_enabled=#{notes_enabled?} events=#{length(new_events)} accepted=#{res.accepted_decisions} rejected=#{rejected_count + res.dropped_cap_decisions} note_added=#{n.added} note_overflow=#{n.overflowed}"
            )

            maybe_schedule_tonight_dream(profile.id, tz, res.state, now_ms)
            :ok

          {:error, reason}
          when reason in [
                 :profile_reset,
                 :source_revoked,
                 :stale_state,
                 :shadow_disabled,
                 :profile_not_found
               ] ->
            release_quietly(profile.id, :wake, reserved.lease_until, failed: false)
            Logger.info("proactive_v2_shadow kind=wake_discarded reason=#{error_tag(reason)}")
            :ok

          {:error, reason} ->
            release_quietly(profile.id, :wake, reserved.lease_until, failed: true)
            Logger.warning("proactive_v2_shadow kind=wake_failed reason=#{error_tag(reason)}")
            :ok
        end
      else
        {:error, reason} ->
          release_quietly(profile.id, :wake, reserved.lease_until, failed: true)
          Logger.warning("proactive_v2_shadow kind=wake_failed reason=#{error_tag(reason)}")
          :ok
      end
    rescue
      _ ->
        release_quietly(profile.id, :wake, reserved.lease_until, failed: true)
        Logger.warning("proactive_v2_shadow kind=wake_failed reason=exception")
        :ok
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

          text = join_unique_parts(row.title, row.note)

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
            url: if(is_binary(row.url) and String.starts_with?(row.url, "https://"), do: row.url),
            text: text
          }
        end)

      _ ->
        []
    end
  end

  defp load_recent_owner_events(profile_id, enabled, now, exclude_ids) do
    since = DateTime.add(now, -@raw_owner_lookback_days * 86_400, :second)

    profile_id
    |> ProactiveV2.recent_owner_items(enabled, since, @raw_owner_limit + MapSet.size(exclude_ids))
    |> Enum.reject(&ProactiveTrust.untrusted?/1)
    |> Enum.map(&item_to_event/1)
    |> Enum.reject(&MapSet.member?(exclude_ids, &1.id))
    |> Enum.take(-@raw_owner_limit)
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
      ProactiveText.blank_to_nil(facts["author"] || facts["sender"] || facts["from"]) ||
        if(owner?, do: "you", else: "other")

    channel =
      ProactiveText.blank_to_nil(
        facts["channel"] || facts["channelName"] || facts["repo"] || item.app || item.toolkit
      ) || "source"

    url =
      if not untrusted? and is_binary(item.url) and String.starts_with?(item.url, "https://"),
        do: item.url,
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
      text: join_unique_parts(item.title, item.excerpt)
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

  defp next_schedule(timezone, now_ms, opts) do
    quiet_end_ms = ProactiveCheck.quiet_hours_until_ms(timezone, %{}, "ordinary", now_ms)

    cond do
      is_integer(quiet_end_ms) and ProactiveV2.dream_enabled?() ->
        {"dream", dream_slot_ms(timezone, now_ms, quiet_end_ms)}

      is_integer(quiet_end_ms) ->
        {nil, quiet_end_ms}

      Keyword.get(opts, :immediate, false) == true ->
        {nil, now_ms}

      true ->
        {nil, next_hour_ms(now_ms, timezone)}
    end
  end

  defp maybe_schedule_tonight_dream(profile_id, tz, state, now_ms) do
    if ProactiveV2.dream_enabled?() do
      case ProactiveCheck.quiet_hours_from_ms(tz, now_ms) do
        quiet_from_ms when is_integer(quiet_from_ms) and quiet_from_ms > now_ms ->
          quiet_end_ms =
            ProactiveCheck.quiet_hours_until_ms(tz, %{}, "ordinary", quiet_from_ms + 1_000) ||
              quiet_from_ms + 11 * 3_600_000

          target = dream_slot_ms(tz, quiet_from_ms + 1_000, quiet_end_ms)

          if ProactiveV2.dream_due?(state, DateTime.from_unix!(target * 1_000, :microsecond)) do
            schedule_job(profile_id, "dream", target)
          end

        _ ->
          :ok
      end
    end
  end

  defp schedule_job(profile_id, phase, target_ms) do
    scheduled_at = DateTime.from_unix!(target_ms * 1_000, :microsecond)

    args =
      if phase,
        do: %{"profile_id" => profile_id, "phase" => phase},
        else: %{"profile_id" => profile_id}

    args
    |> new(scheduled_at: scheduled_at)
    |> then(&Oban.insert(Comma.Oban, &1))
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

  defp dream_slot_ms(timezone, now_ms, quiet_end_ms) do
    with {:ok, end_utc} <- DateTime.from_unix(quiet_end_ms, :millisecond),
         {:ok, end_local} <- DateTime.shift_zone(end_utc, timezone),
         {:ok, target_dt} <-
           build_local_dt(DateTime.to_date(end_local), @dream_target_hour, timezone) do
      target_ms = DateTime.to_unix(target_dt, :millisecond)
      max(target_ms, now_ms) |> min(quiet_end_ms)
    else
      _ -> quiet_end_ms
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

  defp error_tag(:daily_cap), do: "daily_cap"
  defp error_tag(:not_due), do: "not_due"
  defp error_tag(:already_reserved), do: "already_reserved"
  defp error_tag(:profile_reset), do: "profile_reset"
  defp error_tag(:source_revoked), do: "source_revoked"
  defp error_tag(:stale_state), do: "stale_state"
  defp error_tag(:shadow_disabled), do: "shadow_disabled"
  defp error_tag(:profile_not_found), do: "profile_not_found"
  defp error_tag(:invalid_response_shape), do: "invalid_response_shape"
  defp error_tag(:invalid_briefing_content), do: "invalid_briefing_content"
  defp error_tag(:insufficient_credits), do: "insufficient_credits"
  defp error_tag(:model_timed_out), do: "model_timed_out"
  defp error_tag(:model_request_failed), do: "model_request_failed"
  defp error_tag(:not_found), do: "not_found"
  defp error_tag({:billing_unavailable, _}), do: "billing_unavailable"
  defp error_tag({:provider_unavailable, _, _}), do: "provider_unavailable"
  defp error_tag({:model_error, _}), do: "model_error"
  defp error_tag(_), do: "unknown_error"
end
