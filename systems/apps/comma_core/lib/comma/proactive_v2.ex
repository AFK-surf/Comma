defmodule Comma.ProactiveV2 do
  @moduledoc """
  Always-on, strictly shadow-only state and tiered note store for personal
  Proactive V2 (`comma_proactive_v2_states`, `comma_proactive_v2_notes`).

  Notes are disposable caches anchored to immutable server-copied source
  snippets (`title` and `excerpt` from `MemberSourceItem` or station metadata):
  - Hot tier (`status == "open"`): at most 12 `pref` notes (90-day TTL, strictly
    `BY_OWNER`, `trusted`, and `private`) and 16 `hot` notes (14-day TTL, or
    until `check_at` capped at 90 days).
  - Warm archive (`status == "archived"`): trusted overflow demoted rather than
    deleted; recalled per event with `invalidated` rows excluded from the
    archived top-K pool and returned separately as negative guards.
  - Visibility: `"private"` requires at least one `trusted` + `"private"`
    contributing event or note; `"public"` and `external_untrusted` sources
    never launder into `"private"`.
  - Lifecycle: `closed` (resolved) is distinct from `invalidated` (explicit
    contradiction or misattribution, with `invalid_at` and `invalid_reason`).
  - Revocation: `purge_source/2`, `purge_toolkits/2`, `retain_sources/3`, and
    `purge_profile/1` run under the `RecommendationProfile` `FOR UPDATE` lock
    inside `Comma.MemberSourceItems` transactions, hard-delete across every
    status, strip matching shadow decisions/digests, and increment
    `proactive_v2_revocation_generation` on the profile (plus `state_generation`
    when a state row exists) so in-flight runs before async re-discovery cannot
    write back.
  - Reservation and fencing: `reserve_call/4` reserves the monotonic daily LLM
    call cap (30/day) and wake/dream lease atomically before inference.
    `commit_wake/3` and `commit_dream/3` verify `proactive_reset_generation`,
    `proactive_v2_revocation_generation`, `source_revision`, `state_generation`,
    and currently enabled source IDs and toolkits, and enforce the monotonic
    daily decision cap (15/day) independently of trimmed `shadow_decisions`.
  """

  import Ecto.Query

  alias Comma.Data.{
    MemberSourceItem,
    ProactiveV2Note,
    ProactiveV2State,
    RecommendationProfile
  }

  alias Comma.{MemberSourceItems, ProactiveText, Repo}

  @builtin_sources ["station_task"]
  @allowed_kinds ~w(preference decision open_question commitment observation reminder)
  @allowed_occurrences ~w(once recurring)
  @max_anchor_updates 3
  @max_anchor_update_bytes 200
  @anchor_max_pg_bytes 4_000
  @pref_cap 12
  @hot_cap 16
  @pref_ttl_days 90
  @hot_ttl_days 14
  @hot_check_at_max_days 90
  @archived_cap 500
  @closed_retention_days 30
  @invalidated_retention_days 90
  @dream_interval_hours 24
  @dream_min_dirty 1
  @daily_call_cap 30
  @daily_decision_cap 15
  @call_lease_seconds 180
  @dream_failure_cooldown_seconds 3_600
  @sent_digest_ttl_days 7
  @sent_digest_cap 200
  @sent_digest_max_bytes 50_000
  @shadow_decision_ttl_days 14
  @shadow_decision_cap 100
  @shadow_decision_max_bytes 100_000
  @max_cite_ids 20
  @max_note_ops 24
  @recall_archived_scan_limit 250
  @recall_invalidated_scan_limit 150
  @recall_per_event 2
  @recall_total_cap 8
  @recall_due_scan_limit 20
  @recall_due_archived_cap 4
  @recall_due_lookback_days 3
  @recall_invalidated_cap 4
  @initial_lookback_hours 24
  @dream_raw_lookback_hours 48

  @en_stopwords MapSet.new(~w(
    the and for with that this from have will your you are was were not but can
    all one out use now new get has had its our too any may how who why did does
    into over also just only more than then when what some been here there their
    they them about would could should still using which while each both such
    same very much many most onto upon
  ))

  @cjk_stopwords MapSet.new(~w(
    我们 你们 他们 这个 那个 这里 那里 可以 应该 需要 已经 没有 不是 一个 一些
    什么 怎么 为什 如果 因为 所以 但是 然后 还是 或者 时候 现在 之前 之后 今天
    明天 昨天 一下 进行 使用 问题 处理 确认 查看 更新 支持 系统 大家 好的 收到
    谢谢 觉得 感觉 希望 目前 最近 稍微
  ))

  def enabled_toolkits(%RecommendationProfile{sources: sources}) do
    for %{"enabled" => true} = s <- sources || [],
        tk = s["toolkit"] || s["appId"],
        is_binary(tk) and tk != "",
        uniq: true,
        do: tk
  end

  def pref_cap, do: @pref_cap
  def hot_cap, do: @hot_cap
  def daily_call_cap, do: @daily_call_cap
  def daily_decision_cap, do: @daily_decision_cap
  def max_note_ops, do: @max_note_ops
  def builtin_sources, do: @builtin_sources
  def initial_lookback_hours, do: @initial_lookback_hours
  def dream_raw_lookback_hours, do: @dream_raw_lookback_hours

  def dream_dirty?(state), do: ((state && state.dirty_notes_count) || 0) >= @dream_min_dirty

  def dream_due_at_ms(state) do
    case state && state.last_dream_at do
      %DateTime{} = last ->
        Integer.floor_div(DateTime.to_unix(last, :microsecond) + 999, 1_000) +
          @dream_interval_hours * 3_600_000

      _ ->
        nil
    end
  end

  def dream_due?(state, %DateTime{} = now) do
    dream_dirty?(state) and
      case state && state.last_dream_at do
        nil -> true
        %DateTime{} = last -> DateTime.diff(now, last, :second) >= @dream_interval_hours * 3600
      end
  end

  @doc "Fixed UTC calendar date used for monotonic daily call and decision budgets."
  def budget_date(%DateTime{} = now), do: DateTime.to_date(now)

  def daily_calls_for(%ProactiveV2State{daily_call_date: d, daily_calls: c}, %Date{} = date) do
    if is_binary(d) and d >= Date.to_iso8601(date), do: c, else: 0
  end

  def daily_calls_for(_, _), do: 0

  def daily_decisions_for(
        %ProactiveV2State{daily_decision_date: d, daily_decisions: c},
        %Date{} = date
      ) do
    if is_binary(d) and d >= Date.to_iso8601(date), do: c, else: 0
  end

  def daily_decisions_for(_, _), do: 0

  defp monotonic_date_str(prev, %Date{} = date) do
    cur = Date.to_iso8601(date)
    if is_binary(prev) and prev > cur, do: prev, else: cur
  end

  # --- Reads

  def get_state(profile_id) when is_binary(profile_id) do
    Repo.get(ProactiveV2State, profile_id)
  end

  def load_context(profile_id, opts \\ []) when is_binary(profile_id) do
    state = get_state(profile_id)
    include_notes? = Keyword.get(opts, :include_notes, true) == true
    allowed_sources = Keyword.get(opts, :allowed_sources)
    allowed_toolkits = Keyword.get(opts, :allowed_toolkits)
    now = Keyword.get(opts, :now)
    today = Keyword.get(opts, :local_date)

    open_notes =
      if include_notes? do
        from(n in ProactiveV2Note,
          where: n.profile_id == ^profile_id and n.status == "open",
          order_by: [asc: n.lane, desc: n.updated_at, asc: n.id],
          limit: ^(@pref_cap + @hot_cap + 8)
        )
        |> Repo.all()
        |> filter_allowed_notes(allowed_sources, allowed_toolkits)
        |> filter_unexpired_notes(now, today)
      else
        []
      end

    %{state: state, open_notes: open_notes}
  end

  def recent_items_since(profile_id, enabled_source_ids, cursor_at, cursor_item_id, now, limit)
      when is_binary(profile_id) and is_list(enabled_source_ids) and is_integer(limit) and
             limit > 0 do
    if enabled_source_ids == [] do
      []
    else
      base =
        from(i in MemberSourceItem,
          where:
            i.profile_id == ^profile_id and i.source_id in ^enabled_source_ids and
              not i.baseline,
          order_by: [asc: i.changed_at, asc: i.id],
          limit: ^limit
        )

      query =
        case {cursor_at, cursor_item_id} do
          {%DateTime{} = at, id} when is_binary(id) ->
            from(i in base,
              where: i.changed_at > ^at or (i.changed_at == ^at and i.id > ^id)
            )

          {%DateTime{} = at, _} ->
            from(i in base, where: i.changed_at > ^at)

          _ ->
            since = DateTime.add(now, -@initial_lookback_hours * 3600, :second)
            from(i in base, where: i.changed_at >= ^since)
        end

      Repo.all(query)
    end
  end

  def recent_raw_items(profile_id, enabled_source_ids, since, limit)
      when is_binary(profile_id) and is_list(enabled_source_ids) and is_integer(limit) and
             limit > 0 do
    if enabled_source_ids == [] do
      []
    else
      from(i in MemberSourceItem,
        where:
          i.profile_id == ^profile_id and i.source_id in ^enabled_source_ids and
            i.changed_at >= ^since,
        order_by: [desc: i.changed_at, desc: i.id],
        limit: ^limit
      )
      |> Repo.all()
      |> Enum.reverse()
    end
  end

  def shadow_decisions(profile_id, limit \\ 50)
      when is_binary(profile_id) and is_integer(limit) and limit > 0 do
    with %RecommendationProfile{} = profile <- Repo.get(RecommendationProfile, profile_id),
         %ProactiveV2State{shadow_decisions: list} when is_list(list) <- get_state(profile_id) do
      allowed_sources =
        MapSet.new(@builtin_sources ++ MemberSourceItems.enabled_source_ids(profile))

      allowed_toolkits = MapSet.new(@builtin_sources ++ enabled_toolkits(profile))

      {kept, _} = filter_allowed_entries(list, allowed_sources, allowed_toolkits)
      kept |> Enum.reverse() |> Enum.take(limit)
    else
      _ -> []
    end
  end

  @doc """
  Returns `"recurring"` or `"once"` for a `hot` note (defaulting to `"once"`),
  and `nil` for `pref` notes.
  """
  def note_occurrence(%ProactiveV2Note{lane: "hot", anchor: anchor}) do
    if get_in(anchor || %{}, ["occurrence"]) == "recurring", do: "recurring", else: "once"
  end

  def note_occurrence(_), do: nil

  @doc false
  def normalize_event_id(id) when is_binary(id) do
    if byte_size(id) <= 160 do
      id
    else
      digest = :crypto.hash(:sha256, id) |> Base.encode16(case: :lower) |> binary_part(0, 24)
      ProactiveText.slice_utf8(id, 134) <> "#" <> digest
    end
  end

  def normalize_event_id(_), do: ""

  @doc """
  Returns up to `limit` newest shadow decisions from the last 7 days on `state`
  whose non-empty `source_ids` and `toolkits` are all currently allowed and
  whose `at_ms` is a valid non-future integer timestamp within the window.
  """
  def recent_shadow_decisions(
        state,
        allowed_sources,
        allowed_toolkits,
        now,
        limit \\ 10
      )

  def recent_shadow_decisions(
        %ProactiveV2State{shadow_decisions: list},
        allowed_sources,
        allowed_toolkits,
        %DateTime{} = now,
        limit
      )
      when is_list(list) and is_integer(limit) and limit > 0 do
    with %MapSet{} = src_set <- to_mapset(allowed_sources),
         %MapSet{} = tk_set <- to_mapset(allowed_toolkits) do
      now_ms = DateTime.to_unix(now, :millisecond)
      cutoff_ms = now_ms - @sent_digest_ttl_days * 86_400 * 1_000
      {kept, _} = filter_allowed_entries(list, src_set, tk_set)

      kept
      |> Enum.filter(fn entry ->
        ms = entry["at_ms"]
        is_integer(ms) and ms >= cutoff_ms and ms <= now_ms
      end)
      |> Enum.reverse()
      |> Enum.take(limit)
    else
      _ -> []
    end
  end

  def recent_shadow_decisions(_, _, _, _, _), do: []

  def notes_summary(profile_id) when is_binary(profile_id) do
    rows =
      from(n in ProactiveV2Note,
        where: n.profile_id == ^profile_id,
        group_by: [n.status, n.lane],
        select: {n.status, n.lane, count(n.id)}
      )
      |> Repo.all()

    Enum.reduce(rows, %{}, fn {status, lane, count}, acc ->
      Map.update(acc, status, %{lane => count}, &Map.put(&1, lane, count))
    end)
  end

  @doc """
  Recalls trusted, non-revoked warm-archive notes for `events`.

  `archived` rows are scored **per event** (deduplicated, capped at 8) with
  document frequency computed strictly from queries so a noisy window cannot
  crowd out one rare match, plus up to 4 due prospective archived notes
  (`check_at` within the last 3 days, fetched with headroom before filtering).
  `invalidated` rows are excluded from the archived pool and matched separately
  as negative guards.
  """
  def recall_warm(profile_id, events, enabled_source_ids, opts \\ [])
      when is_binary(profile_id) and is_list(events) and is_list(enabled_source_ids) do
    today = Keyword.get_lazy(opts, :today, fn -> DateTime.to_date(SystemsClock.utc_now()) end)
    open_notes = Keyword.get(opts, :open_notes, [])
    allowed_sources = MapSet.new(@builtin_sources ++ enabled_source_ids)

    allowed_toolkits =
      case Keyword.get(opts, :enabled_toolkits) do
        list when is_list(list) -> MapSet.new(@builtin_sources ++ list)
        %MapSet{} = set -> set
        _ -> nil
      end

    archived =
      from(n in ProactiveV2Note,
        where: n.profile_id == ^profile_id and n.status == "archived" and n.trust == "trusted",
        order_by: [desc: n.updated_at, desc: n.id],
        limit: ^@recall_archived_scan_limit
      )
      |> Repo.all()
      |> filter_allowed_notes(allowed_sources, allowed_toolkits)

    due_archived = fetch_due_archived(profile_id, today, allowed_sources, allowed_toolkits)

    invalidated =
      from(n in ProactiveV2Note,
        where: n.profile_id == ^profile_id and n.status == "invalidated" and n.trust == "trusted",
        order_by: [desc: n.updated_at, desc: n.id],
        limit: ^@recall_invalidated_scan_limit
      )
      |> Repo.all()
      |> filter_allowed_notes(allowed_sources, allowed_toolkits)

    event_token_sets =
      events
      |> Enum.map(&tokenize(event_search_text(&1)))
      |> Enum.reject(&(MapSet.size(&1) == 0))

    archived_entries = Enum.map(archived, &{&1, tokenize(note_search_text(&1))})

    matched_archived =
      match_per_query(event_token_sets, archived_entries, @recall_per_event, @recall_total_cap)

    recalled_archived =
      (due_archived ++ matched_archived)
      |> Enum.uniq_by(& &1.id)
      |> Enum.take(@recall_total_cap + @recall_due_archived_cap)

    guard_queries =
      (event_token_sets ++
         Enum.map(open_notes ++ recalled_archived, &tokenize(note_search_text(&1))))
      |> Enum.reject(&(MapSet.size(&1) == 0))

    invalidated_entries = Enum.map(invalidated, &{&1, tokenize(note_search_text(&1))})

    recalled_invalidated =
      match_per_query(guard_queries, invalidated_entries, 1, @recall_invalidated_cap)

    %{archived: recalled_archived, invalidated: recalled_invalidated}
  end

  defp fetch_due_archived(profile_id, %Date{} = today, allowed_sources, allowed_toolkits) do
    floor_date = Date.add(today, -@recall_due_lookback_days)

    from(n in ProactiveV2Note,
      where:
        n.profile_id == ^profile_id and n.status == "archived" and n.trust == "trusted" and
          not is_nil(n.check_at) and n.check_at >= ^floor_date and n.check_at <= ^today,
      order_by: [asc: n.check_at, desc: n.updated_at, asc: n.id],
      limit: ^@recall_due_scan_limit
    )
    |> Repo.all()
    |> filter_allowed_notes(allowed_sources, allowed_toolkits)
    |> Enum.take(@recall_due_archived_cap)
  end

  # --- Pre-call reservation & fenced writes

  @doc """
  Atomically verifies profile fences, daily LLM call budget (30/day), Dreaming
  eligibility (for `:dream`), and acquires a short lease before calling the LLM.
  Always increments `daily_calls` and `state_generation` inside the lock so
  failed/invalid responses cannot bypass the daily cap and concurrent runs
  cannot both execute.
  """
  def reserve_call(profile_id, kind, payload, %DateTime{} = now)
      when is_binary(profile_id) and kind in [:wake, :dream] and is_map(payload) do
    Repo.transaction(fn ->
      profile = lock_profile_and_check_fences!(profile_id, payload)
      state = lock_or_nil_state(profile_id)

      current_gen = if state, do: state.state_generation, else: 0
      expected_gen = Map.get(payload, :expected_state_generation)

      if is_integer(expected_gen) and current_gen != expected_gen do
        Repo.rollback(:stale_state)
      end

      # Daily budgets always use fixed UTC day so client timezone changes cannot reset them.
      b_date = budget_date(now)
      b_call_date_str = monotonic_date_str(state && state.daily_call_date, b_date)
      current_calls = daily_calls_for(state, b_date)

      if current_calls >= @daily_call_cap do
        Repo.rollback(:daily_cap)
      end

      if kind == :dream do
        if not dream_due?(state, now), do: Repo.rollback(:not_due)

        if lease_active?(state && state.dream_locked_until, now),
          do: Repo.rollback(:already_reserved)
      else
        if lease_active?(state && state.wake_locked_until, now),
          do: Repo.rollback(:already_reserved)
      end

      lease_until = DateTime.add(now, @call_lease_seconds, :second)
      lease_field = if kind == :dream, do: :dream_locked_until, else: :wake_locked_until

      fields =
        %{
          workspace_id: profile.workspace_id,
          user_id: profile.user_id,
          state_generation: current_gen + 1,
          daily_call_date: b_call_date_str,
          daily_calls: current_calls + 1
        }
        |> Map.put(lease_field, lease_until)

      saved = upsert_state!(state, profile.id, fields, now)

      %{
        state: saved,
        reset_generation: profile.proactive_reset_generation,
        revocation_generation: profile.proactive_v2_revocation_generation,
        source_revision: profile.source_revision,
        state_generation: saved.state_generation,
        lease_until: lease_until,
        daily_calls: saved.daily_calls,
        daily_decisions: daily_decisions_for(saved, b_date)
      }
    end)
  end

  @doc """
  Releases a reservation lease if it still matches `lease_until`. On a failed
  `:dream` run (`failed: true`), replaces the lease with a 1-hour backoff so a
  broken model cannot loop every 15 minutes. Never decrements `daily_calls`.
  """
  def release_reservation(
        profile_id,
        kind,
        %DateTime{} = lease_until,
        %DateTime{} = now,
        opts \\ []
      )
      when is_binary(profile_id) and kind in [:wake, :dream] and is_list(opts) do
    failed? = Keyword.get(opts, :failed, false) == true

    {col, next_val} =
      case kind do
        :dream when failed? ->
          {:dream_locked_until, DateTime.add(now, @dream_failure_cooldown_seconds, :second)}

        :dream ->
          {:dream_locked_until, nil}

        :wake ->
          {:wake_locked_until, nil}
      end

    from(s in ProactiveV2State,
      where: s.profile_id == ^profile_id and field(s, ^col) == ^lease_until
    )
    |> Repo.update_all(set: [{col, next_val}, {:updated_at, now}])

    :ok
  end

  @doc "Atomically commits a wake run under the `RecommendationProfile` `FOR UPDATE` lock."
  def commit_wake(profile_id, payload, %DateTime{} = now)
      when is_binary(profile_id) and is_map(payload) do
    commit_fenced(profile_id, payload, now, :wake)
  end

  @doc "Atomically commits a Dreaming run under the `RecommendationProfile` `FOR UPDATE` lock."
  def commit_dream(profile_id, payload, %DateTime{} = now)
      when is_binary(profile_id) and is_map(payload) do
    commit_fenced(profile_id, payload, now, :dream)
  end

  defp commit_fenced(profile_id, payload, now, kind) do
    Repo.transaction(fn ->
      profile = lock_profile_and_check_fences!(profile_id, payload)
      state = lock_or_nil_state(profile_id)

      current_gen = if state, do: state.state_generation, else: 0
      expected_gen = Map.get(payload, :expected_state_generation)

      if is_integer(expected_gen) and current_gen != expected_gen do
        Repo.rollback(:stale_state)
      end

      allowed_sources =
        MapSet.new(@builtin_sources ++ MemberSourceItems.enabled_source_ids(profile))

      allowed_toolkits = MapSet.new(@builtin_sources ++ enabled_toolkits(profile))
      today = Map.get(payload, :local_date) || DateTime.to_date(now)
      b_date = budget_date(now)

      existing_digests = if state, do: state.sent_digests || [], else: []
      existing_decisions = if state, do: state.shadow_decisions || [], else: []
      raw_decisions = payload |> Map.get(:shadow_decisions, []) |> List.wrap()

      {allowed_decisions, dropped_revoked_decisions} =
        filter_allowed_entries(raw_decisions, allowed_sources, allowed_toolkits)

      {allowed_digests, _} =
        filter_allowed_entries(
          Map.get(payload, :new_digests, []),
          allowed_sources,
          allowed_toolkits
        )

      # Enforce monotonic 15/UTC-day decision cap independently of timezone or trimmed JSONB history.
      current_daily_decisions = daily_decisions_for(state, b_date)
      next_decision_date = monotonic_date_str(state && state.daily_decision_date, b_date)
      remaining_decisions = max(@daily_decision_cap - current_daily_decisions, 0)
      accepted_decisions = Enum.take(allowed_decisions, remaining_decisions)
      dropped_cap_decisions = max(length(allowed_decisions) - length(accepted_decisions), 0)

      accepted_digest_keys = MapSet.new(accepted_decisions, & &1["digest"])

      accepted_digests =
        if raw_decisions == [] do
          allowed_digests
        else
          Enum.filter(allowed_digests, &MapSet.member?(accepted_digest_keys, &1["digest"]))
        end

      # Decide accepted decisions before mutating notes so `once` retirement runs
      # strictly on accepted target `note_ids` and blocks same-turn bypass/merge
      # or accidental `close` when all referencing notifications were rejected.
      accepted_target_ids = collect_decision_note_ids(accepted_decisions)

      proposed_target_ids =
        payload
        |> Map.get(:proposed_target_note_ids, [])
        |> List.wrap()
        |> Enum.map(&to_string_opt/1)
        |> Enum.reject(&is_nil/1)
        |> MapSet.new()
        |> MapSet.union(collect_decision_note_ids(raw_decisions))

      blocked_close_ids = MapSet.difference(proposed_target_ids, accepted_target_ids)

      note_stats =
        if Map.get(payload, :apply_notes, true) == true do
          {retired_ids, retired_count} =
            retire_accepted_once_notes(
              profile.id,
              accepted_target_ids,
              allowed_sources,
              allowed_toolkits,
              now
            )

          protected_once_ids = load_protected_once_ids(profile.id, blocked_close_ids)

          op_ctx = %{
            profile: profile,
            events_by_alias: Map.get(payload, :events_by_alias, %{}),
            allowed_sources: allowed_sources,
            allowed_toolkits: allowed_toolkits,
            now: now,
            today: today,
            from_dream?: kind == :dream,
            retired_ids: retired_ids,
            protected_once_ids: protected_once_ids,
            redact_text:
              case Map.get(payload, :redact_text) do
                fun when is_function(fun, 1) -> fun
                _ -> &Function.identity/1
              end,
            redact_url:
              case Map.get(payload, :redact_url) do
                fun when is_function(fun, 1) -> fun
                _ -> &Function.identity/1
              end
          }

          stats = apply_note_ops(Map.get(payload, :note_ops, []), op_ctx)

          %{stats | retired: retired_count}
        else
          empty_note_stats()
        end

      next_digests =
        (existing_digests ++ accepted_digests)
        |> prune_entries_by_age(now, @sent_digest_ttl_days)
        |> Enum.take(-@sent_digest_cap)
        |> clamp_json_array(@sent_digest_max_bytes)

      next_decisions =
        (existing_decisions ++ accepted_decisions)
        |> prune_entries_by_age(now, @shadow_decision_ttl_days)
        |> Enum.take(-@shadow_decision_cap)
        |> clamp_json_array(@shadow_decision_max_bytes)

      call_inc = max(Map.get(payload, :call_increment, 1), 0)

      {next_call_date, next_daily_calls} =
        if call_inc == 0 do
          {state && state.daily_call_date, (state && state.daily_calls) || 0}
        else
          {monotonic_date_str(state && state.daily_call_date, b_date),
           daily_calls_for(state, b_date) + call_inc}
        end

      dirty_delta =
        note_stats.added + note_stats.corrected + note_stats.closed + note_stats.retired +
          note_stats.invalidated + note_stats.merged + note_stats.overflowed

      next_dirty =
        case kind do
          :dream when note_stats.truncated > 0 ->
            note_stats.truncated

          :dream ->
            if Map.get(payload, :reset_dirty, true),
              do: 0,
              else: (state && state.dirty_notes_count) || 0

          :wake ->
            ((state && state.dirty_notes_count) || 0) + dirty_delta
        end

      {cursor_at, cursor_item_id} =
        case {kind, Map.get(payload, :advance_cursor)} do
          {:wake, {at, item_id}} when is_struct(at, DateTime) ->
            {at, item_id}

          _ ->
            {state && state.cursor_at, state && state.cursor_item_id}
        end

      lease_clear = if kind == :dream, do: :dream_locked_until, else: :wake_locked_until

      fields =
        %{
          workspace_id: profile.workspace_id,
          user_id: profile.user_id,
          state_generation: current_gen + 1,
          cursor_at: cursor_at,
          cursor_item_id: cursor_item_id,
          last_wake_at: if(kind == :wake, do: now, else: state && state.last_wake_at),
          last_dream_at: if(kind == :dream, do: now, else: state && state.last_dream_at),
          dirty_notes_count: next_dirty,
          daily_call_date: next_call_date,
          daily_calls: next_daily_calls,
          daily_decision_date: next_decision_date,
          daily_decisions: current_daily_decisions + length(accepted_decisions),
          sent_digests: next_digests,
          shadow_decisions: next_decisions
        }
        |> Map.put(lease_clear, nil)

      saved_state = upsert_state!(state, profile.id, fields, now)

      %{
        state: saved_state,
        notes: note_stats,
        accepted_decisions: length(accepted_decisions),
        dropped_revoked_decisions: dropped_revoked_decisions,
        dropped_cap_decisions: dropped_cap_decisions
      }
    end)
  end

  defp lock_profile_and_check_fences!(profile_id, payload) do
    profile =
      Repo.one(
        from(p in RecommendationProfile,
          where: p.id == ^profile_id,
          lock: "FOR UPDATE"
        )
      )

    if is_nil(profile), do: Repo.rollback(:profile_not_found)

    expected_reset = Map.get(payload, :expected_reset_generation)

    if is_integer(expected_reset) and profile.proactive_reset_generation != expected_reset do
      Repo.rollback(:profile_reset)
    end

    expected_rev = Map.get(payload, :expected_revocation_generation)

    if is_integer(expected_rev) and profile.proactive_v2_revocation_generation != expected_rev do
      Repo.rollback(:source_revoked)
    end

    expected_src_rev = Map.get(payload, :expected_source_revision)

    if is_integer(expected_src_rev) and profile.source_revision != expected_src_rev do
      Repo.rollback(:source_revoked)
    end

    profile
  end

  defp lock_or_nil_state(profile_id) do
    Repo.one(
      from(s in ProactiveV2State,
        where: s.profile_id == ^profile_id,
        lock: "FOR UPDATE"
      )
    )
  end

  defp upsert_state!(nil, profile_id, fields, now) do
    %ProactiveV2State{profile_id: profile_id}
    |> Ecto.Changeset.change(Map.merge(fields, %{inserted_at: now, updated_at: now}))
    |> Repo.insert!()
  end

  defp upsert_state!(state, _profile_id, fields, now) do
    state
    |> Ecto.Changeset.change(fields)
    |> Ecto.Changeset.force_change(:updated_at, now)
    |> Repo.update!()
  end

  defp lease_active?(%DateTime{} = until, %DateTime{} = now),
    do: DateTime.compare(until, now) == :gt

  defp lease_active?(_, _), do: false

  # --- Atomic revocation hooks (call under RecommendationProfile FOR UPDATE lock)

  @doc "Hard-deletes all V2 notes referencing `source_id`, strips matching shadow entries, and bumps profile revocation generation."
  def purge_source(profile_ids, source_id)
      when is_list(profile_ids) and is_binary(source_id) do
    if profile_ids == [] do
      :ok
    else
      from(n in ProactiveV2Note,
        where: n.profile_id in ^profile_ids and fragment("? = ANY(?)", ^source_id, n.source_ids)
      )
      |> Repo.delete_all()

      strip_state_entries(
        profile_ids,
        fn entry ->
          source_id in List.wrap(entry["source_ids"])
        end,
        always_bump: true
      )

      bump_revocation_generation(profile_ids)
      :ok
    end
  end

  @doc "Hard-deletes all V2 notes referencing any toolkit in `toolkits`, strips matching shadow entries, and bumps profile revocation generation."
  def purge_toolkits(profile_ids, toolkits)
      when is_list(profile_ids) and is_list(toolkits) do
    if profile_ids == [] or toolkits == [] do
      :ok
    else
      toolkit_set = MapSet.new(toolkits)

      from(n in ProactiveV2Note,
        where: n.profile_id in ^profile_ids and fragment("? && ?", n.toolkits, ^toolkits)
      )
      |> Repo.delete_all()

      strip_state_entries(
        profile_ids,
        fn entry ->
          entry
          |> Map.get("toolkits", [])
          |> List.wrap()
          |> Enum.any?(&MapSet.member?(toolkit_set, &1))
        end,
        always_bump: true
      )

      bump_revocation_generation(profile_ids)
      :ok
    end
  end

  @doc "Hard-deletes V2 notes and shadow entries referencing any source outside `keep_source_ids` (plus built-in sources)."
  def retain_sources(profile_id, keep_source_ids, opts \\ [])
      when is_binary(profile_id) and is_list(keep_source_ids) do
    keep = Enum.uniq(@builtin_sources ++ keep_source_ids)
    keep_set = MapSet.new(keep)

    {deleted_notes, _} =
      from(n in ProactiveV2Note,
        where:
          n.profile_id == ^profile_id and
            fragment(
              "EXISTS (SELECT 1 FROM unnest(?) AS s WHERE NOT (s = ANY(?)))",
              n.source_ids,
              ^keep
            )
      )
      |> Repo.delete_all()

    stripped? =
      strip_state_entries(
        [profile_id],
        fn entry ->
          entry
          |> Map.get("source_ids", [])
          |> List.wrap()
          |> Enum.any?(&(not MapSet.member?(keep_set, &1)))
        end,
        always_bump: false
      )

    withdrawn_enabled? =
      case Repo.get(RecommendationProfile, profile_id) do
        %RecommendationProfile{} = profile ->
          profile
          |> MemberSourceItems.enabled_source_ids()
          |> Enum.any?(&(not MapSet.member?(keep_set, &1)))

        _ ->
          false
      end

    if deleted_notes > 0 or stripped? or Keyword.get(opts, :deleted_pool_rows, false) or
         withdrawn_enabled? do
      bump_revocation_generation([profile_id])

      if not stripped? do
        from(s in ProactiveV2State, where: s.profile_id == ^profile_id)
        |> Repo.update_all(inc: [state_generation: 1])
      end
    end

    :ok
  end

  @doc """
  Hard-deletes every V2 note and clears all content, cursor, dirty, and lease
  fields on `comma_proactive_v2_states` for `profile_id` while retaining the
  content-free monotonic UTC daily call/decision counters (only profile deletion
  cascades the row itself). Call under the profile `FOR UPDATE` lock.
  """
  def purge_profile(profile_id) when is_binary(profile_id) do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    from(n in ProactiveV2Note, where: n.profile_id == ^profile_id) |> Repo.delete_all()

    from(s in ProactiveV2State, where: s.profile_id == ^profile_id)
    |> Repo.update_all(
      set: [
        cursor_at: nil,
        cursor_item_id: nil,
        last_wake_at: nil,
        last_dream_at: nil,
        dirty_notes_count: 0,
        wake_locked_until: nil,
        dream_locked_until: nil,
        sent_digests: [],
        shadow_decisions: [],
        updated_at: now
      ],
      inc: [state_generation: 1]
    )

    bump_revocation_generation([profile_id])
    :ok
  end

  defp bump_revocation_generation(profile_ids) when is_list(profile_ids) do
    if profile_ids != [] do
      from(p in RecommendationProfile, where: p.id in ^profile_ids)
      |> Repo.update_all(inc: [proactive_v2_revocation_generation: 1])
    end
  end

  defp strip_state_entries(profile_ids, drop_pred, opts) do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    always_bump? = Keyword.get(opts, :always_bump, false) == true

    from(s in ProactiveV2State, where: s.profile_id in ^profile_ids, lock: "FOR UPDATE")
    |> Repo.all()
    |> Enum.reduce(false, fn state, changed_acc ->
      decisions = Enum.reject(state.shadow_decisions || [], drop_pred)
      digests = Enum.reject(state.sent_digests || [], drop_pred)

      changed? =
        length(decisions) != length(state.shadow_decisions || []) or
          length(digests) != length(state.sent_digests || [])

      if changed? or always_bump? do
        state
        |> Ecto.Changeset.change(%{
          shadow_decisions: decisions,
          sent_digests: digests,
          state_generation: state.state_generation + 1
        })
        |> Ecto.Changeset.force_change(:updated_at, now)
        |> Repo.update!()
      end

      changed_acc or changed?
    end)
  end

  # --- Note operations

  defp empty_note_stats do
    %{
      added: 0,
      corrected: 0,
      closed: 0,
      retired: 0,
      invalidated: 0,
      merged: 0,
      rejected: 0,
      dropped_revoked: 0,
      truncated: 0,
      expired: 0,
      overflowed: 0
    }
  end

  defp collect_decision_note_ids(decisions) do
    decisions
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"cite_note_ids" => ids} when is_list(ids) ->
        ids |> Enum.map(&to_string_opt/1) |> Enum.reject(&is_nil/1)

      _ ->
        []
    end)
    |> MapSet.new()
  end

  defp retire_accepted_once_notes(
         profile_id,
         accepted_target_ids,
         allowed_sources,
         allowed_toolkits,
         now
       ) do
    ids = MapSet.to_list(accepted_target_ids)

    if ids == [] do
      {MapSet.new(), 0}
    else
      retired_ids =
        from(n in ProactiveV2Note,
          where:
            n.profile_id == ^profile_id and n.id in ^ids and n.lane == "hot" and
              n.status in ["open", "archived"]
        )
        |> Repo.all()
        |> Enum.filter(fn n ->
          note_occurrence(n) == "once" and n.source_ids != [] and n.toolkits != [] and
            all_allowed?(n.source_ids, allowed_sources) and
            all_allowed?(n.toolkits, allowed_toolkits)
        end)
        |> Enum.map(& &1.id)

      if retired_ids != [] do
        from(n in ProactiveV2Note, where: n.profile_id == ^profile_id and n.id in ^retired_ids)
        |> Repo.update_all(
          set: [status: "closed", invalid_at: nil, invalid_reason: nil, updated_at: now]
        )
      end

      {MapSet.new(retired_ids), length(retired_ids)}
    end
  end

  defp load_protected_once_ids(profile_id, blocked_close_ids) do
    ids = MapSet.to_list(blocked_close_ids)

    if ids == [] do
      MapSet.new()
    else
      from(n in ProactiveV2Note,
        where:
          n.profile_id == ^profile_id and n.id in ^ids and n.lane == "hot" and
            n.status in ["open", "archived"]
      )
      |> Repo.all()
      |> Enum.filter(&(note_occurrence(&1) == "once"))
      |> Enum.map(& &1.id)
      |> MapSet.new()
    end
  end

  defp apply_note_ops(ops, ctx) do
    raw_ops = List.wrap(ops)
    truncated = max(length(raw_ops) - @max_note_ops, 0)

    {stats, _seen_by_note} =
      raw_ops
      |> Enum.take(@max_note_ops)
      |> Enum.reduce({%{empty_note_stats() | truncated: truncated}, %{}}, fn op, acc ->
        apply_one_op(op, ctx, acc)
      end)

    {expired, overflowed} = enforce_ttl_and_caps(ctx.profile.id, ctx.now, ctx.today)
    %{stats | expired: expired, overflowed: overflowed}
  end

  defp apply_one_op(%{} = op, ctx, acc) do
    case to_string_opt(op["op"] || op[:op]) do
      "add" -> op_add(op, ctx, acc)
      "correct" -> op_correct(op, ctx, acc)
      "close" -> op_close(op, ctx, acc)
      "merge" -> op_merge(op, ctx, acc)
      _ -> reject_op(acc)
    end
  end

  defp apply_one_op(_op, _ctx, acc), do: reject_op(acc)

  defp reject_op({stats, seen}), do: {Map.update!(stats, :rejected, &(&1 + 1)), seen}
  defp drop_revoked_op({stats, seen}), do: {Map.update!(stats, :dropped_revoked, &(&1 + 1)), seen}

  defp op_add(op, ctx, {stats, seen} = acc) do
    %{
      profile: profile,
      events_by_alias: events_by_alias,
      allowed_sources: allowed_sources,
      allowed_toolkits: allowed_toolkits,
      now: now,
      from_dream?: from_dream?
    } = ctx

    text = sanitize_text(op["text"] || op[:text], 1_024)

    cites =
      resolve_events(
        op["cite_ids"] || op[:cite_ids] || op["cites"] || op[:cites],
        events_by_alias
      )

    sources = Enum.map(cites, & &1.source_id)
    toolkits = Enum.map(cites, & &1.toolkit)

    cond do
      is_nil(text) or cites == [] ->
        reject_op(acc)

      not all_allowed?(sources, allowed_sources) or not all_allowed?(toolkits, allowed_toolkits) ->
        drop_revoked_op(acc)

      true ->
        trust = combined_trust(Enum.map(cites, & &1.trust))
        visibility = combined_visibility(Enum.map(cites, &{&1.trust, event_visibility(&1)}))
        speaker_tag = speaker_tag_from_events(cites)
        requested_lane = to_string_opt(op["lane"] || op[:lane])

        lane_result =
          case {requested_lane, speaker_tag, trust, visibility} do
            {"pref", "BY_OWNER", "trusted", "private"} -> {:ok, "pref"}
            {"pref", _, "external_untrusted", _} -> :reject
            {"pref", _, _, _} -> {:ok, "hot"}
            _ -> {:ok, "hot"}
          end

        case lane_result do
          :reject ->
            reject_op(acc)

          {:ok, lane} ->
            occurrence = op["occurrence"] || op[:occurrence]
            anchor = build_anchor(cites, lane, occurrence, ctx.redact_text, ctx.redact_url)
            kind = normalize_kind(op["kind"] || op[:kind], lane)
            check_at = parse_date(op["check_at"] || op[:check_at])
            when_to_act = sanitize_text(op["when_to_act"] || op[:when_to_act], 256)
            valid_at = earliest_event_dt(cites, now)

            replace_id = to_string_opt(op["replace_note_id"] || op[:replace_note_id])

            invalidated_inc =
              if is_binary(replace_id) and
                   invalidate_existing(profile.id, replace_id, "replaced", now),
                 do: 1,
                 else: 0

            note_id = new_note_id()

            %ProactiveV2Note{id: note_id}
            |> Ecto.Changeset.change(%{
              profile_id: profile.id,
              workspace_id: profile.workspace_id,
              user_id: profile.user_id,
              lane: lane,
              kind: kind,
              status: "open",
              text: text,
              speaker_tag: speaker_tag,
              trust: trust,
              visibility: visibility,
              cite_ids:
                cites
                |> Enum.map(& &1.id)
                |> Enum.filter(&(is_binary(&1) and &1 != ""))
                |> Enum.uniq_by(&normalize_event_id/1)
                |> Enum.take(@max_cite_ids),
              source_ids: sources |> Enum.uniq() |> Enum.sort(),
              toolkits: toolkits |> Enum.uniq() |> Enum.sort(),
              anchor: anchor,
              check_at: check_at,
              when_to_act: when_to_act,
              valid_at: valid_at,
              invalid_at: nil,
              invalid_reason: nil,
              from_dream: from_dream?,
              inserted_at: now,
              updated_at: now
            })
            |> Repo.insert!()

            next_stats =
              stats
              |> Map.update!(:added, &(&1 + 1))
              |> Map.update!(:invalidated, &(&1 + invalidated_inc))

            {next_stats, Map.put(seen, note_id, event_id_set(cites))}
        end
    end
  end

  defp op_correct(op, ctx, {stats, seen} = acc) do
    %{
      profile: profile,
      events_by_alias: events_by_alias,
      allowed_sources: allowed_sources,
      allowed_toolkits: allowed_toolkits,
      now: now,
      from_dream?: from_dream?
    } = ctx

    id = to_string_opt(op["id"] || op[:id] || op["note_id"] || op[:note_id])
    new_text = sanitize_text(op["text"] || op[:text], 1_024)
    extra_cites = resolve_events(op["cite_ids"] || op[:cite_ids] || [], events_by_alias)

    with id when is_binary(id) <- id,
         %ProactiveV2Note{} = note <- get_profile_note(profile.id, id),
         true <- note.status in ["open", "archived"],
         text when is_binary(text) <- new_text || note.text do
      merged_sources =
        (note.source_ids ++ Enum.map(extra_cites, & &1.source_id)) |> Enum.uniq() |> Enum.sort()

      merged_toolkits =
        (note.toolkits ++ Enum.map(extra_cites, & &1.toolkit)) |> Enum.uniq() |> Enum.sort()

      if not all_allowed?(merged_sources, allowed_sources) or
           not all_allowed?(merged_toolkits, allowed_toolkits) do
        drop_revoked_op(acc)
      else
        trust = combined_trust([note.trust | Enum.map(extra_cites, & &1.trust)])

        visibility =
          combined_visibility([
            {note.trust, note.visibility}
            | Enum.map(extra_cites, &{&1.trust, event_visibility(&1)})
          ])

        speaker_tag =
          combine_speaker_tags([note.speaker_tag | Enum.map(extra_cites, &event_speaker_tag/1)])

        requested_lane = to_string_opt(op["lane"] || op[:lane]) || note.lane
        known = known_evidence_ids([note], seen)

        has_new_pref_ev? = has_new_evidence?(known, extra_cites, &pref_eligible_event?/1)
        has_new_rec_ev? = has_new_evidence?(known, extra_cites, &(&1.trust == "trusted"))

        lane =
          if requested_lane == "pref" and speaker_tag == "BY_OWNER" and trust == "trusted" and
               visibility == "private" and (note.lane == "pref" or has_new_pref_ev?),
             do: "pref",
             else: "hot"

        check_at =
          if Map.has_key?(op, "check_at") or Map.has_key?(op, :check_at),
            do: parse_date(op["check_at"] || op[:check_at]),
            else: note.check_at

        when_to_act =
          if Map.has_key?(op, "when_to_act") or Map.has_key?(op, :when_to_act),
            do: sanitize_text(op["when_to_act"] || op[:when_to_act], 256),
            else: note.when_to_act

        next_occurrence =
          if lane == "hot" do
            current_occ = note_occurrence(note)

            if Map.has_key?(op, "occurrence") or Map.has_key?(op, :occurrence) do
              requested_occ = normalize_occurrence(op["occurrence"] || op[:occurrence])

              if requested_occ == "recurring" and current_occ != "recurring" and
                   not has_new_rec_ev?,
                 do: current_occ || "once",
                 else: requested_occ
            else
              current_occ
            end
          else
            nil
          end

        anchor =
          note.anchor
          |> Kernel.||(%{})
          |> put_anchor_occurrence(lane, next_occurrence)
          |> merge_anchor_updates(
            Enum.map(extra_cites, &event_to_anchor_update(&1, ctx.redact_text)),
            ctx.redact_text
          )

        cite_ids =
          prioritize_cite_ids(anchor, note.cite_ids ++ Enum.map(extra_cites, & &1.id))

        note
        |> Ecto.Changeset.change(%{
          text: text,
          lane: lane,
          status: "open",
          speaker_tag: speaker_tag,
          trust: trust,
          visibility: visibility,
          cite_ids: cite_ids,
          source_ids: merged_sources,
          toolkits: merged_toolkits,
          anchor: anchor,
          check_at: check_at,
          when_to_act: when_to_act,
          from_dream: from_dream? or note.from_dream
        })
        |> Ecto.Changeset.force_change(:updated_at, now)
        |> Repo.update!()

        next_seen = Map.put(seen, note.id, MapSet.union(known, event_id_set(extra_cites)))
        {Map.update!(stats, :corrected, &(&1 + 1)), next_seen}
      end
    else
      _ -> reject_op(acc)
    end
  end

  defp op_close(op, ctx, {stats, seen} = acc) do
    %{
      profile: profile,
      now: now,
      retired_ids: retired_ids,
      protected_once_ids: protected_once_ids
    } = ctx

    id = to_string_opt(op["id"] || op[:id] || op["note_id"] || op[:note_id])
    invalidate? = (op["invalidate"] || op[:invalidate]) == true

    reason =
      sanitize_text(
        op["reason"] || op[:reason] || op["invalid_reason"] || op[:invalid_reason],
        256
      )

    if is_binary(id) and not invalidate? and MapSet.member?(retired_ids, id) do
      acc
    else
      with id when is_binary(id) <- id,
           %ProactiveV2Note{} = note <- get_profile_note(profile.id, id),
           true <- note.status in ["open", "archived"],
           false <- not invalidate? and MapSet.member?(protected_once_ids, id) do
        if invalidate? do
          note
          |> Ecto.Changeset.change(%{
            status: "invalidated",
            invalid_at: now,
            invalid_reason: reason || "invalidated"
          })
          |> Ecto.Changeset.force_change(:updated_at, now)
          |> Repo.update!()

          {Map.update!(stats, :invalidated, &(&1 + 1)), seen}
        else
          note
          |> Ecto.Changeset.change(%{
            status: "closed",
            invalid_at: nil,
            invalid_reason: nil
          })
          |> Ecto.Changeset.force_change(:updated_at, now)
          |> Repo.update!()

          {Map.update!(stats, :closed, &(&1 + 1)), seen}
        end
      else
        _ -> reject_op(acc)
      end
    end
  end

  defp op_merge(op, ctx, {stats, seen} = acc) do
    %{
      profile: profile,
      events_by_alias: events_by_alias,
      allowed_sources: allowed_sources,
      allowed_toolkits: allowed_toolkits,
      now: now,
      from_dream?: from_dream?,
      protected_once_ids: protected_once_ids
    } = ctx

    target_id = to_string_opt(op["target_id"] || op[:target_id] || op["id"] || op[:id])

    absorb_ids =
      (op["merge_ids"] || op[:merge_ids] || op["absorb_ids"] || op[:absorb_ids] || [])
      |> List.wrap()
      |> Enum.map(&to_string_opt/1)
      |> Enum.filter(&(is_binary(&1) and &1 != target_id))
      |> Enum.uniq()

    extra_cites = resolve_events(op["cite_ids"] || op[:cite_ids] || [], events_by_alias)

    with id when is_binary(id) <- target_id,
         true <- absorb_ids != [],
         false <- Enum.any?(absorb_ids, &MapSet.member?(protected_once_ids, &1)),
         %ProactiveV2Note{} = target <- get_profile_note(profile.id, id),
         true <- target.status in ["open", "archived"] do
      absorbed =
        from(n in ProactiveV2Note,
          where:
            n.profile_id == ^profile.id and n.id in ^absorb_ids and
              n.status in ["open", "archived"],
          order_by: [asc: n.id]
        )
        |> Repo.all()

      if length(absorbed) != length(absorb_ids) do
        reject_op(acc)
      else
        all_notes = [target | absorbed]

        merged_sources =
          (Enum.flat_map(all_notes, & &1.source_ids) ++ Enum.map(extra_cites, & &1.source_id))
          |> Enum.uniq()
          |> Enum.sort()

        merged_toolkits =
          (Enum.flat_map(all_notes, & &1.toolkits) ++ Enum.map(extra_cites, & &1.toolkit))
          |> Enum.uniq()
          |> Enum.sort()

        if not all_allowed?(merged_sources, allowed_sources) or
             not all_allowed?(merged_toolkits, allowed_toolkits) do
          drop_revoked_op(acc)
        else
          trust =
            combined_trust(Enum.map(all_notes, & &1.trust) ++ Enum.map(extra_cites, & &1.trust))

          visibility =
            combined_visibility(
              Enum.map(all_notes, &{&1.trust, &1.visibility}) ++
                Enum.map(extra_cites, &{&1.trust, event_visibility(&1)})
            )

          speaker_tag =
            combine_speaker_tags(
              Enum.map(all_notes, & &1.speaker_tag) ++ Enum.map(extra_cites, &event_speaker_tag/1)
            )

          requested_lane = to_string_opt(op["lane"] || op[:lane]) || target.lane
          known = known_evidence_ids(all_notes, seen)
          has_new_pref_ev? = has_new_evidence?(known, extra_cites, &pref_eligible_event?/1)
          has_new_rec_ev? = has_new_evidence?(known, extra_cites, &(&1.trust == "trusted"))

          lane =
            if requested_lane == "pref" and speaker_tag == "BY_OWNER" and trust == "trusted" and
                 visibility == "private" and (target.lane == "pref" or has_new_pref_ev?),
               do: "pref",
               else: "hot"

          next_occurrence =
            if lane == "hot" do
              explicit = to_string_opt(op["occurrence"] || op[:occurrence])

              if Enum.any?(all_notes, &(note_occurrence(&1) == "recurring")) or
                   (explicit == "recurring" and has_new_rec_ev?),
                 do: "recurring",
                 else: "once"
            else
              nil
            end

          incoming_updates =
            Enum.flat_map(absorbed, fn n ->
              a = n.anchor || %{}
              [a | List.wrap(a["updates"])]
            end) ++ Enum.map(extra_cites, &event_to_anchor_update(&1, ctx.redact_text))

          anchor =
            target.anchor
            |> Kernel.||(%{})
            |> put_anchor_occurrence(lane, next_occurrence)
            |> merge_anchor_updates(incoming_updates, ctx.redact_text)

          merged_cites =
            prioritize_cite_ids(
              anchor,
              Enum.flat_map(all_notes, & &1.cite_ids) ++ Enum.map(extra_cites, & &1.id)
            )

          text = sanitize_text(op["text"] || op[:text], 1_024) || target.text
          earliest_valid = all_notes |> Enum.map(& &1.valid_at) |> Enum.min(DateTime)

          target
          |> Ecto.Changeset.change(%{
            text: text,
            lane: lane,
            status: "open",
            speaker_tag: speaker_tag,
            trust: trust,
            visibility: visibility,
            cite_ids: merged_cites,
            source_ids: merged_sources,
            toolkits: merged_toolkits,
            anchor: anchor,
            valid_at: earliest_valid,
            from_dream: from_dream? or target.from_dream
          })
          |> Ecto.Changeset.force_change(:updated_at, now)
          |> Repo.update!()

          from(n in ProactiveV2Note, where: n.profile_id == ^profile.id and n.id in ^absorb_ids)
          |> Repo.update_all(set: [status: "merged", updated_at: now])

          next_seen = Map.put(seen, target.id, MapSet.union(known, event_id_set(extra_cites)))
          {Map.update!(stats, :merged, &(&1 + length(absorbed))), next_seen}
        end
      end
    else
      _ -> reject_op(acc)
    end
  end

  defp invalidate_existing(profile_id, id, reason, now) do
    case get_profile_note(profile_id, id) do
      %ProactiveV2Note{status: status} = note when status in ["open", "archived"] ->
        note
        |> Ecto.Changeset.change(%{
          status: "invalidated",
          invalid_at: now,
          invalid_reason: reason
        })
        |> Ecto.Changeset.force_change(:updated_at, now)
        |> Repo.update!()

        true

      _ ->
        false
    end
  end

  defp get_profile_note(profile_id, id) do
    Repo.one(from(n in ProactiveV2Note, where: n.profile_id == ^profile_id and n.id == ^id))
  end

  defp enforce_ttl_and_caps(profile_id, now, today) do
    pref_cutoff = DateTime.add(now, -@pref_ttl_days * 86_400, :second)
    hot_cutoff = DateTime.add(now, -@hot_ttl_days * 86_400, :second)
    hot_max_cutoff = DateTime.add(now, -@hot_check_at_max_days * 86_400, :second)

    open_notes =
      from(n in ProactiveV2Note,
        where: n.profile_id == ^profile_id and n.status == "open",
        order_by: [asc: n.updated_at, asc: n.id]
      )
      |> Repo.all()

    {expired_notes, live_notes} =
      Enum.split_with(open_notes, fn note ->
        note_expired?(note, pref_cutoff, hot_cutoff, hot_max_cutoff, today)
      end)

    Enum.each(expired_notes, &demote_note(&1, now))

    {prefs, hots} = Enum.split_with(live_notes, &(&1.lane == "pref"))
    pref_overflow = Enum.take(prefs, max(length(prefs) - @pref_cap, 0))
    hot_overflow = Enum.take(hots, max(length(hots) - @hot_cap, 0))

    Enum.each(pref_overflow ++ hot_overflow, &demote_note(&1, now))
    prune_history(profile_id, now)
    {length(expired_notes), length(pref_overflow) + length(hot_overflow)}
  end

  defp prune_history(profile_id, now) do
    closed_cutoff = DateTime.add(now, -@closed_retention_days * 86_400, :second)
    invalid_cutoff = DateTime.add(now, -@invalidated_retention_days * 86_400, :second)

    for status <- ~w(closed merged) do
      from(n in ProactiveV2Note,
        where:
          n.profile_id == ^profile_id and n.status == ^status and n.updated_at < ^closed_cutoff
      )
      |> Repo.delete_all()
    end

    from(n in ProactiveV2Note,
      where:
        n.profile_id == ^profile_id and n.status == "invalidated" and
          n.updated_at < ^invalid_cutoff
    )
    |> Repo.delete_all()

    excess_archived_ids =
      from(n in ProactiveV2Note,
        where: n.profile_id == ^profile_id and n.status == "archived",
        order_by: [desc: n.updated_at, desc: n.id],
        offset: ^@archived_cap,
        select: n.id
      )

    from(n in ProactiveV2Note,
      where: n.profile_id == ^profile_id and n.id in subquery(excess_archived_ids)
    )
    |> Repo.delete_all()

    :ok
  end

  defp filter_unexpired_notes(notes, %DateTime{} = now, %Date{} = today) do
    pref_cutoff = DateTime.add(now, -@pref_ttl_days * 86_400, :second)
    hot_cutoff = DateTime.add(now, -@hot_ttl_days * 86_400, :second)
    hot_max_cutoff = DateTime.add(now, -@hot_check_at_max_days * 86_400, :second)

    Enum.reject(notes, &note_expired?(&1, pref_cutoff, hot_cutoff, hot_max_cutoff, today))
  end

  defp filter_unexpired_notes(notes, _, _), do: notes

  defp note_expired?(%ProactiveV2Note{lane: "pref", updated_at: updated_at}, pref_cutoff, _, _, _) do
    DateTime.compare(updated_at, pref_cutoff) == :lt
  end

  defp note_expired?(
         %ProactiveV2Note{lane: "hot", updated_at: updated_at, check_at: %Date{} = check_at},
         _pref_cutoff,
         hot_cutoff,
         hot_max_cutoff,
         today
       ) do
    if Date.compare(check_at, today) != :lt do
      DateTime.compare(updated_at, hot_max_cutoff) == :lt
    else
      DateTime.compare(updated_at, hot_cutoff) == :lt
    end
  end

  defp note_expired?(%ProactiveV2Note{lane: "hot", updated_at: updated_at}, _, hot_cutoff, _, _) do
    DateTime.compare(updated_at, hot_cutoff) == :lt
  end

  defp demote_note(note, now) do
    next_status = if note.trust == "trusted", do: "archived", else: "closed"

    note
    |> Ecto.Changeset.change(status: next_status, invalid_at: nil, invalid_reason: nil)
    |> Ecto.Changeset.force_change(:updated_at, now)
    |> Repo.update!()
  end

  # --- Lexical + CJK 2/3-gram per-event recall

  @doc false
  def tokenize(text) when is_binary(text) do
    down = String.downcase(text)

    ascii =
      Regex.scan(~r/[a-z0-9][a-z0-9_-]{1,31}/u, down)
      |> List.flatten()
      |> Enum.reject(fn tok ->
        (byte_size(tok) < 3 and not Regex.match?(~r/\d/, tok)) or
          MapSet.member?(@en_stopwords, tok)
      end)

    cjk =
      Regex.scan(~r/[\x{4E00}-\x{9FFF}]{2,}/u, text)
      |> List.flatten()
      |> Enum.flat_map(fn run ->
        chars = String.graphemes(run)
        len = length(chars)

        bigrams =
          0..(len - 2)
          |> Enum.map(fn i -> Enum.slice(chars, i, 2) |> Enum.join() end)
          |> Enum.reject(&MapSet.member?(@cjk_stopwords, &1))

        trigrams =
          if len >= 3 do
            0..(len - 3)
            |> Enum.map(fn i -> Enum.slice(chars, i, 3) |> Enum.join() end)
          else
            []
          end

        bigrams ++ trigrams
      end)

    MapSet.new(ascii ++ cjk)
  end

  def tokenize(_), do: MapSet.new()

  defp match_per_query([], _candidates, _per_query, _total_cap), do: []
  defp match_per_query(_queries, [], _per_query, _total_cap), do: []

  defp match_per_query(queries, candidates, per_query, total_cap) do
    n_queries = length(queries)

    df =
      Enum.reduce(queries, %{}, fn set, acc ->
        Enum.reduce(set, acc, fn tok, m -> Map.update(m, tok, 1, &(&1 + 1)) end)
      end)

    max_df = max(3, div(n_queries, 10))
    threshold = min(3.2, :math.log(n_queries + 1.0))

    best_by_id =
      Enum.reduce(queries, %{}, fn q_set, acc ->
        hits =
          candidates
          |> Enum.reduce([], fn {note, c_set}, list ->
            score = score_pair(q_set, c_set, df, n_queries, max_df, threshold)
            if score > 0.0, do: [{note, score} | list], else: list
          end)
          |> Enum.sort_by(fn {note, score} ->
            {-score, -DateTime.to_unix(note.updated_at, :microsecond), note.id}
          end)
          |> Enum.take(per_query)

        Enum.reduce(hits, acc, fn {note, score}, map ->
          Map.update(map, note.id, {note, score}, fn {prev_note, prev_score} ->
            if score > prev_score, do: {note, score}, else: {prev_note, prev_score}
          end)
        end)
      end)

    best_by_id
    |> Map.values()
    |> Enum.sort_by(fn {note, score} ->
      {-score, -DateTime.to_unix(note.updated_at, :microsecond), note.id}
    end)
    |> Enum.take(total_cap)
    |> Enum.map(&elem(&1, 0))
  end

  defp score_pair(q_set, c_set, df, n_docs, max_df, threshold) do
    {smaller, larger} =
      if MapSet.size(q_set) <= MapSet.size(c_set), do: {q_set, c_set}, else: {c_set, q_set}

    overlap = Enum.filter(smaller, &MapSet.member?(larger, &1))

    cond do
      overlap == [] ->
        0.0

      n_docs < 10 ->
        score =
          Enum.reduce(overlap, 0.0, fn tok, acc ->
            acc + if(distinctive_token?(tok), do: 2.0, else: 1.0)
          end)

        if score >= 2.0, do: score, else: 0.0

      true ->
        {score, rare_count} =
          Enum.reduce(overlap, {0.0, 0}, fn tok, {s, r} ->
            doc_freq = Map.get(df, tok, 1)

            if doc_freq <= max_df and distinctive_token?(tok) do
              idf = :math.log((n_docs + 1.0) / (doc_freq + 1.0)) + 1.0
              {s + idf, r + 1}
            else
              {s, r}
            end
          end)

        if rare_count >= 1 and score >= threshold, do: score, else: 0.0
    end
  end

  defp distinctive_token?(tok) do
    if String.match?(tok, ~r/[\x{4E00}-\x{9FFF}]/u) do
      String.length(tok) >= 2
    else
      byte_size(tok) >= 4 or Regex.match?(~r/[a-z].*\d|\d.*[a-z]/, tok)
    end
  end

  defp event_search_text(%{text: text} = ev) do
    [Map.get(ev, :channel), Map.get(ev, :speaker), text]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" ")
  end

  defp event_search_text(%{"text" => text} = ev) do
    [ev["channel"], ev["speaker"], text] |> Enum.filter(&is_binary/1) |> Enum.join(" ")
  end

  defp event_search_text(_), do: ""

  defp note_search_text(%ProactiveV2Note{} = note) do
    quote_text = get_in(note.anchor || %{}, ["quote"])
    [note.text, note.when_to_act, quote_text] |> Enum.filter(&is_binary/1) |> Enum.join(" ")
  end

  # --- Helpers

  defp filter_allowed_notes(notes, allowed_sources, allowed_toolkits) do
    src_set = to_mapset(allowed_sources)
    tk_set = to_mapset(allowed_toolkits)

    Enum.filter(notes, fn note ->
      (is_nil(src_set) or all_allowed?(note.source_ids, src_set)) and
        (is_nil(tk_set) or all_allowed?(note.toolkits, tk_set))
    end)
  end

  defp filter_allowed_entries(entries, allowed_sources, allowed_toolkits) do
    entries
    |> List.wrap()
    |> Enum.reduce({[], 0}, fn
      %{} = entry, {kept, dropped} ->
        sources = entry |> Map.get("source_ids", []) |> List.wrap()
        toolkits = entry |> Map.get("toolkits", []) |> List.wrap()

        if sources != [] and toolkits != [] and all_allowed?(sources, allowed_sources) and
             all_allowed?(toolkits, allowed_toolkits) do
          {[entry | kept], dropped}
        else
          {kept, dropped + 1}
        end

      _other, {kept, dropped} ->
        {kept, dropped + 1}
    end)
    |> then(fn {kept, dropped} -> {Enum.reverse(kept), dropped} end)
  end

  defp to_mapset(nil), do: nil
  defp to_mapset(%MapSet{} = set), do: set
  defp to_mapset(list) when is_list(list), do: MapSet.new(list)

  defp all_allowed?(values, %MapSet{} = allowed) do
    Enum.all?(List.wrap(values), &(is_binary(&1) and MapSet.member?(allowed, &1)))
  end

  defp resolve_events(ids, events_by_alias) when is_map(events_by_alias) do
    ids
    |> List.wrap()
    |> Enum.map(&to_string_opt/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.map(&Map.get(events_by_alias, &1))
    |> Enum.reject(&is_nil/1)
  end

  defp resolve_events(_, _), do: []

  defp combined_trust(trusts) do
    if Enum.any?(trusts, &(&1 == "external_untrusted")),
      do: "external_untrusted",
      else: "trusted"
  end

  defp event_visibility(%{public: true}), do: "public"
  defp event_visibility(_), do: "private"

  defp combined_visibility(pairs) do
    if Enum.any?(pairs, &(&1 == {"trusted", "private"})), do: "private", else: "public"
  end

  defp event_speaker_tag(%{owner: true}), do: "BY_OWNER"
  defp event_speaker_tag(_), do: "BY_OTHER"

  defp speaker_tag_from_events(events) do
    events |> Enum.map(&event_speaker_tag/1) |> combine_speaker_tags()
  end

  defp combine_speaker_tags(tags) do
    uniq = Enum.uniq(tags)

    cond do
      uniq == ["BY_OWNER"] -> "BY_OWNER"
      uniq == ["BY_OTHER"] -> "BY_OTHER"
      true -> "MIXED"
    end
  end

  defp build_anchor(cites, lane, occurrence, redact_text, redact_url) do
    primary =
      case lane do
        "pref" ->
          Enum.find(
            cites,
            &(&1.owner and &1.trust == "trusted" and event_visibility(&1) == "private")
          ) ||
            hd(cites)

        _ ->
          Enum.find(cites, &(&1.trust == "trusted")) || hd(cites)
      end

    safe_url =
      if primary.trust == "trusted" and is_binary(primary.url) do
        case redact_url.(primary.url) do
          url when is_binary(url) -> ProactiveText.slice_utf8(url, 512)
          _ -> nil
        end
      else
        nil
      end

    %{
      "event_id" => normalize_event_id(primary.id),
      "source_id" => ProactiveText.slice_utf8(primary.source_id, 128),
      "toolkit" => ProactiveText.slice_utf8(primary.toolkit, 64),
      "ts_ms" => primary.ts_ms,
      "speaker" =>
        primary.speaker |> Kernel.||("") |> redact_text.() |> ProactiveText.slice_utf8(80),
      "owner" => primary.owner == true,
      "trust" => primary.trust,
      "visibility" => event_visibility(primary),
      "url" => safe_url,
      "quote" => primary.text |> Kernel.||("") |> redact_text.() |> ProactiveText.slice_utf8(240)
    }
    |> put_anchor_occurrence(lane, occurrence)
  end

  defp put_anchor_occurrence(anchor, "hot", occurrence),
    do: Map.put(anchor, "occurrence", normalize_occurrence(occurrence))

  defp put_anchor_occurrence(anchor, _lane, _occurrence),
    do: Map.delete(anchor, "occurrence")

  defp pref_eligible_event?(ev),
    do: ev.owner == true and ev.trust == "trusted" and event_visibility(ev) == "private"

  defp known_evidence_ids(notes, seen_by_note) do
    Enum.reduce(notes, MapSet.new(), fn n, acc ->
      a = n.anchor || %{}
      raw = n.cite_ids ++ [a["event_id"] | Enum.map(List.wrap(a["updates"]), & &1["event_id"])]

      normalized =
        raw
        |> Enum.filter(&(is_binary(&1) and &1 != ""))
        |> Enum.map(&normalize_event_id/1)
        |> MapSet.new()

      acc
      |> MapSet.union(normalized)
      |> MapSet.union(Map.get(seen_by_note, n.id, MapSet.new()))
    end)
  end

  defp event_id_set(events) do
    events
    |> Enum.map(& &1.id)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.map(&normalize_event_id/1)
    |> MapSet.new()
  end

  defp has_new_evidence?(known, extra_cites, pred) do
    Enum.any?(extra_cites, fn ev ->
      pred.(ev) and is_binary(ev.id) and ev.id != "" and
        not MapSet.member?(known, normalize_event_id(ev.id))
    end)
  end

  defp normalize_occurrence(value) do
    case to_string_opt(value) do
      occ when occ in @allowed_occurrences -> occ
      _ -> "once"
    end
  end

  defp event_to_anchor_update(ev, redact_text) do
    %{
      "event_id" => normalize_event_id(ev.id),
      "ts_ms" => ev.ts_ms,
      "speaker" => ev.speaker |> Kernel.||("") |> redact_text.() |> ProactiveText.slice_utf8(80),
      "owner" => ev.owner == true,
      "trust" => ev.trust,
      "visibility" => event_visibility(ev),
      "quote" =>
        ev.text
        |> Kernel.||("")
        |> redact_text.()
        |> ProactiveText.slice_utf8(@max_anchor_update_bytes)
    }
  end

  defp normalize_anchor_update(%{"event_id" => event_id} = entry, redact_text)
       when is_binary(event_id) and event_id != "" do
    %{
      "event_id" => normalize_event_id(event_id),
      "ts_ms" => if(is_integer(entry["ts_ms"]), do: entry["ts_ms"], else: nil),
      "speaker" =>
        entry["speaker"] |> Kernel.||("") |> redact_text.() |> ProactiveText.slice_utf8(80),
      "owner" => entry["owner"] == true,
      "trust" => entry["trust"] || "external_untrusted",
      "visibility" => entry["visibility"] || "public",
      "quote" =>
        entry["quote"]
        |> Kernel.||("")
        |> redact_text.()
        |> ProactiveText.slice_utf8(@max_anchor_update_bytes)
    }
  end

  defp normalize_anchor_update(_, _), do: nil

  defp merge_anchor_updates(base_anchor, incoming, redact_text) do
    primary_id =
      case base_anchor["event_id"] do
        id when is_binary(id) and id != "" -> normalize_event_id(id)
        _ -> nil
      end

    primary_ts = base_anchor["ts_ms"]

    updates =
      (List.wrap(base_anchor["updates"]) ++ List.wrap(incoming))
      |> Enum.map(&normalize_anchor_update(&1, redact_text))
      |> Enum.reject(&is_nil/1)
      |> Enum.reject(fn u ->
        is_binary(primary_id) and u["event_id"] == primary_id and u["ts_ms"] == primary_ts
      end)
      |> Enum.reduce(%{}, fn u, acc ->
        Map.update(acc, u["event_id"], u, fn prev ->
          prev_ts = prev["ts_ms"] || -1
          next_ts = u["ts_ms"] || -1

          if next_ts > prev_ts or (next_ts == prev_ts and u["quote"] != prev["quote"]),
            do: u,
            else: prev
        end)
      end)
      |> Map.values()
      |> Enum.sort_by(&{&1["ts_ms"] || 0, &1["event_id"]})
      |> Enum.take(-@max_anchor_updates)

    clamp_anchor_updates(base_anchor, updates)
  end

  defp clamp_anchor_updates(anchor, []), do: Map.delete(anchor, "updates")

  defp clamp_anchor_updates(anchor, updates) do
    candidate = Map.put(anchor, "updates", updates)

    if pg_jsonb_bound(candidate) <= @anchor_max_pg_bytes,
      do: candidate,
      else: clamp_anchor_updates(anchor, tl(updates))
  end

  # Postgres `jsonb::text` inserts `": "` and `", "` separators that compact
  # `Jason.encode!` omits, so bound against the expanded byte length.
  defp pg_jsonb_bound(map) when is_map(map) do
    case Map.to_list(map) do
      [] ->
        2

      pairs ->
        inner =
          Enum.reduce(pairs, 0, fn {k, v}, acc ->
            acc + byte_size(Jason.encode!(to_string(k))) + 2 + pg_jsonb_bound(v)
          end)

        2 + inner + 2 * (length(pairs) - 1)
    end
  end

  defp pg_jsonb_bound(list) when is_list(list) do
    case list do
      [] -> 2
      items -> 2 + Enum.reduce(items, 0, &(&2 + pg_jsonb_bound(&1))) + 2 * (length(items) - 1)
    end
  end

  defp pg_jsonb_bound(val), do: byte_size(Jason.encode!(val))

  defp prioritize_cite_ids(anchor, all_cite_ids) do
    pinned =
      ([anchor["event_id"]] ++ Enum.map(List.wrap(anchor["updates"]), & &1["event_id"]))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    (pinned ++ Enum.filter(all_cite_ids, &(is_binary(&1) and &1 != "")))
    |> Enum.uniq_by(&normalize_event_id/1)
    |> Enum.take(@max_cite_ids)
  end

  defp earliest_event_dt(cites, fallback) do
    case cites |> Enum.map(& &1.ts_ms) |> Enum.filter(&is_integer/1) do
      [] ->
        fallback

      ms_list ->
        ms = Enum.min(ms_list)

        case DateTime.from_unix(ms * 1_000, :microsecond) do
          {:ok, dt} -> if DateTime.compare(dt, fallback) == :gt, do: fallback, else: dt
          _ -> fallback
        end
    end
  end

  defp normalize_kind(kind, "pref") when kind in [nil, ""], do: "preference"

  defp normalize_kind(kind, _lane) do
    str = to_string_opt(kind)
    if str in @allowed_kinds, do: str, else: "observation"
  end

  defp parse_date(value) when is_binary(value) do
    case Date.from_iso8601(String.trim(value)) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp parse_date(%Date{} = date), do: date
  defp parse_date(_), do: nil

  defp sanitize_text(value, max_bytes) do
    case ProactiveText.blank_to_nil(value) do
      nil ->
        nil

      trimmed ->
        trimmed
        |> String.replace(~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/, " ")
        |> ProactiveText.slice_utf8(max_bytes)
        |> ProactiveText.blank_to_nil()
    end
  end

  defp to_string_opt(value) when is_binary(value), do: ProactiveText.blank_to_nil(value)
  defp to_string_opt(value) when is_atom(value) and not is_nil(value), do: Atom.to_string(value)
  defp to_string_opt(_), do: nil

  defp prune_entries_by_age(entries, now, ttl_days) do
    cutoff_ms = DateTime.to_unix(now, :millisecond) - ttl_days * 86_400 * 1_000

    Enum.filter(entries, fn entry ->
      case entry["at_ms"] do
        ms when is_integer(ms) -> ms >= cutoff_ms
        _ -> true
      end
    end)
  end

  defp clamp_json_array([], _max_bytes), do: []

  defp clamp_json_array(list, max_bytes) do
    if byte_size(Jason.encode!(list)) <= max_bytes do
      list
    else
      clamp_json_array(tl(list), max_bytes)
    end
  end

  defp new_note_id do
    "pv2n_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)
  end
end
