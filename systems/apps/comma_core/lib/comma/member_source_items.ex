defmodule Comma.MemberSourceItems do
  @moduledoc """
  The member's pool of normalized source items: mail, messages, pull requests,
  issues, documents and events that reach the member through their connected
  sources.

  Source collection is the only writer of item content. Consumers read the
  items that arrived or changed, and each consumer records its own outcome.
  The pool keeps bounded excerpts, never raw provider payloads. An item expires
  5 days after collection last saw it (longer: `expire/2`). Revoking, removing or turning off a
  source, or leaving member mode, deletes its items and open threads at once.
  """

  import Ecto.Query
  alias Comma.Repo

  alias Comma.Data.{
    MemberSourceItem,
    MemberSourceState,
    OpenThread,
    OpenThreadCursor,
    RecommendationProfile,
    Workspace
  }

  @retention_days 5
  @discovery_source_id "internal:open_web"
  @discovery_max_current_keys 20
  # An unusable judgment keeps an item waiting for at most this many attempts.
  @judge_attempts 3
  # A retryable item from a rolling-window or truncated source keeps a bounded
  # recovery window even when a later collection's top-N page or 24-hour slice
  # no longer includes its key. Non-truncated mailbox reads reflect the live
  # inbox, so mail the member archived or answered still withdraws at once.
  @off_window_retry_failures 3
  @off_window_retry_s 48 * 60 * 60
  # A budget-deferred item from a rolling-window or truncated source keeps a
  # bounded recovery horizon after leaving the latest page, while non-truncated
  # mailbox reads still withdraw archived or replied mail immediately.
  @off_window_deferred_s 24 * 60 * 60
  # A quiet window outlasts both horizons, so an item it holds carries a fixed end
  # of protection, `quiet_hold_until`: that horizon after the window ends, at most
  # 15 days after the item changed (two longest windows and a day). A later meeting
  # deferral or retry keeps it. Rows stored before the key count from `next_at`.
  @quiet_hold_max_ms 15 * 24 * 60 * 60 * 1_000

  @doc "SQL: the integer in a JSONB field, or NULL when it is absent or no bigint."
  defmacro json_int(json, key) do
    sql = "CASE WHEN pg_input_is_valid(?->>'#{key}', 'bigint') THEN (?->>'#{key}')::bigint END"
    quote(do: fragment(unquote(sql), unquote(json), unquote(json)))
  end

  # Numeric, so a stored extreme value cannot overflow.
  defmacrop quiet_hold(att) do
    sql =
      "CASE WHEN ?->>'outcome' IN ('deferred', 'retry') THEN coalesce(?::numeric, CASE WHEN ?->>'outcome' = 'deferred' AND ?->>'reason' = 'quiet_hours' THEN ?::numeric + #{@off_window_deferred_s * 1_000} END) END"

    until = quote(do: json_int(unquote(att), "quiet_hold_until"))
    next_at = quote(do: json_int(unquote(att), "next_at"))
    quote(do: fragment(unquote(sql), unquote_splicing([att, until, att, att, next_at])))
  end

  defmacrop quiet_held?(att, at) do
    hold = quote(do: quiet_hold(unquote(att)))
    quote(do: fragment("coalesce(? >= ?::bigint, false)", unquote(hold), unquote(at)))
  end

  # A hold of 0 marks mail that a complete mailbox read no longer returned.
  defmacrop quiet_withdrawn?(att),
    do: quote(do: coalesce(json_int(unquote(att), "quiet_hold_until"), -1) == 0)

  # An off-page item that was held has one absolute end. Others count from the last collection.
  defmacrop off_window_waits?(item, state, window_s, now_ms) do
    sql =
      "CASE WHEN ?::numeric IS NULL THEN ? >= ? - make_interval(secs => ?) ELSE GREATEST(floor(extract(epoch from ?) * 1000) + ?::bigint, ?) >= ?::bigint END"

    quote do
      not quiet_withdrawn?(unquote(item).attention) and
        fragment(
          unquote(sql),
          quiet_hold(unquote(item).attention),
          unquote(item).changed_at,
          unquote(state).collected_at,
          ^unquote(window_s),
          unquote(item).changed_at,
          ^(unquote(window_s) * 1_000),
          quiet_hold(unquote(item).attention),
          ^unquote(now_ms)
        )
    end
  end

  defmacrop capped_hold(hold, changed_at) do
    sql =
      "CASE WHEN ? IS NOT NULL THEN LEAST(?, floor(extract(epoch from ?) * 1000) + #{@quiet_hold_max_ms}) END"

    quote(do: fragment(unquote(sql), unquote_splicing([hold, hold, changed_at])))
  end

  # Pre-#7733 deferred rows stamped with retired pool/budget reasons stay
  # eligible only within 24 hours of their last content change (including while
  # still inside `current_keys`), so rollout cannot resurrect days-old backlog.
  @legacy_budget_deferred_max_age_s 24 * 60 * 60
  @legacy_budget_defer_reasons ~w(
    notification_budget
    handoff_budget
    budgets
    prep_budget
    screen_cap
    daily_cap
    spacing
  )
  @off_window_due_overdue_ms 24 * 60 * 60 * 1_000
  @wakeup_horizon_ms 24 * 60 * 60 * 1_000
  @prep_min_lead_ms 5 * 60 * 1_000
  @due_wakeup_reserve 4
  @per_source_limit 400
  @max_answered_threads 200
  @max_prior_urls 8
  @max_prior_fps 4
  @terminal_outcomes ~w(routed routed_earlier resolved dismissed duplicate off)
  # A still-present item refreshes its last-seen time a few times a day, not on
  # every collection, so retention does not rewrite every row on every check.
  @touch_after_s 6 * 60 * 60
  # A source's open threads (`Comma.OpenThreads`) leave with its items.
  @source_schemas [MemberSourceItem, MemberSourceState, OpenThread, OpenThreadCursor]
  @content ~w(toolkit url app title excerpt context prompt_context relationship recipient facts provider_ids fingerprint)a
  # Version prefix for the per-item independent fingerprint format. Existing
  # pre-v3 rows rebase silently once on first collection without triggering
  # `changed` or clearing `baseline`/`attention`.
  @fingerprint_version "v3:"

  defmacrop legacy_budget_expired?(item, cutoff) do
    quote do
      fragment(
        "coalesce(?->>'reason', '') = ANY(?)",
        unquote(item).attention,
        type(^@legacy_budget_defer_reasons, {:array, :string})
      ) and unquote(item).changed_at < ^unquote(cutoff)
    end
  end

  # Priority tiers for `pending/2` so high-volume background noise (CI failures,
  # Drive file edits, Notion edits, junk mail) cannot starve direct human DMs,
  # mentions, direct emails, PR review requests, or issue assignments.
  @high_priority_relationships ~w(
    direct_message_to_you
    mentioned_you
    awaiting_your_reply
    review_requested_from_you
    assigned_to_you
    assigned_or_mentioned_you
    your_recent_inbox_and_upcoming_events
    invited_you
  )
  @low_priority_relationships ~w(
    failed_in_your_repo
    open_in_your_repo
    authored_by_you
    your_recently_changed_file
    edited_by_you
    in_your_junk_folder
  )
  @known_expanded_lanes MapSet.new(~w(
    outlook_folders
    outlook_sent_replies
    gmail_sent_replies
  ))
  @trusted_mail_rebasable_relations ~w(
    awaiting_your_reply
    in_your_mail_folder
    replied_in_your_thread
    your_recent_inbox_and_upcoming_events
  )

  def retention_days, do: @retention_days
  def judge_attempts, do: @judge_attempts
  def discovery_source_id, do: @discovery_source_id

  @doc "Reads the current `MemberSourceState` for the virtual open-web discovery source."
  def discovery_state(profile_id) when is_binary(profile_id) do
    Repo.get_by(MemberSourceState, profile_id: profile_id, source_id: @discovery_source_id)
  end

  @doc """
  Records Stage 1 open-web discovery candidates into the single normalized
  signal pool under `source_id: "internal:open_web"` (`toolkit: "open_web"`)
  with `baseline: false` and lowercase SHA-256 URL `item_key`. Passing `[]`
  updates only the Dreamer's bounded `MemberSourceState.bound` metadata
  (cooldown, interest rotation cursor, seen URL ring buffer).

  Pass `expected_reset_generation: gen` to guard against stale runs racing
  across `proactive.reset`; mismatches abort inside the `FOR UPDATE` lock
  without writing items or state.
  """
  def record_discovery(
        profile_id,
        items,
        bound \\ %{},
        now \\ SystemsClock.utc_now(),
        opts \\ []
      )
      when is_binary(profile_id) and is_list(items) and is_map(bound) and is_list(opts) do
    {us, _prec} = now.microsecond
    now = %{now | microsecond: {us, 6}}
    expected_gen = Keyword.get(opts, :expected_reset_generation)

    Repo.transaction(fn ->
      profile =
        Repo.one!(
          from(p in RecommendationProfile, where: p.id == ^profile_id, lock: "FOR UPDATE")
        )

      if is_integer(expected_gen) and profile.proactive_reset_generation != expected_gen do
        %{new: 0, changed: 0, stale_generation: true}
      else
        state =
          Repo.get_by(MemberSourceState, profile_id: profile_id, source_id: @discovery_source_id)

        normalized =
          items
          |> Enum.filter(&is_map/1)
          |> Enum.map(fn raw ->
            url = canonical_discovery_url(raw["url"])
            item_key = Base.encode16(:crypto.hash(:sha256, url), case: :lower)

            raw
            |> Map.put("toolkit", "open_web")
            |> Map.put("app", "Open Web")
            |> Map.put("url", url)
            |> Map.put("item_key", item_key)
            |> bounded()
          end)
          |> Enum.reject(&(&1.url == ""))
          |> Enum.uniq_by(& &1.item_key)

        new_keys = Enum.map(normalized, & &1.item_key)

        existing =
          if new_keys == [] do
            %{}
          else
            from(i in MemberSourceItem,
              where:
                i.profile_id == ^profile_id and i.source_id == ^@discovery_source_id and
                  i.item_key in ^new_keys,
              lock: "FOR UPDATE",
              select: {i.item_key, i}
            )
            |> Repo.all()
            |> Map.new()
          end

        fresh_rows =
          for item <- normalized, not Map.has_key?(existing, item.item_key) do
            Map.merge(item, %{
              id: SystemsRuntime.Proc.uuid(),
              profile_id: profile_id,
              source_id: @discovery_source_id,
              baseline: false,
              attention: nil,
              first_seen_at: now,
              last_seen_at: now,
              changed_at: now
            })
          end

        if fresh_rows != [], do: Repo.insert_all(MemberSourceItem, fresh_rows)

        changed_count =
          Enum.reduce(normalized, 0, fn item, acc ->
            case existing[item.item_key] do
              %MemberSourceItem{fingerprint: fp} = old when fp != item.fingerprint ->
                attrs =
                  item
                  |> Map.take([:title, :excerpt, :facts, :fingerprint])
                  |> Map.merge(%{changed_at: now, last_seen_at: now})

                old
                |> Ecto.Changeset.change(attrs)
                |> Ecto.Changeset.force_change(:attention, nil)
                |> Repo.update!()

                acc + 1

              _ ->
                acc
            end
          end)

        prev_keys = (state && state.current_keys) || []

        merged_keys =
          (new_keys ++ prev_keys)
          |> Enum.uniq()
          |> Enum.take(@discovery_max_current_keys)

        merged_bound = Map.merge((state && state.bound) || %{}, bound)

        put_state(state, profile_id, @discovery_source_id, now, %{
          toolkit: "open_web",
          app: "Open Web",
          subject: nil,
          bound: merged_bound,
          failure: nil,
          current_keys: merged_keys,
          lane_baselines: %{},
          collected_at: now,
          baseline_at: (state && state.baseline_at) || now
        })

        %{new: length(fresh_rows), changed: changed_count}
      end
    end)
  end

  @doc """
  Records one collection and deletes the items and states of sources the
  profile no longer enables.

  `collection.collected` maps a source ID to its `"toolkit"`, `"app"`,
  `"subject"`, `"bound"`, optional partial-read `"warning"` and normalized
  `"items"`. `collection.failed` maps a source ID to its failure; a failed
  source keeps its items and its last successful state. A source collected for
  the first time, or not collected for the retention period, is a baseline:
  its items are history, not arrivals. Returns the arrivals and changes
  consumers will see.
  """
  def record(profile_id, collection, enabled_source_ids, now \\ SystemsClock.utc_now())
      when is_binary(profile_id) and is_list(enabled_source_ids) do
    Repo.transaction(fn ->
      # The provider read may predate a settings change. Only the locked
      # profile's current member selection can admit or retain source items.
      profile =
        Repo.one!(
          from(p in RecommendationProfile, where: p.id == ^profile_id, lock: "FOR UPDATE")
        )

      current = enabled_source_ids(profile)
      admitted = Enum.filter(enabled_source_ids, &(&1 in current))
      collected = Map.take(collection[:collected] || %{}, admitted)

      failed =
        (collection[:failed] || %{})
        |> Map.take(admitted)
        |> Map.drop(Map.keys(collected))

      :ok = retain_sources(profile_id, current, removed_source_ids: enabled_source_ids -- current)

      states =
        from(s in MemberSourceState, where: s.profile_id == ^profile_id)
        |> Repo.all()
        |> Map.new(&{&1.source_id, &1})

      batch_collected_at = collection[:collected_at_ms]

      counts =
        Enum.reduce(collected, %{new: 0, changed: 0}, fn {source_id, source}, counts ->
          state = states[source_id]
          baseline = baseline?(state, now)
          {read_at_ms, read_at} = parse_read_at(source["collected_at"] || batch_collected_at, now)

          if stale_read?(state, read_at_ms) do
            counts
          else
            incremental? = source["incremental"] == true and not baseline and not is_nil(state)
            truncated? = get_in(source, ["bound", "truncated"]) == true
            items = source["items"] || []
            reported_lanes = normalize_reported_lanes(source["lanes"])

            prev_lane_baselines =
              if baseline or is_nil(state),
                do: %{},
                else: parse_lane_baselines(state.lane_baselines)

            next_lane_baselines =
              merge_lane_baselines(prev_lane_baselines, reported_lanes, read_at)

            prev_answered =
              if baseline or is_nil(state),
                do: %{},
                else: parse_answered_threads(state.bound)

            active_thread_hashes =
              items
              |> List.wrap()
              |> Enum.flat_map(fn item ->
                case get_in(item, ["provider_ids", "threadId"]) do
                  tid when is_binary(tid) and tid != "" -> [thread_hash(tid)]
                  _ -> []
                end
              end)
              |> MapSet.new()

            merged_answered =
              merge_answered_threads(
                prev_answered,
                source["answered_threads"],
                active_thread_hashes
              )

            recorded =
              record_source(
                profile_id,
                source_id,
                items,
                baseline,
                prev_lane_baselines,
                merged_answered,
                truncated?,
                now,
                incremental?: incremental?,
                prev_keys: if(incremental?, do: state.current_keys || [], else: []),
                removed_thread_ids:
                  if(incremental?,
                    do: normalize_thread_ids(source["removed_thread_ids"]),
                    else: []
                  ),
                removed_message_ids:
                  if(incremental?,
                    do: normalize_thread_ids(source["removed_message_ids"]),
                    else: []
                  )
              )

            keys = recorded.keys

            next_bound =
              build_next_bound(
                source["bound"],
                state && state.bound,
                read_at_ms,
                merged_answered,
                source["sync_cursor"],
                incremental?
              )

            put_state(state, profile_id, source_id, now, %{
              toolkit: source["toolkit"],
              app: source["app"] || "",
              subject: source["subject"],
              bound: next_bound,
              failure: source["warning"],
              current_keys: keys,
              lane_baselines: next_lane_baselines,
              collected_at: now,
              baseline_at: if(baseline, do: now, else: state.baseline_at)
            })

            if baseline,
              do: counts,
              else: %{new: counts.new + recorded.new, changed: counts.changed + recorded.changed}
          end
        end)

      for {source_id, failure} <- failed do
        state = states[source_id]

        raw_ms =
          (is_map(failure) and failure["collected_at"]) || batch_collected_at

        {read_at_ms, _read_at} = parse_read_at(raw_ms, now)

        if not stale_read?(state, read_at_ms) do
          next_bound = put_attempted_watermark(state && state.bound, read_at_ms)

          attrs = %{
            toolkit: (state && state.toolkit) || failure["toolkit"] || failure["appId"] || "",
            failure: failure
          }

          attrs = if is_nil(next_bound), do: attrs, else: Map.put(attrs, :bound, next_bound)
          put_state(state, profile_id, source_id, now, attrs)
        end
      end

      counts
    end)
  end

  @doc "The IDs of the sources that the profile enables for collection."
  def enabled_source_ids(%RecommendationProfile{sources: sources}, toolkit \\ nil) do
    for %{"enabled" => true, "connectionId" => id} = s <- sources || [],
        is_binary(id) and (is_nil(toolkit) or toolkit in [s["appId"], s["toolkit"]]),
        do: id
  end

  @doc "Latest read-start watermark (Unix ms) recorded per source for `profile_id`."
  def read_watermarks(profile_id) when is_binary(profile_id) do
    from(s in MemberSourceState,
      where: s.profile_id == ^profile_id,
      select: {s.source_id, s.bound}
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn {source_id, bound}, acc ->
      case bound_watermark_ms(bound) do
        ms when is_integer(ms) -> Map.put(acc, source_id, ms)
        nil -> acc
      end
    end)
  end

  @doc "Latest provider sync cursor recorded per source for `profile_id`."
  def sync_cursors(profile_id, now \\ SystemsClock.utc_now()) when is_binary(profile_id) do
    from(s in MemberSourceState,
      where: s.profile_id == ^profile_id
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn state, acc ->
      if baseline?(state, now) do
        acc
      else
        case valid_sync_cursor(is_map(state.bound) && state.bound["syncCursor"]) do
          %{} = cursor -> Map.put(acc, state.source_id, cursor)
          nil -> acc
        end
      end
    end)
  end

  @doc "Whether the profile currently stores any pooled items, source states, or open threads."
  def has_pooled_data?(profile_id) when is_binary(profile_id) do
    Enum.any?(@source_schemas, fn schema ->
      Repo.exists?(from(r in schema, where: r.profile_id == ^profile_id))
    end)
  end

  @doc """
  Deletes the items, states and open threads of every source outside
  `source_ids`, such as a source the member turned off. Recording checks the
  current profile under its lock, so a late read cannot restore a disabled
  source.
  """
  def retain_sources(profile_id, source_ids, _opts \\ [])
      when is_binary(profile_id) and is_list(source_ids) do
    kept = [@discovery_source_id | source_ids]

    Enum.each(@source_schemas, fn schema ->
      from(r in schema, where: r.profile_id == ^profile_id and r.source_id not in ^kept)
      |> Repo.delete_all()
    end)

    :ok
  end

  # A first collection, or one after the retention period, is a baseline: the
  # sweep may have deleted its history, which must not return as arrivals.
  defp baseline?(%MemberSourceState{collected_at: %DateTime{} = collected}, now),
    do: DateTime.diff(now, collected, :second) > @retention_days * 86_400

  defp baseline?(_state, _now), do: true

  defp put_state(nil, profile_id, source_id, now, attrs) do
    Repo.insert!(
      struct(
        MemberSourceState,
        Map.merge(attrs, %{profile_id: profile_id, source_id: source_id, attempted_at: now})
      )
    )
  end

  defp put_state(state, _profile_id, _source_id, now, attrs) do
    state
    |> Ecto.Changeset.change(Map.put(attrs, :attempted_at, now))
    |> Repo.update!()
  end

  @doc """
  The profile's sources and their items present in each source's latest
  successful collection, in the order the source returned them. A source
  whose latest attempt failed reports its failure and no items.
  """
  def current(profile_id), do: current_rows(profile_id, nil)

  def current_for_toolkit(id, toolkit) when is_binary(id),
    do: current_for_toolkit(Repo.get!(RecommendationProfile, id), toolkit)

  def current_for_toolkit(%RecommendationProfile{id: profile_id} = profile, toolkit) do
    rows = current_rows(profile_id, enabled_source_ids(profile, toolkit))

    items =
      for %{items: items} <- rows,
          {i, rank} <- Enum.with_index(items),
          is_binary(i.url),
          is_nil(toolkit) or i.toolkit == toolkit,
          i.attention["outcome"] not in (@terminal_outcomes ++ ~w(ignored closed)),
          do: {rank, i}

    ordered = items |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))

    %{
      items: Enum.uniq_by(ordered, & &1.url),
      collected?: Enum.any?(rows, & &1.state.collected_at),
      stale?: Enum.any?(rows, &failed_latest?(&1.state))
    }
  end

  defp current_rows(profile_id, ids) do
    query =
      from(s in MemberSourceState,
        where: s.profile_id == ^profile_id and s.source_id != ^@discovery_source_id,
        order_by: s.source_id
      )

    states = Repo.all(if is_nil(ids), do: query, else: where(query, [s], s.source_id in ^ids))
    keys = Enum.flat_map(states, & &1.current_keys)

    items =
      from(i in MemberSourceItem, where: i.profile_id == ^profile_id and i.item_key in ^keys)
      |> Repo.all()
      |> Map.new(&{{&1.source_id, &1.item_key}, &1})

    Enum.map(states, fn state ->
      collected = not is_nil(state.collected_at) and not failed_latest?(state)

      # Items keep the order in which the source returned them.
      items =
        if collected or not is_nil(ids),
          do: Enum.flat_map(state.current_keys, &List.wrap(items[{state.source_id, &1}])),
          else: []

      %{state: state, items: items, collected: collected}
    end)
  end

  @doc """
  The items of `current/1` that `toolkits` collected with a `start` and an
  `end`, read without the rest of the pool. Unlike `current_calendar_items/5`
  it applies no meeting rule: solo holds, naive local times with a `timeZone`
  and participation facts stay for the caller to judge.
  """
  def current_events(profile_id, toolkits) when is_binary(profile_id) and is_list(toolkits) do
    from(i in MemberSourceItem,
      join: s in MemberSourceState,
      on: s.profile_id == i.profile_id and s.source_id == i.source_id,
      where:
        i.profile_id == ^profile_id and
          i.toolkit in ^toolkits and
          not is_nil(s.collected_at) and
          (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
          fragment("? = ANY(?)", i.item_key, s.current_keys) and
          fragment("(? -> 'start') IS NOT NULL AND (? -> 'end') IS NOT NULL", i.facts, i.facts),
      order_by: [
        asc: s.source_id,
        asc: fragment("array_position(?, ?)", s.current_keys, i.item_key)
      ]
    )
    |> Repo.all()
  end

  @doc """
  At most `limit` newest items belonging to currently collected, non-failed
  sources of `profile_id`, bounded directly in SQL.
  """
  def current_recent(profile_id, limit)
      when is_binary(profile_id) and is_integer(limit) and limit > 0 do
    from(i in MemberSourceItem,
      join: s in MemberSourceState,
      on: s.profile_id == i.profile_id and s.source_id == i.source_id,
      where:
        i.profile_id == ^profile_id and
          i.source_id != ^@discovery_source_id and
          not is_nil(s.collected_at) and
          (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
          fragment("? = ANY(?)", i.item_key, s.current_keys),
      order_by: [desc: i.changed_at, asc: i.id],
      limit: ^limit
    )
    |> Repo.all()
  end

  @doc """
  At most `limit` current timed calendar event items belonging to currently
  collected, non-failed sources of `profile_id` restricted to `toolkits`,
  filtered in SQL to the active `[now_ms, now_ms + horizon_ms]` window and
  ordered chronologically by event start time before applying `LIMIT`.
  """
  def current_calendar_items(profile_id, toolkits, now_ms, horizon_ms, limit)
      when is_binary(profile_id) and is_list(toolkits) and is_integer(now_ms) and
             is_integer(horizon_ms) and horizon_ms > 0 and is_integer(limit) and limit > 0 do
    if toolkits == [] do
      []
    else
      now_dt = DateTime.from_unix!(now_ms, :millisecond)
      horizon_dt = DateTime.from_unix!(now_ms + horizon_ms, :millisecond)

      from(i in MemberSourceItem,
        join: s in MemberSourceState,
        on: s.profile_id == i.profile_id and s.source_id == i.source_id,
        where:
          i.profile_id == ^profile_id and
            i.toolkit in ^toolkits and
            not is_nil(s.collected_at) and
            (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
            fragment("? = ANY(?)", i.item_key, s.current_keys) and
            fragment(
              """
              COALESCE(? ->> 'status', '') != 'cancelled'
              AND COALESCE(? ->> 'isCancelled', 'false') != 'true'
              AND COALESCE(? ->> 'responseStatus', '') != 'declined'
              AND COALESCE(? ->> 'allDay', 'false') != 'true'
              AND COALESCE(? ->> 'isAllDay', 'false') != 'true'
              AND (
                BTRIM(COALESCE(? ->> 'meetingUrl', '')) != ''
                OR (jsonb_typeof(? -> 'attendeeCount') = 'number' AND (? ->> 'attendeeCount')::numeric > 0)
                OR (jsonb_typeof(? -> 'attendees') = 'array' AND jsonb_array_length(? -> 'attendees') > 0)
                OR COALESCE(? ->> 'location', '') ~* 'http(s|)://'
                OR COALESCE(? ->> 'description', '') ~* 'http(s|)://'
                OR COALESCE(? ->> 'bodyPreview', '') ~* 'http(s|)://'
                OR COALESCE(? ->> 'text', '') ~* 'http(s|)://'
              )
              AND
              (CASE
                WHEN (CASE WHEN jsonb_typeof(? -> 'start') = 'object' THEN ? -> 'start' ->> 'dateTime' ELSE ? ->> 'start' END) ~ '^\\d{4}-\\d{2}-\\d{2}T'
                THEN (CASE WHEN jsonb_typeof(? -> 'start') = 'object' THEN ? -> 'start' ->> 'dateTime' ELSE ? ->> 'start' END)::timestamptz
              END) <= ?
              AND
              (CASE
                WHEN (CASE WHEN jsonb_typeof(? -> 'end') = 'object' THEN ? -> 'end' ->> 'dateTime' ELSE ? ->> 'end' END) ~ '^\\d{4}-\\d{2}-\\d{2}T'
                THEN (CASE WHEN jsonb_typeof(? -> 'end') = 'object' THEN ? -> 'end' ->> 'dateTime' ELSE ? ->> 'end' END)::timestamptz
              END) > ?
              """,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              i.context,
              i.context,
              i.context,
              i.context,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              ^horizon_dt,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              ^now_dt
            ),
        order_by: [
          asc:
            fragment(
              """
              (CASE
                WHEN (CASE WHEN jsonb_typeof(? -> 'start') = 'object' THEN ? -> 'start' ->> 'dateTime' ELSE ? ->> 'start' END) ~ '^\\d{4}-\\d{2}-\\d{2}T'
                THEN (CASE WHEN jsonb_typeof(? -> 'start') = 'object' THEN ? -> 'start' ->> 'dateTime' ELSE ? ->> 'start' END)::timestamptz
              END)
              """,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              i.facts,
              i.facts
            ),
          asc: i.id
        ],
        limit: ^limit
      )
      |> Repo.all()
    end
  end

  # A partial read keeps its warning with a successful collection time. Only an
  # attempt newer than the last success failed as a whole.
  defp failed_latest?(%MemberSourceState{failure: nil}), do: false

  defp failed_latest?(state),
    do:
      is_nil(state.collected_at) or
        DateTime.compare(state.attempted_at, state.collected_at) == :gt

  @doc """
  The owner's pool item for one source URL in a Workspace, or nil. The Router
  reads it for a matter the check handed over before a Routine snapshot names it.
  """
  def find(workspace_id, user_id, source_id, url) do
    rows =
      from(i in MemberSourceItem,
        join: p in RecommendationProfile,
        on: p.id == i.profile_id,
        where:
          p.workspace_id == ^workspace_id and p.user_id == ^user_id and
            i.source_id == ^source_id and
            (i.url == ^url or
               fragment(
                 "coalesce(?->'_prior_urls', '[]'::jsonb) @> jsonb_build_array(?::text)",
                 i.provider_ids,
                 ^url
               )),
        order_by: [desc: fragment("? = ?", i.url, ^url), desc: i.changed_at],
        limit: 2
      )
      |> Repo.all()

    case rows do
      [single] -> single
      [first, _second] -> if first.url == url, do: first, else: nil
      [] -> nil
    end
  end

  @doc "Returns the item's current URL and any bounded prior URLs recorded on in-place relocation."
  def item_urls(%MemberSourceItem{url: url, provider_ids: pids}) do
    prior = if is_map(pids), do: List.wrap(pids["_prior_urls"]), else: []

    [url | prior]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  def item_urls(_other), do: []

  @doc "Whether every enabled source was attempted within `max_age_s` seconds."
  def fresh?(profile_id, enabled_source_ids, max_age_s, now \\ SystemsClock.utc_now()) do
    cutoff = DateTime.add(now, -max_age_s, :second)

    attempted =
      from(s in MemberSourceState,
        where:
          s.profile_id == ^profile_id and s.source_id in ^enabled_source_ids and
            s.attempted_at >= ^cutoff,
        select: count(s.id)
      )
      |> Repo.one()

    attempted == length(Enum.uniq(enabled_source_ids))
  end

  @doc "Collected sources of these toolkits that have no provider trigger yet."
  def untriggered(profile_id, toolkits) when is_list(toolkits) do
    from(s in MemberSourceState,
      where:
        s.profile_id == ^profile_id and s.toolkit in ^toolkits and is_nil(s.trigger_id) and
          not is_nil(s.collected_at)
    )
    |> Repo.all()
  end

  defp canonical_discovery_url(url) when is_binary(url) do
    trimmed = String.trim(url)

    case URI.parse(trimmed) do
      %URI{scheme: scheme, host: host} = uri
      when is_binary(scheme) and is_binary(host) and host != "" ->
        %{uri | scheme: String.downcase(scheme), host: String.downcase(host), fragment: nil}
        |> URI.to_string()

      _ ->
        trimmed
    end
  end

  defp canonical_discovery_url(_), do: ""

  @doc "The profile's source states, in a stable display order."
  def states(profile_id) do
    from(s in MemberSourceState,
      where: s.profile_id == ^profile_id,
      order_by: [asc: s.app, asc: s.source_id]
    )
    |> Repo.all()
  end

  @doc """
  Up to `limit` items that a consumer judged, latest judgment first. The pool
  holds at most #{@per_source_limit} items per source for #{@retention_days}
  days, so the read is bounded by the owner's enabled sources. Unnotified
  `internal:open_web` discovery rows are excluded before applying `limit`.
  """
  def judged(profile_id, limit) when is_integer(limit) and limit > 0 do
    from(i in MemberSourceItem,
      where:
        i.profile_id == ^profile_id and
          not is_nil(i.attention) and
          i.source_id != ^@discovery_source_id,
      order_by: [desc: json_int(i.attention, "at"), desc: i.id],
      limit: ^limit
    )
    |> Repo.all()
  end

  @doc "True when any non-virtual external source has rows or state for `profile_id`."
  def has_external_pooled_data?(profile_id) when is_binary(profile_id) do
    Repo.exists?(
      from(s in MemberSourceState,
        where: s.profile_id == ^profile_id and s.source_id != ^@discovery_source_id
      )
    ) or
      Repo.exists?(
        from(i in MemberSourceItem,
          where: i.profile_id == ^profile_id and i.source_id != ^@discovery_source_id
        )
      )
  end

  def has_external_pooled_data?(_), do: false

  @doc """
  Active actionable obligations (`role == "act"` with `outcome` in `quiet` /
  `deferred` and a non-subscribed link), ordered soonest deadline first so
  long-horizon tasks are never crowded out of the Notebook or Routine by newer
  quiet noise.
  """
  def active_obligations(profile_id, limit \\ 24)
      when is_binary(profile_id) and is_integer(limit) and limit > 0 do
    Repo.all(obligations(profile_id, limit))
  end

  defp obligations(profile_id, limit) do
    from(i in MemberSourceItem,
      where:
        i.profile_id == ^profile_id and
          not is_nil(i.attention) and
          fragment("?->>'role'", i.attention) == "act" and
          fragment("?->>'outcome'", i.attention) in ["quiet", "deferred"] and
          fragment(
            "coalesce(?->'assessment'->>'link', '') NOT IN ('subscribed', 'none')",
            i.attention
          ),
      order_by: [
        asc_nulls_last: json_int(i.attention, "due_at"),
        desc: json_int(i.attention, "at"),
        desc: i.id
      ],
      limit: ^limit
    )
  end

  @doc "Recent actions outside the last collection page, for review only."
  def off_page_actions(profile_id, enabled_ids, since_ms, now_ms, limit) do
    since = DateTime.from_unix!(since_ms, :millisecond)
    now = DateTime.from_unix!(now_ms, :millisecond)

    from(i in obligations(profile_id, limit),
      join: s in MemberSourceState,
      on: s.profile_id == i.profile_id and s.source_id == i.source_id,
      where:
        i.source_id in ^enabled_ids and not i.baseline and
          not is_nil(s.collected_at) and (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
          not fragment("? = ANY(?)", i.item_key, s.current_keys) and
          (i.toolkit not in ["gmail", "outlook"] or
             fragment("coalesce(?->>'truncated', '') = 'true'", s.bound)) and
          i.last_seen_at >= ^since and i.last_seen_at <= ^now and
          fragment("?->>'decision'", i.attention) == "briefing" and
          fragment("?->>'outcome'", i.attention) == "quiet" and
          not quiet_withdrawn?(i.attention) and
          fragment("coalesce(?->>'waiting_withdrawn', 'false') <> 'true'", i.attention) and
          json_int(i.attention, "at") <= ^now_ms,
      select: {i, json_int(i.attention, "at")}
    )
    |> Repo.all()
    |> Enum.map(fn {row, at} -> put_in(row.attention["at"], at) end)
  end

  @doc """
  At most `limit` newest current items for one collected, non-failed `source_id`
  whose `changed_at` falls on or after `since_dt`. Used by
  `CommaWeb.ProactiveFirstAudit` with zero extra provider API calls.
  """
  def recent_source_items(profile_id, source_id, %DateTime{} = since_dt, limit \\ 24)
      when is_binary(profile_id) and is_binary(source_id) and is_integer(limit) and limit > 0 do
    from(i in MemberSourceItem,
      join: s in MemberSourceState,
      on: s.profile_id == i.profile_id and s.source_id == i.source_id,
      where:
        i.profile_id == ^profile_id and
          i.source_id == ^source_id and
          not is_nil(s.collected_at) and
          (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
          fragment("? = ANY(?)", i.item_key, s.current_keys) and
          i.changed_at >= ^since_dt,
      order_by: [
        desc_nulls_last:
          fragment(
            "coalesce(nullif(?->>'messageTimestamp', ''), nullif(?->>'occurredAt', ''))",
            i.facts,
            i.facts
          ),
        desc: i.changed_at,
        asc: i.id
      ],
      limit: ^limit
    )
    |> Repo.all()
  end

  @doc """
  At most `limit` recent non-baseline items across healthy enabled sources of
  `profile_id` whose `changed_at` falls on or after `since_dt`, newest first.
  Used by `CommaWeb.ProactiveMorningBrief` for local cross-source ledger review
  with zero extra provider API calls. When `:enabled_source_ids` is omitted,
  filters to the profile's currently enabled sources.
  """
  def recent_activity_items(profile_id, since_dt, opts_or_limit \\ 40)

  def recent_activity_items(profile_id, %DateTime{} = since_dt, limit)
      when is_binary(profile_id) and is_integer(limit) and limit > 0 do
    recent_activity_items(profile_id, since_dt, limit: limit)
  end

  def recent_activity_items(profile_id, %DateTime{} = since_dt, opts)
      when is_binary(profile_id) and is_list(opts) do
    limit = Keyword.get(opts, :limit, 40)

    enabled_ids =
      case Keyword.get(opts, :enabled_source_ids) do
        ids when is_list(ids) ->
          ids

        _ ->
          case Repo.get(RecommendationProfile, profile_id) do
            %RecommendationProfile{} = profile -> enabled_source_ids(profile)
            nil -> []
          end
      end

    if enabled_ids == [] do
      []
    else
      from(i in MemberSourceItem,
        join: s in MemberSourceState,
        on: s.profile_id == i.profile_id and s.source_id == i.source_id,
        where:
          i.profile_id == ^profile_id and
            i.source_id in ^enabled_ids and
            not i.baseline and
            i.changed_at >= ^since_dt and
            not is_nil(s.collected_at) and
            (is_nil(s.failure) or s.attempted_at <= s.collected_at),
        order_by: [desc: i.changed_at, asc: i.id],
        limit: ^limit
      )
      |> Repo.all()
    end
  end

  @doc false
  def quiet_withdrawn_item?(%MemberSourceItem{id: id}) when is_binary(id) do
    from(i in MemberSourceItem,
      where:
        i.id == ^id and
          (quiet_withdrawn?(i.attention) or
             fragment("coalesce(?->>'waiting_withdrawn', 'false') = 'true'", i.attention)),
      limit: 1
    )
    |> Repo.exists?()
  end

  def quiet_withdrawn_item?(_), do: false

  @doc "Source items grouped by the requested source and current or prior thread URL."
  def open_thread_items(profile_id, pairs) do
    fields = ~w(source_id url item_key toolkit provider_ids facts changed_at first_seen_at)a
    {sources, urls} = Enum.unzip(pairs)

    from(i in MemberSourceItem,
      join:
        candidate in fragment(
          "SELECT * FROM unnest(?::text[], ?::text[]) AS k(source_id, url)",
          ^sources,
          ^urls
        ),
      on:
        i.source_id == candidate.source_id and
          (i.url == candidate.url or
             fragment("?->'_prior_urls' @> jsonb_build_array(?)", i.provider_ids, candidate.url) or
             fragment("?->'_prior_urls' @> jsonb_build_array(?)", i.facts, candidate.url)),
      where: i.profile_id == ^profile_id and i.source_id in ^sources,
      order_by: [desc: i.url == candidate.url, desc: i.changed_at, desc: i.id],
      limit: ^(length(pairs) * @per_source_limit),
      select: {candidate.url, struct(i, ^fields)}
    )
    |> Repo.all()
    |> Enum.group_by(fn {url, row} -> {row.source_id, url} end, &elem(&1, 1))
  end

  @doc "Current quiet actions and verified updates for one daily review."
  def daily_review_items(profile_id, enabled_ids, since_ms, now_ms, limit) do
    from(i in MemberSourceItem,
      join: s in MemberSourceState,
      on: s.profile_id == i.profile_id and s.source_id == i.source_id,
      where:
        i.profile_id == ^profile_id and i.source_id in ^enabled_ids and not i.baseline and
          not is_nil(s.collected_at) and (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
          fragment("? = ANY(?)", i.item_key, s.current_keys) and
          fragment("?->>'outcome'", i.attention) == "quiet" and
          json_int(i.attention, "at") <= ^now_ms and
          ((fragment("?->>'decision'", i.attention) == "signal" and
              json_int(i.attention, "at") >= ^since_ms) or
             (fragment("?->>'decision'", i.attention) == "briefing" and
                fragment("?->>'role'", i.attention) == "act")),
      order_by: [
        asc_nulls_last: json_int(i.attention, "due_at"),
        desc: json_int(i.attention, "at"),
        desc: i.id
      ],
      select: {i, json_int(i.attention, "at")},
      limit: ^limit
    )
    |> Repo.all()
    |> Enum.map(fn {row, at} -> put_in(row.attention["at"], at) end)
  end

  @doc """
  At most `limit` current items downgraded by an owner `brief_only` scope rule
  (`attention.assessment.scope_brief_only == true`) settled on or after
  `since_ms`, through `now_ms`, with a quiet outcome.
  """
  def recent_brief_only_items(profile_id, since_ms, now_ms, limit)
      when is_binary(profile_id) and is_integer(since_ms) and is_integer(now_ms) and
             is_integer(limit) and limit > 0 do
    from(i in MemberSourceItem,
      join: s in MemberSourceState,
      on: s.profile_id == i.profile_id and s.source_id == i.source_id,
      where:
        i.profile_id == ^profile_id and
          i.source_id != ^@discovery_source_id and
          not is_nil(s.collected_at) and
          (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
          fragment("? = ANY(?)", i.item_key, s.current_keys) and
          not is_nil(i.attention) and
          fragment(
            "coalesce(?->'assessment'->>'scope_brief_only', 'false') = 'true'",
            i.attention
          ) and
          fragment("?->>'outcome'", i.attention) == "quiet" and
          json_int(i.attention, "at") >= ^since_ms and json_int(i.attention, "at") <= ^now_ms,
      order_by: [desc: json_int(i.attention, "at"), desc: i.id],
      limit: ^limit
    )
    |> Repo.all()
  end

  @doc """
  At most `limit` current items deferred within `[since_ms, now]` (such as
  overnight quiet-hours or busy-meeting deferrals), newest first. To know which
  deferred items a check can still deliver, use `recoverable_deferred_items/3`.
  """
  def recent_deferred_items(profile_id, since_ms, limit \\ 8)
      when is_binary(profile_id) and is_integer(since_ms) and is_integer(limit) and limit > 0 do
    from(i in MemberSourceItem,
      join: s in MemberSourceState,
      on: s.profile_id == i.profile_id and s.source_id == i.source_id,
      where:
        i.profile_id == ^profile_id and
          i.source_id != ^@discovery_source_id and
          not is_nil(s.collected_at) and
          (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
          fragment("? = ANY(?)", i.item_key, s.current_keys) and
          not is_nil(i.attention) and
          fragment("?->>'outcome'", i.attention) == "deferred" and
          json_int(i.attention, "at") >= ^since_ms,
      order_by: [desc: json_int(i.attention, "at"), desc: i.id],
      limit: ^limit
    )
    |> Repo.all()
  end

  @doc """
  Returns the unique pooled Gmail URL for `(profile_id, source_id, message_id)`,
  or `nil` when absent or ambiguous across multiple rows.
  """
  def unique_url_by_message_id(profile_id, source_id, message_id)
      when is_binary(profile_id) and profile_id != "" and
             is_binary(source_id) and source_id != "" and
             is_binary(message_id) and message_id != "" do
    query =
      from(i in MemberSourceItem,
        where:
          i.profile_id == ^profile_id and i.source_id == ^source_id and i.toolkit == "gmail" and
            fragment("?->>'messageId' = ?", i.provider_ids, ^message_id),
        select: i.url,
        limit: 2
      )

    case Repo.all(query) do
      [url] when is_binary(url) and url != "" -> url
      _ -> nil
    end
  end

  def unique_url_by_message_id(_profile_id, _source_id, _message_id), do: nil

  @doc false
  def url_match_identities(profile_id, source_id, url)
      when is_binary(profile_id) and profile_id != "" and
             is_binary(source_id) and source_id != "" and
             is_binary(url) and url != "" do
    from(i in MemberSourceItem,
      where:
        i.profile_id == ^profile_id and i.source_id == ^source_id and
          (i.url == ^url or
             fragment(
               "coalesce(?->'_prior_urls', '[]'::jsonb) @> jsonb_build_array(?::text)",
               i.provider_ids,
               ^url
             )),
      select: {i.toolkit, i.url, fragment("?->>'messageId'", i.provider_ids)}
    )
    |> Repo.all()
  end

  def url_match_identities(_profile_id, _source_id, _url), do: []

  @doc """
  Marks any pooled items matching `url` as resolved and clears their `due_at`
  and `next_at` wakeups so closed obligations stop re-waking.
  """
  def clear_due_by_url(profile_id, url, now \\ SystemsClock.utc_now(), opts \\ [])

  def clear_due_by_url(profile_id, url, %DateTime{} = now, opts)
      when is_binary(profile_id) and is_binary(url) and url != "" and is_list(opts) do
    now_ms = DateTime.to_unix(now, :millisecond)
    source_id = Keyword.get(opts, :source_id)
    scoped? = is_binary(source_id) and source_id != ""

    matches_query =
      from(i in MemberSourceItem,
        where:
          i.profile_id == ^profile_id and
            (i.url == ^url or
               fragment(
                 "coalesce(?->'_prior_urls', '[]'::jsonb) @> jsonb_build_array(?::text)",
                 i.provider_ids,
                 ^url
               )),
        select: {i.id, i.source_id, not is_nil(i.attention)}
      )

    matches_query =
      if scoped?,
        do: from(i in matches_query, where: i.source_id == ^source_id),
        else: matches_query

    matches = Repo.all(matches_query)
    distinct_sources = matches |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    target_ids =
      if not scoped? and length(distinct_sources) > 1 do
        []
      else
        for {id, _sid, true} <- matches, do: id
      end

    case target_ids do
      [] ->
        0

      ids ->
        {count, _} =
          from(i in MemberSourceItem,
            where: i.id in ^ids and not is_nil(i.attention),
            update: [
              set: [
                attention:
                  fragment(
                    "(? - 'due_at' - 'next_at') || ?::jsonb",
                    i.attention,
                    ^%{"outcome" => "resolved", "at" => now_ms}
                  )
              ]
            ]
          )
          |> Repo.update_all([])

        count
    end
  end

  def clear_due_by_url(_profile_id, _url, _now, _opts), do: 0

  @doc "Returns `url` together with any current or prior URLs recorded on the same relocated item (refusing cross-source alias diffusion when `source_id` is omitted)."
  def url_aliases(profile_id, url, source_id \\ nil)

  def url_aliases(profile_id, url, source_id)
      when is_binary(profile_id) and is_binary(url) and url != "" do
    case url_alias_scope(profile_id, url, source_id) do
      {:ok, urls, _matched_source_id} -> urls
      :ambiguous -> [url]
    end
  end

  def url_aliases(_profile_id, url, _source_id) when is_binary(url) and url != "", do: [url]
  def url_aliases(_profile_id, _url, _source_id), do: []

  @doc false
  def url_alias_scope(profile_id, url, source_id \\ nil)
      when is_binary(profile_id) and is_binary(url) and url != "" do
    scoped? = is_binary(source_id) and source_id != ""

    query =
      from(i in MemberSourceItem,
        where:
          i.profile_id == ^profile_id and
            (i.url == ^url or
               fragment(
                 "coalesce(?->'_prior_urls', '[]'::jsonb) @> jsonb_build_array(?::text)",
                 i.provider_ids,
                 ^url
               )),
        select: {i.source_id, i.url, fragment("?->'_prior_urls'", i.provider_ids)}
      )

    query =
      if scoped?,
        do: from(i in query, where: i.source_id == ^source_id),
        else: query

    rows = Repo.all(query)
    distinct_sources = rows |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    if not scoped? and length(distinct_sources) > 1 do
      :ambiguous
    else
      urls =
        rows
        |> Enum.flat_map(fn {_sid, row_url, prior} -> [row_url | List.wrap(prior)] end)
        |> Enum.filter(&(is_binary(&1) and &1 != ""))
        |> then(&([url | &1] |> Enum.uniq() |> Enum.take(16)))

      matched_source_id = if length(distinct_sources) == 1, do: hd(distinct_sources), else: nil
      {:ok, urls, matched_source_id}
    end
  end

  @doc "Records the provider trigger that signals changes of one source."
  def put_trigger(%MemberSourceState{id: id}, trigger_id) when is_binary(trigger_id) do
    from(s in MemberSourceState, where: s.id == ^id)
    |> Repo.update_all(set: [trigger_id: trigger_id])

    :ok
  end

  @doc """
  The pooled sources that a provider trigger event names: the trigger, its
  connected account as the source, and the Salix group of the workspace.
  """
  def triggered(trigger_id, source_id, group_id) do
    from(s in MemberSourceState,
      join: p in RecommendationProfile,
      on: p.id == s.profile_id,
      join: w in Workspace,
      on: w.id == p.workspace_id,
      where:
        s.trigger_id == ^trigger_id and s.source_id == ^source_id and
          w.salix_group_id == ^group_id,
      select: %{profile_id: s.profile_id, source_id: s.source_id, attempted_at: s.attempted_at}
    )
    |> Repo.all()
  end

  @doc "Distinct Composio trigger IDs recorded on one member's pooled source state."
  def source_trigger_ids(workspace_id, user_id, source_id)
      when is_binary(workspace_id) and is_binary(user_id) and is_binary(source_id) do
    from(s in MemberSourceState,
      join: p in RecommendationProfile,
      on: p.id == s.profile_id,
      where:
        p.workspace_id == ^workspace_id and p.user_id == ^user_id and
          s.source_id == ^source_id and not is_nil(s.trigger_id),
      distinct: true,
      select: s.trigger_id
    )
    |> Repo.all()
  end

  def source_trigger_ids(_workspace_id, _user_id, _source_id), do: []

  @doc "Whether any pooled source state in `workspace_id` still references `trigger_id`."
  def trigger_referenced?(workspace_id, trigger_id)
      when is_binary(workspace_id) and is_binary(trigger_id) and trigger_id != "" do
    Repo.exists?(
      from(s in MemberSourceState,
        join: p in RecommendationProfile,
        on: p.id == s.profile_id,
        where: p.workspace_id == ^workspace_id and s.trigger_id == ^trigger_id
      )
    )
  end

  def trigger_referenced?(_workspace_id, _trigger_id), do: false

  defp record_source(
         profile_id,
         source_id,
         items,
         baseline,
         prev_lane_baselines,
         merged_answered,
         truncated?,
         now,
         opts
       ) do
    incremental? = Keyword.get(opts, :incremental?, false) == true
    prev_keys = Keyword.get(opts, :prev_keys, [])
    removed_thread_ids = Keyword.get(opts, :removed_thread_ids, [])
    removed_message_ids = Keyword.get(opts, :removed_message_ids, [])
    items = items |> Enum.map(&bounded/1) |> Enum.uniq_by(& &1.item_key)
    keys = Enum.map(items, & &1.item_key)
    keys_set = MapSet.new(keys)
    now_ms = DateTime.to_unix(now, :millisecond)

    existing =
      from(i in MemberSourceItem,
        where: i.profile_id == ^profile_id and i.source_id == ^source_id and i.item_key in ^keys,
        select: {i.item_key, i}
      )
      |> Repo.all()
      |> Map.new()

    {fresh, known} = Enum.split_with(items, &(not Map.has_key?(existing, &1.item_key)))

    {rebased, current_version} =
      Enum.split_with(known, fn item ->
        old = existing[item.item_key]

        not String.starts_with?(old.fingerprint, @fingerprint_version) or
          slack_fingerprint_rebase?(item, old) or
          lark_provider_id_rebase?(item, old) or
          relationship_only_change?(item, old.fingerprint, old.relationship) or
          answered_due_drift?(
            item,
            baseline,
            old.fingerprint,
            old.facts,
            old.relationship,
            old.provider_ids,
            old.attention,
            merged_answered
          )
      end)

    {changed, unchanged} =
      Enum.split_with(current_version, &(existing[&1.item_key].fingerprint != &1.fingerprint))

    legacy_budget_cutoff = DateTime.add(now, -@legacy_budget_deferred_max_age_s, :second)

    fresh_key_counts =
      if baseline,
        do: %{},
        else:
          fresh
          |> Enum.map(&mail_identity_of/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.frequencies()

    locked_priors =
      if baseline,
        do: %{},
        else: lock_matching_mail_priors(profile_id, source_id, fresh, fresh_key_counts)

    {fresh_rows, relocations, new_count} =
      Enum.reduce(fresh, {[], [], 0}, fn item, {rows, relocs, count} ->
        case fresh_action(
               item,
               baseline,
               prev_lane_baselines,
               merged_answered,
               locked_priors,
               fresh_key_counts,
               keys_set,
               legacy_budget_cutoff,
               now,
               now_ms
             ) do
          {:insert, item_baseline, attention, count_as_new?} ->
            row =
              Map.merge(item, %{
                id: SystemsRuntime.Proc.uuid(),
                profile_id: profile_id,
                source_id: source_id,
                baseline: item_baseline,
                attention: attention,
                first_seen_at: now,
                last_seen_at: now,
                changed_at: now
              })

            {[row | rows], relocs, count + if(count_as_new?, do: 1, else: 0)}

          {:relocate, prior_id, updates, count_as_new?} ->
            {rows, [{prior_id, updates} | relocs], count + if(count_as_new?, do: 1, else: 0)}
        end
      end)

    fresh_rows = Enum.reverse(fresh_rows)
    if fresh_rows != [], do: Repo.insert_all(MemberSourceItem, fresh_rows)

    for {prior_id, updates} <- Enum.reverse(relocations) do
      from(i in MemberSourceItem, where: i.id == ^prior_id)
      |> Repo.update_all(set: updates)
    end

    # One-time version rebase, Slack neighbor-only fingerprint migration, and
    # trusted mail relationship-only refresh: refresh stored content and
    # fingerprint without disturbing `baseline`, `attention` or `changed_at`,
    # recording the prior fingerprint in `_prior_fps` so in-flight settlements
    # and rolling-deploy crash recovery remain aligned.
    for item <- rebased do
      old = existing[item.item_key]

      kept_pids =
        merge_preserved_provider_ids(
          item.provider_ids,
          old.provider_ids,
          ~w(_prior_urls _prior_fps)
        )
        |> then(fn pids ->
          if is_binary(old.fingerprint) and old.fingerprint != item.fingerprint do
            next_fps =
              merge_prior_list(
                pids,
                "_prior_fps",
                old.fingerprint,
                item.fingerprint,
                @max_prior_fps
              )

            maybe_put_list(pids, "_prior_fps", next_fps)
          else
            pids
          end
        end)

      from(i in MemberSourceItem, where: i.id == ^old.id)
      |> Repo.update_all(
        set:
          Enum.to_list(Map.take(%{item | provider_ids: kept_pids}, [:quote | @content])) ++
            [last_seen_at: now]
      )
    end

    # Changed source text is new evidence: the item returns to every consumer,
    # unless this recording is a baseline.
    for item <- changed do
      old = existing[item.item_key]

      kept_pids =
        merge_preserved_provider_ids(item.provider_ids, old.provider_ids, ~w(_prior_urls))

      from(i in MemberSourceItem, where: i.id == ^old.id)
      |> Repo.update_all(
        set:
          Enum.to_list(Map.take(%{item | provider_ids: kept_pids}, [:quote | @content])) ++
            [baseline: baseline, attention: nil, changed_at: now, last_seen_at: now]
      )
    end

    # The quote is display text, not evidence, and non-versioned fields
    # (calendar prep facts, Slack display names, Slack search_neighbors
    # `next`/`next_2`) are excluded from the fingerprint so refreshes do not
    # re-screen settled rows. Refresh changed quote/facts/context in place
    # while keeping version, outcomes, and queue order.
    for item <- unchanged,
        old = existing[item.item_key],
        updates =
          if(old.quote != item.quote, do: [quote: item.quote], else: []) ++
            if(old.facts != item.facts, do: [facts: item.facts], else: []) ++
            if(old.context != item.context, do: [context: item.context], else: []),
        updates != [] do
      from(i in MemberSourceItem, where: i.id == ^old.id)
      |> Repo.update_all(set: updates)
    end

    visible_keys = for item <- items, not item_answered?(item, merged_answered), do: item.item_key

    {final_keys, removed_keys} =
      if incremental? do
        merge_incremental_keys(
          profile_id,
          source_id,
          prev_keys,
          items,
          visible_keys,
          removed_thread_ids,
          removed_message_ids
        )
      else
        {visible_keys, []}
      end

    effective_keys = if incremental?, do: final_keys, else: keys

    close_answered_threads(profile_id, source_id, merged_answered, now_ms)

    stale = DateTime.add(now, -@touch_after_s, :second)
    unchanged_ids = Enum.map(unchanged, &existing[&1.item_key].id)

    from(i in MemberSourceItem, where: i.id in ^unchanged_ids and i.last_seen_at < ^stale)
    |> Repo.update_all(set: [last_seen_at: now])

    # A complete mailbox read withdraws a quiet action, mail once held, waiting on silence,
    # or still unjudged/in-flight, also for later truncated reads, while
    # preserving any independent due_at. Ordinary retry rows without a
    # waiting_anchor keep their retry recovery semantics but record
    # `waiting_withdrawn: true` so a late transition to `waiting` cannot
    # schedule a silence `next_at` or revive on later truncated reads.
    if not truncated? do
      cond do
        incremental? and removed_keys != [] ->
          withdraw_mailbox_items(profile_id, source_id, {:in, removed_keys})

        not incremental? ->
          withdraw_mailbox_items(profile_id, source_id, {:not_in, keys})

        true ->
          :ok
      end
    end

    from(i in MemberSourceItem,
      where:
        i.profile_id == ^profile_id and i.source_id == ^source_id and i.item_key in ^visible_keys and
          (quiet_withdrawn?(i.attention) or
             fragment("coalesce(?->>'waiting_withdrawn', 'false') = 'true'", i.attention)),
      update: [
        set: [attention: fragment("? - 'quiet_hold_until' - 'waiting_withdrawn'", i.attention)]
      ]
    )
    |> Repo.update_all([])

    retry_cutoff = DateTime.add(now, -@off_window_retry_s, :second)
    waiting_overdue_floor = now_ms - @off_window_deferred_s * 1_000

    # The cap keeps first what can still wait for a consumer (`pending_items/1`):
    # a retry still in this page or in its recovery window, a deferred or
    # waiting matter that a recheck or its due time can wake (excluding expired
    # legacy budget deferrals without a `due_at` and withdrawn/expired silence
    # checks), and a quiet matter with a due time. Unjudged arrivals come next,
    # then settled history.
    keep =
      from(i in MemberSourceItem,
        where: i.profile_id == ^profile_id and i.source_id == ^source_id,
        order_by: [
          desc:
            fragment(
              """
              CASE
                WHEN NOT ? AND (
                  (coalesce(?->>'outcome', '') = 'retry'
                    AND coalesce(?, 0) < ?
                    AND (? = ANY(?)
                      OR (coalesce(?, 0) < ?
                        AND (? >= ? OR ? OR ? >= ?)
                        AND NOT ?
                        AND (? NOT IN ('gmail', 'outlook') OR ?))))
                  OR (coalesce(?->>'outcome', '') = 'waiting'
                    AND (?->>'due_at' IS NOT NULL
                      OR (?->>'next_at' IS NOT NULL AND NOT ? AND ? >= ?)))
                  OR (coalesce(?->>'outcome', '') = 'deferred'
                    AND (?->>'due_at' IS NOT NULL
                      OR (?->>'next_at' IS NOT NULL AND NOT ?
                        AND NOT (coalesce(?->>'reason', '') = ANY(?) AND ? < ?))))
                  OR (coalesce(?->>'outcome', '') = 'quiet' AND ?->>'due_at' IS NOT NULL)
                ) THEN 2
                WHEN NOT ? AND (? IS NULL OR ?->>'outcome' IS NULL) THEN 1
                ELSE 0
              END
              """,
              i.baseline,
              i.attention,
              json_int(i.attention, "attempts"),
              ^@judge_attempts,
              i.item_key,
              type(^effective_keys, {:array, :string}),
              json_int(i.attention, "failures"),
              ^@off_window_retry_failures,
              i.changed_at,
              ^retry_cutoff,
              quiet_held?(i.attention, ^now_ms),
              json_int(i.attention, "waiting_anchor"),
              ^waiting_overdue_floor,
              quiet_withdrawn?(i.attention),
              i.toolkit,
              ^truncated?,
              i.attention,
              i.attention,
              i.attention,
              quiet_withdrawn?(i.attention),
              json_int(i.attention, "next_at"),
              ^waiting_overdue_floor,
              i.attention,
              i.attention,
              i.attention,
              quiet_withdrawn?(i.attention),
              i.attention,
              type(^@legacy_budget_defer_reasons, {:array, :string}),
              i.changed_at,
              ^legacy_budget_cutoff,
              i.attention,
              i.attention,
              i.baseline,
              i.attention,
              i.attention
            ),
          desc: fragment("? = ANY(?)", i.item_key, type(^effective_keys, {:array, :string})),
          desc: i.last_seen_at,
          desc: i.id
        ],
        limit: @per_source_limit,
        select: i.id
      )

    from(i in MemberSourceItem,
      where:
        i.profile_id == ^profile_id and i.source_id == ^source_id and
          i.id not in subquery(keep)
    )
    |> Repo.delete_all()

    changed_count = Enum.count(changed, &(not item_answered?(&1, merged_answered)))
    %{new: new_count, changed: changed_count, keys: final_keys}
  end

  defp merge_incremental_keys(
         profile_id,
         source_id,
         prev_keys,
         items,
         visible_keys,
         removed_thread_ids,
         removed_message_ids
       ) do
    visible_set = MapSet.new(visible_keys)
    removed_thread_set = MapSet.new(removed_thread_ids)
    removed_message_set = MapSet.new(removed_message_ids)

    updated_thread_set =
      items
      |> Enum.flat_map(fn item ->
        case get_in(item.provider_ids || %{}, ["threadId"]) do
          tid when is_binary(tid) and tid != "" -> [tid]
          _ -> []
        end
      end)
      |> MapSet.new()

    prev_ids =
      if prev_keys == [] or
           (MapSet.size(removed_thread_set) == 0 and
              MapSet.size(removed_message_set) == 0 and
              MapSet.size(updated_thread_set) == 0) do
        %{}
      else
        from(i in MemberSourceItem,
          where:
            i.profile_id == ^profile_id and i.source_id == ^source_id and
              i.item_key in ^prev_keys,
          select:
            {i.item_key, fragment("?->>'threadId'", i.provider_ids),
             fragment("?->>'messageId'", i.provider_ids)}
        )
        |> Repo.all()
        |> Map.new(fn {k, tid, mid} -> {k, {tid, mid}} end)
      end

    removed_keys =
      Enum.filter(prev_keys, fn key ->
        if MapSet.member?(visible_set, key) do
          false
        else
          case Map.get(prev_ids, key) do
            {tid, mid} ->
              (is_binary(tid) and
                 (MapSet.member?(removed_thread_set, tid) or
                    MapSet.member?(updated_thread_set, tid))) or
                (is_binary(mid) and MapSet.member?(removed_message_set, mid))

            nil ->
              false
          end
        end
      end)

    removed_set = MapSet.new(removed_keys)
    surviving_prev = Enum.reject(prev_keys, &MapSet.member?(removed_set, &1))
    {Enum.uniq(visible_keys ++ surviving_prev), removed_keys}
  end

  defp withdraw_mailbox_items(profile_id, source_id, key_filter) do
    base =
      from(i in MemberSourceItem,
        where:
          i.profile_id == ^profile_id and i.source_id == ^source_id and
            i.toolkit in ["gmail", "outlook"]
      )

    scoped =
      case key_filter do
        {:in, target_keys} -> from(i in base, where: i.item_key in ^target_keys)
        {:not_in, kept_keys} -> from(i in base, where: i.item_key not in ^kept_keys)
      end

    from(i in scoped,
      where:
        is_nil(i.attention) or
          fragment("?->>'outcome' IS NULL", i.attention) or
          fragment("coalesce(?, 0) > 0", quiet_hold(i.attention)) or
          (fragment(
             "? @> ?",
             i.attention,
             ^%{"outcome" => "quiet", "decision" => "briefing", "role" => "act"}
           ) and
             not quiet_withdrawn?(i.attention)) or
          (fragment("?->>'outcome'", i.attention) == "waiting" and
             not is_nil(json_int(i.attention, "next_at"))) or
          (fragment("?->>'outcome'", i.attention) == "retry" and
             not is_nil(json_int(i.attention, "waiting_anchor"))),
      update: [
        set: [
          attention:
            fragment(
              "coalesce(?, '{}'::jsonb) || '{\"quiet_hold_until\":0}'::jsonb",
              i.attention
            )
        ]
      ]
    )
    |> Repo.update_all([])

    from(i in scoped,
      where:
        fragment("?->>'outcome'", i.attention) == "retry" and
          is_nil(json_int(i.attention, "waiting_anchor")),
      update: [
        set: [
          attention:
            fragment(
              "coalesce(?, '{}'::jsonb) || '{\"waiting_withdrawn\":true}'::jsonb",
              i.attention
            )
        ]
      ]
    )
    |> Repo.update_all([])

    :ok
  end

  defp normalize_thread_ids(ids) when is_list(ids) do
    ids
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp normalize_thread_ids(_ids), do: []

  defp item_lane("outlook", "in_your_mail_folder"), do: "outlook_folders"
  defp item_lane("outlook", "replied_in_your_thread"), do: "outlook_sent_replies"
  defp item_lane("gmail", "replied_in_your_thread"), do: "gmail_sent_replies"
  defp item_lane(_toolkit, _relationship), do: nil

  defp normalize_reported_lanes(lanes) do
    lanes
    |> List.wrap()
    |> Enum.filter(&MapSet.member?(@known_expanded_lanes, &1))
    |> Enum.uniq()
  end

  defp parse_lane_baselines(map) when is_map(map) do
    Enum.reduce(map, %{}, fn {lane, value}, acc ->
      with true <- MapSet.member?(@known_expanded_lanes, lane),
           {:ok, dt} <- parse_utc_datetime(value) do
        Map.put(acc, lane, dt)
      else
        _ -> acc
      end
    end)
  end

  defp parse_lane_baselines(_other), do: %{}

  defp merge_lane_baselines(prev_baselines, reported_lanes, now) do
    base = Map.new(prev_baselines, fn {lane, dt} -> {lane, DateTime.to_iso8601(dt)} end)
    now_iso = DateTime.to_iso8601(now)

    Enum.reduce(reported_lanes, base, fn lane, acc ->
      Map.put_new(acc, lane, now_iso)
    end)
  end

  defp parse_read_at(ms, now) when is_integer(ms) do
    dt = DateTime.from_unix!(ms, :millisecond)
    read_at = if DateTime.compare(dt, now) == :gt, do: now, else: dt
    {DateTime.to_unix(read_at, :millisecond), read_at}
  end

  defp parse_read_at(_other, now), do: {nil, now}

  defp stale_read?(%MemberSourceState{bound: bound}, ms) when is_integer(ms) do
    case bound_watermark_ms(bound) do
      prev_ms when is_integer(prev_ms) -> ms < prev_ms
      nil -> false
    end
  end

  defp stale_read?(_state, _ms), do: false

  defp bound_watermark_ms(%{} = bound) do
    [bound["collectedAt"], bound["attemptedReadAt"]]
    |> Enum.filter(&is_integer/1)
    |> case do
      [] -> nil
      list -> Enum.max(list)
    end
  end

  defp bound_watermark_ms(_other), do: nil

  defp build_next_bound(
         incoming_bound,
         prev_bound,
         read_at_ms,
         merged_answered,
         incoming_sync_cursor,
         incremental?
       ) do
    prev = if is_map(prev_bound), do: prev_bound, else: %{}
    prev_collected = if is_integer(prev["collectedAt"]), do: prev["collectedAt"]
    prev_attempted = if is_integer(prev["attemptedReadAt"]), do: prev["attemptedReadAt"]
    collected = read_at_ms || prev_collected

    next_cursor =
      merge_sync_cursor(
        valid_sync_cursor(prev["syncCursor"]),
        valid_sync_cursor(incoming_sync_cursor),
        incremental?
      )

    has_meta? =
      is_integer(collected) or is_integer(prev_attempted) or map_size(merged_answered) > 0 or
        not is_nil(next_cursor)

    if is_nil(incoming_bound) and not has_meta? do
      nil
    else
      base = if is_map(incoming_bound), do: incoming_bound, else: %{}

      base
      |> then(
        &if(incremental? and prev["truncated"] == true and &1["truncated"] != true,
          do: Map.put(&1, "truncated", true),
          else: &1
        )
      )
      |> then(&if(is_integer(collected), do: Map.put(&1, "collectedAt", collected), else: &1))
      |> then(
        &if(is_integer(prev_attempted),
          do: Map.put(&1, "attemptedReadAt", prev_attempted),
          else: &1
        )
      )
      |> then(
        &if(map_size(merged_answered) > 0,
          do: Map.put(&1, "answeredThreads", merged_answered),
          else: Map.delete(&1, "answeredThreads")
        )
      )
      |> then(
        &if(not is_nil(next_cursor),
          do: Map.put(&1, "syncCursor", next_cursor),
          else: Map.delete(&1, "syncCursor")
        )
      )
    end
  end

  defp valid_sync_cursor(%{
         "gmailHistoryId" => hid,
         "mailbox" => mailbox,
         "fullSyncAt" => full_sync_at
       })
       when is_binary(hid) and is_binary(mailbox) and mailbox != "" and
              is_integer(full_sync_at) and full_sync_at > 0 do
    if Regex.match?(~r/\A\d+\z/, hid) do
      %{
        "gmailHistoryId" => hid,
        "mailbox" => mailbox,
        "fullSyncAt" => full_sync_at
      }
    else
      nil
    end
  end

  defp valid_sync_cursor(%{
         "outlookDeltaLink" => link,
         "userId" => user_id,
         "fullSyncAt" => full_sync_at
       })
       when is_binary(link) and is_binary(user_id) and user_id != "" and
              is_integer(full_sync_at) and full_sync_at > 0 do
    if valid_outlook_delta_url?(link) do
      %{
        "outlookDeltaLink" => link,
        "userId" => user_id,
        "fullSyncAt" => full_sync_at
      }
    else
      nil
    end
  end

  defp valid_sync_cursor(_other), do: nil

  defp valid_outlook_delta_url?(url) when is_binary(url) do
    byte_size(url) > 0 and byte_size(url) <= 4_096 and
      not Regex.match?(~r/[\s\x00-\x1F\x7F]/u, url) and
      not String.contains?(url, "\\") and
      case URI.parse(url) do
        %URI{
          scheme: "https",
          host: "graph.microsoft.com",
          userinfo: nil,
          port: port,
          path: path,
          fragment: nil
        }
        when port in [nil, 443] and is_binary(path) ->
          String.starts_with?(path, "/v1.0/") and
            String.ends_with?(path, "/messages/delta") and
            not String.contains?(path, "..") and
            not String.contains?(String.downcase(path), "%2e") and
            not String.contains?(String.downcase(path), "%5c")

        _ ->
          false
      end
  end

  defp merge_sync_cursor(prev_cursor, nil, true), do: prev_cursor
  defp merge_sync_cursor(_prev_cursor, nil, false), do: nil

  defp merge_sync_cursor(
         %{"gmailHistoryId" => prev_hid, "mailbox" => prev_mailbox},
         %{"gmailHistoryId" => new_hid, "mailbox" => new_mailbox} = new_cursor,
         true
       ) do
    if String.downcase(prev_mailbox) == String.downcase(new_mailbox) do
      hid =
        if String.to_integer(new_hid) >= String.to_integer(prev_hid),
          do: new_hid,
          else: prev_hid

      %{new_cursor | "gmailHistoryId" => hid}
    else
      new_cursor
    end
  end

  defp merge_sync_cursor(
         %{"outlookDeltaLink" => _, "userId" => prev_uid, "fullSyncAt" => prev_full_sync_at},
         %{"outlookDeltaLink" => _, "userId" => new_uid} = new_cursor,
         true
       ) do
    if prev_uid == new_uid do
      %{new_cursor | "fullSyncAt" => prev_full_sync_at}
    else
      new_cursor
    end
  end

  defp merge_sync_cursor(_prev_cursor, new_cursor, _incremental?), do: new_cursor

  defp put_attempted_watermark(prev_bound, read_at_ms) when is_integer(read_at_ms) do
    prev = if is_map(prev_bound), do: prev_bound, else: %{}
    prev_attempted = if is_integer(prev["attemptedReadAt"]), do: prev["attemptedReadAt"]
    next_attempted = if prev_attempted, do: max(prev_attempted, read_at_ms), else: read_at_ms
    Map.put(prev, "attemptedReadAt", next_attempted)
  end

  defp put_attempted_watermark(_prev_bound, _read_at_ms), do: nil

  defp parse_answered_threads(%{"answeredThreads" => %{} = map}) do
    Enum.reduce(map, %{}, fn
      {k, v}, acc when is_binary(k) and k != "" and is_integer(v) -> Map.put(acc, k, v)
      _, acc -> acc
    end)
  end

  defp parse_answered_threads(_bound), do: %{}

  defp merge_answered_threads(prev, incoming, active_hashes) when is_map(incoming) do
    hashed =
      Enum.reduce(incoming, %{}, fn
        {tid, us}, acc when is_binary(tid) and tid != "" and is_integer(us) ->
          Map.update(acc, thread_hash(tid), us, &max(&1, us))

        _, acc ->
          acc
      end)

    Map.merge(prev, hashed, fn _k, a, b -> max(a, b) end)
    |> Enum.sort_by(fn {k, us} ->
      {if(MapSet.member?(active_hashes, k), do: 0, else: 1), -us, k}
    end)
    |> Enum.take(@max_answered_threads)
    |> Map.new()
  end

  defp merge_answered_threads(prev, _incoming, _active_hashes), do: prev

  defp thread_hash(thread_id),
    do: :crypto.hash(:sha256, thread_id) |> Base.url_encode64(padding: false)

  defp item_answered?(item, merged_answered) when map_size(merged_answered) == 0 do
    _ = item
    false
  end

  defp item_answered?(item, merged_answered) do
    pids = if is_map(item.provider_ids), do: item.provider_ids, else: %{}
    facts = if is_map(item.facts), do: item.facts, else: %{}

    with true <- item.toolkit in ~w(gmail outlook),
         tid when is_binary(tid) and tid != "" <- pids["threadId"],
         {:ok, sent_us} <- Map.fetch(merged_answered, thread_hash(tid)),
         {:ok, dt} <- parse_utc_datetime(facts["messageTimestamp"]) do
      DateTime.to_unix(dt, :microsecond) <= sent_us
    else
      _ -> false
    end
  end

  defp close_answered_threads(_profile_id, _source_id, merged_answered, _now_ms)
       when map_size(merged_answered) == 0,
       do: :ok

  defp close_answered_threads(profile_id, source_id, merged_answered, now_ms) do
    candidate_ids =
      from(i in MemberSourceItem,
        where:
          i.profile_id == ^profile_id and i.source_id == ^source_id and
            i.toolkit in ["gmail", "outlook"] and
            fragment("?->>'threadId' IS NOT NULL", i.provider_ids) and
            (is_nil(i.attention) or
               fragment("?->>'outcome' IS NULL", i.attention) or
               fragment("?->>'outcome' != ALL(?)", i.attention, ^@terminal_outcomes) or
               fragment(
                 "?->>'due_at' IS NOT NULL OR ?->>'next_at' IS NOT NULL OR ?->>'prep_deferred_until' IS NOT NULL",
                 i.attention,
                 i.attention,
                 i.attention
               )),
        select: {
          i.id,
          fragment("?->>'threadId'", i.provider_ids),
          fragment("?->>'messageTimestamp'", i.facts)
        }
      )
      |> Repo.all()
      |> Enum.flat_map(fn {id, tid, ts} ->
        with true <- is_binary(tid) and tid != "",
             {:ok, sent_us} <- Map.fetch(merged_answered, thread_hash(tid)),
             {:ok, dt} <- parse_utc_datetime(ts),
             true <- DateTime.to_unix(dt, :microsecond) <= sent_us do
          [id]
        else
          _ -> []
        end
      end)

    if candidate_ids != [] do
      from(i in MemberSourceItem,
        where: i.id in ^candidate_ids,
        order_by: [asc: i.id],
        lock: "FOR UPDATE"
      )
      |> Repo.all()
      |> Enum.each(fn row ->
        att = if is_map(row.attention), do: row.attention, else: %{}
        outcome = att["outcome"]

        cond do
          outcome in @terminal_outcomes ->
            if Enum.any?(~w(due_at next_at prep_deferred_until), &Map.has_key?(att, &1)) do
              from(i in MemberSourceItem, where: i.id == ^row.id)
              |> Repo.update_all(set: [attention: strip_schedule(att)])
            end

          outcome in ~w(deferred waiting quiet) and is_integer(att["due_at"]) ->
            # Keep independent `due_at` deadline reminders per DOMAIN_CONCEPTS.md:3823;
            # only withdraw ordinary `next_at` / `prep_deferred_until` deferrals.
            hold = if (att["quiet_hold_until"] || 0) > 0, do: ["quiet_hold_until"], else: []
            next_att = Map.drop(att, ~w(next_at prep_deferred_until) ++ hold)

            if next_att != att do
              from(i in MemberSourceItem, where: i.id == ^row.id)
              |> Repo.update_all(set: [attention: next_att])
            end

          true ->
            next_att =
              att
              |> Map.drop(~w(due_at next_at prep_deferred_until))
              |> Map.merge(%{"outcome" => "resolved", "reason" => "replied", "at" => now_ms})

            from(i in MemberSourceItem, where: i.id == ^row.id)
            |> Repo.update_all(set: [attention: next_att])
        end
      end)
    end

    :ok
  end

  defp fresh_action(
         _item,
         true,
         _prev_lane_baselines,
         _merged_answered,
         _locked_priors,
         _fresh_key_counts,
         _keys_set,
         _legacy_budget_cutoff,
         _now,
         _now_ms
       ),
       do: {:insert, true, nil, false}

  defp fresh_action(
         item,
         false,
         prev_lane_baselines,
         merged_answered,
         locked_priors,
         fresh_key_counts,
         keys_set,
         legacy_budget_cutoff,
         now,
         now_ms
       ) do
    answered? = item_answered?(item, merged_answered)
    id_key = mail_identity_of(item)

    prior =
      case id_key do
        nil ->
          nil

        key ->
          if Map.get(fresh_key_counts, key, 0) > 1 do
            nil
          else
            case Map.get(locked_priors, key) do
              %MemberSourceItem{} = row ->
                if mail_identity_of(row) == key, do: row, else: nil

              _ ->
                nil
            end
          end
      end

    case prior do
      nil ->
        insert_fresh(item, prev_lane_baselines, answered?, now_ms)

      %MemberSourceItem{} = prior ->
        trust_upgrade? =
          prior.relationship == "in_your_junk_folder" and
            item.relationship != "in_your_junk_folder"

        in_current? = MapSet.member?(keys_set, prior.item_key)

        cond do
          in_current? and trust_upgrade? ->
            {:insert, false, nil, not answered?}

          in_current? and item.toolkit == "outlook" ->
            # Distinct Outlook item_keys present in the same snapshot are two
            # concurrent messages, not a moved copy.
            insert_fresh(item, prev_lane_baselines, answered?, now_ms)

          in_current? ->
            {:insert, true, nil, false}

          true ->
            # Confirmed move (`prior.item_key` left `current_keys`): relocate the
            # locked row in place so one email stays one row across Notebook,
            # `clear_due_by_url`, Routine dismissals, settlements, and A->B->A
            # round-trips.
            next_urls =
              if trust_upgrade?,
                do: [],
                else:
                  merge_prior_list(
                    prior.provider_ids,
                    "_prior_urls",
                    prior.url,
                    item.url,
                    @max_prior_urls
                  )

            next_fps =
              if trust_upgrade?,
                do: [],
                else:
                  merge_prior_list(
                    prior.provider_ids,
                    "_prior_fps",
                    prior.fingerprint,
                    item.fingerprint,
                    @max_prior_fps
                  )

            next_pids =
              (item.provider_ids || %{})
              |> maybe_put_list("_prior_urls", next_urls)
              |> maybe_put_list("_prior_fps", next_fps)

            base_updates =
              Enum.to_list(Map.take(%{item | provider_ids: next_pids}, [:quote | @content])) ++
                [item_key: item.item_key, last_seen_at: now]

            status = attention_status(prior.attention, prior.changed_at, legacy_budget_cutoff)

            cond do
              trust_upgrade? ->
                {:relocate, prior.id,
                 base_updates ++ [baseline: false, attention: nil, changed_at: now],
                 not answered?}

              not prior.baseline and status in [:unjudged, :retry] ->
                {:relocate, prior.id, base_updates, not answered?}

              not prior.baseline and status in [:scheduled, :quiet_due] ->
                {:relocate, prior.id, base_updates, false}

              status == :expired_legacy ->
                {:relocate, prior.id,
                 base_updates ++ [baseline: true, attention: strip_schedule(prior.attention)],
                 false}

              true ->
                {:relocate, prior.id,
                 base_updates ++ [attention: strip_schedule(prior.attention)], false}
            end
        end
    end
  end

  defp insert_fresh(_item, _prev_lane_baselines, true, now_ms) do
    {:insert, true, %{"outcome" => "resolved", "reason" => "replied", "at" => now_ms}, false}
  end

  defp insert_fresh(item, prev_lane_baselines, false, _now_ms) do
    bl = lane_baselined?(item, prev_lane_baselines)
    {:insert, bl, nil, not bl}
  end

  defp merge_prior_list(old_pids, key, old_val, new_val, limit) do
    prev = if is_map(old_pids), do: List.wrap(old_pids[key]), else: []

    [old_val | prev]
    |> Enum.filter(&(is_binary(&1) and &1 != "" and &1 != new_val))
    |> Enum.uniq()
    |> Enum.take(limit)
  end

  defp maybe_put_list(map, _key, []), do: map
  defp maybe_put_list(map, key, list), do: Map.put(map, key, list)

  defp merge_preserved_provider_ids(new_pids, old_pids, keys) do
    base = if is_map(new_pids), do: new_pids, else: %{}
    kept = if is_map(old_pids), do: Map.take(old_pids, keys), else: %{}
    Map.merge(base, kept)
  end

  defp lock_matching_mail_priors(profile_id, source_id, fresh, fresh_key_counts) do
    mail_toolkits =
      fresh
      |> Enum.map(& &1.toolkit)
      |> Enum.filter(&(&1 in ~w(gmail outlook)))
      |> Enum.uniq()

    wanted_keys =
      fresh_key_counts
      |> Enum.filter(fn {_k, count} -> count == 1 end)
      |> MapSet.new(&elem(&1, 0))

    if mail_toolkits == [] or MapSet.size(wanted_keys) == 0 do
      %{}
    else
      key_to_id =
        from(i in MemberSourceItem,
          where:
            i.profile_id == ^profile_id and i.source_id == ^source_id and
              i.toolkit in ^mail_toolkits,
          select: {
            i.id,
            i.toolkit,
            i.title,
            fragment("?->>'messageId'", i.provider_ids),
            fragment("?->>'threadId'", i.provider_ids),
            fragment("?->>'messageTimestamp'", i.facts),
            fragment("?->>'sender'", i.facts),
            fragment("?->>'text'", i.context)
          }
        )
        |> Repo.all()
        |> Enum.reduce(%{}, fn {id, toolkit, title, msg_id, thread_id, ts, sender, ctx_text},
                               acc ->
          case mail_identity_key(toolkit, msg_id, thread_id, ts, sender, title, ctx_text) do
            nil ->
              acc

            id_key ->
              if MapSet.member?(wanted_keys, id_key) do
                case Map.get(acc, id_key) do
                  nil -> Map.put(acc, id_key, id)
                  _existing -> Map.put(acc, id_key, :ambiguous)
                end
              else
                acc
              end
          end
        end)

      ids =
        key_to_id
        |> Map.values()
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()

      if ids == [] do
        %{}
      else
        locked_by_id =
          from(i in MemberSourceItem,
            where: i.id in ^ids,
            order_by: [asc: i.id],
            lock: "FOR UPDATE"
          )
          |> Repo.all()
          |> Map.new(&{&1.id, &1})

        Enum.reduce(key_to_id, %{}, fn
          {id_key, id}, acc when is_binary(id) ->
            case Map.get(locked_by_id, id) do
              %MemberSourceItem{} = row -> Map.put(acc, id_key, row)
              nil -> acc
            end

          _, acc ->
            acc
        end)
      end
    end
  end

  defp lane_baselined?(item, prev_lane_baselines) do
    case item_lane(item.toolkit, item.relationship) do
      nil ->
        false

      lane ->
        case Map.fetch(prev_lane_baselines, lane) do
          {:ok, since_dt} -> not item_occurred_at_or_after?(item, since_dt)
          :error -> true
        end
    end
  end

  defp item_occurred_at_or_after?(item, since_dt) do
    raw =
      case item.facts do
        %{} = facts -> facts["messageTimestamp"] || facts["occurredAt"]
        _ -> nil
      end

    case parse_utc_datetime(raw) do
      {:ok, dt} -> DateTime.compare(dt, since_dt) != :lt
      :error -> false
    end
  end

  defp mail_identity_of(item) do
    pids = if is_map(item.provider_ids), do: item.provider_ids, else: %{}
    facts = if is_map(item.facts), do: item.facts, else: %{}
    ctx = if is_map(item.context), do: item.context, else: %{}

    mail_identity_key(
      item.toolkit,
      pids["messageId"],
      pids["threadId"],
      facts["messageTimestamp"],
      facts["sender"],
      item.title,
      ctx["text"]
    )
  end

  defp mail_identity_key("gmail", msg_id, _thread_id, _ts, _sender, _title, _ctx_text)
       when is_binary(msg_id) and msg_id != "",
       do: {"gmail", msg_id}

  defp mail_identity_key("outlook", _msg_id, thread_id, ts, sender, title, ctx_text)
       when is_binary(thread_id) and thread_id != "" do
    norm_sender = norm_identity_text(sender)
    norm_title = norm_identity_text(title)
    norm_ctx = norm_identity_text(if is_binary(ctx_text), do: String.slice(ctx_text, 0, 160))

    with true <- norm_sender != "" or norm_title != "" or norm_ctx != "",
         {:ok, dt} <- parse_utc_datetime(ts) do
      {"outlook", thread_id, DateTime.to_unix(dt, :microsecond), norm_sender, norm_title,
       norm_ctx}
    else
      _ -> nil
    end
  end

  defp mail_identity_key(_toolkit, _msg_id, _thread_id, _ts, _sender, _title, _ctx_text), do: nil

  defp norm_identity_text(value) when is_binary(value),
    do: value |> String.trim() |> String.downcase()

  defp norm_identity_text(_value), do: ""

  defp attention_status(%{"outcome" => "retry"} = att, _changed_at, _cutoff) do
    attempts = att["attempts"] || 0
    if is_integer(attempts) and attempts < @judge_attempts, do: :retry, else: :terminal
  end

  defp attention_status(%{"outcome" => "deferred"} = att, changed_at, legacy_budget_cutoff) do
    cond do
      is_integer(att["due_at"]) ->
        :scheduled

      is_integer(att["next_at"]) ->
        expired_legacy? =
          att["reason"] in @legacy_budget_defer_reasons and
            match?(%DateTime{}, changed_at) and
            DateTime.compare(changed_at, legacy_budget_cutoff) == :lt

        if expired_legacy?, do: :expired_legacy, else: :scheduled

      true ->
        :terminal
    end
  end

  defp attention_status(%{"outcome" => "waiting"} = att, _changed_at, _cutoff) do
    if is_integer(att["next_at"]) or is_integer(att["due_at"]), do: :scheduled, else: :terminal
  end

  defp attention_status(%{"outcome" => "quiet"} = att, _changed_at, _cutoff) do
    if is_integer(att["due_at"]), do: :quiet_due, else: :terminal
  end

  defp attention_status(%{"outcome" => outcome}, _changed_at, _cutoff)
       when is_binary(outcome) and outcome != "",
       do: :terminal

  defp attention_status(_attention, _changed_at, _cutoff), do: :unjudged

  defp strip_schedule(%{} = attention) do
    cleaned = Map.drop(attention, ~w(due_at next_at prep_deferred_until quiet_hold_until))

    if map_size(cleaned) == 0, do: nil, else: cleaned
  end

  defp strip_schedule(_attention), do: nil

  defp answered_due_drift?(
         item,
         false,
         old_fp,
         old_facts,
         old_rel,
         old_pids,
         %{"outcome" => outcome, "due_at" => due_at},
         merged_answered
       )
       when outcome in ~w(deferred waiting quiet) and is_integer(due_at) do
    old_fp != item.fingerprint and
      not (old_rel == "in_your_junk_folder" and item.relationship != "in_your_junk_folder") and
      item_answered?(item, merged_answered) and
      same_mail_message_timestamp?(item, old_facts, old_pids)
  end

  defp answered_due_drift?(_, _, _, _, _, _, _, _), do: false

  defp same_mail_message_timestamp?(item, old_facts, old_pids) do
    new_pids = if is_map(item.provider_ids), do: item.provider_ids, else: %{}
    old_pids = if is_map(old_pids), do: old_pids, else: %{}
    new_facts = if is_map(item.facts), do: item.facts, else: %{}
    old_facts = if is_map(old_facts), do: old_facts, else: %{}

    with msg_id when is_binary(msg_id) and msg_id != "" <- new_pids["messageId"],
         ^msg_id <- old_pids["messageId"],
         tid when is_binary(tid) and tid != "" <- new_pids["threadId"],
         ^tid <- old_pids["threadId"],
         {:ok, new_dt} <- parse_utc_datetime(new_facts["messageTimestamp"]),
         {:ok, old_dt} <- parse_utc_datetime(old_facts["messageTimestamp"]) do
      DateTime.compare(new_dt, old_dt) == :eq
    else
      _ -> false
    end
  end

  defp relationship_only_change?(item, old_fp, old_rel) do
    item.toolkit in ~w(gmail outlook) and
      old_rel != item.relationship and
      old_fp != item.fingerprint and
      old_rel in @trusted_mail_rebasable_relations and
      item.relationship in @trusted_mail_rebasable_relations and
      compute_fingerprint(%{item | relationship: old_rel}) == old_fp
  end

  defp parse_utc_datetime(value) when is_binary(value) and value != "" do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> {:ok, DateTime.shift_zone!(dt, "Etc/UTC")}
      _ -> :error
    end
  end

  defp parse_utc_datetime(_value), do: :error

  # The pool stores excerpts. Collection normalizes items; these limits keep
  # every stored item bounded even if a source returns more.
  @doc false
  def bounded(item) do
    content = %{
      item_key: item["item_key"],
      toolkit: item["toolkit"],
      url: String.slice(item["url"] || "", 0, 2_048),
      app: String.slice(item["app"] || "", 0, 80),
      title: String.slice(item["title"] || "", 0, 200),
      excerpt: String.slice(item["excerpt"] || "", 0, 1_200),
      context: bound_context(item["context"], 1_600),
      prompt_context: String.slice(item["prompt_context"] || "", 0, 600),
      quote: bounded_quote(item["quote"]),
      relationship: item["relationship"],
      recipient: item["recipient"],
      facts: bound_facts(item["facts"], 1_000),
      provider_ids: bounded_map(item["provider_ids"], 1_200) || %{}
    }

    # Version the complete stored evidence, not the shortened prompt alone.
    # Dates, roles and surrounding context can change the required action.
    # The quote is display text outside the version; prep-only attendee facts
    # and Slack display channel names are excluded from the version so adding
    # or refreshing them does not force re-screening of settled rows.
    Map.put(content, :fingerprint, compute_fingerprint(content))
  end

  defp compute_fingerprint(content) do
    fp_content = fingerprint_content(content)
    version = Enum.map(@content -- [:fingerprint], &[&1, fp_content[&1]])
    digest = :crypto.hash(:sha256, Jason.encode!(version)) |> Base.encode16(case: :lower)
    # Keep within RecommendationContract's 64-character `sourceVersion` cap.
    @fingerprint_version <> binary_part(digest, 0, 61)
  end

  defp fingerprint_content(%{toolkit: toolkit} = content)
       when toolkit in ~w(googlecalendar outlook) do
    content
    |> Map.update(:facts, %{}, fn
      %{} = facts ->
        Map.drop(
          facts,
          ~w(attendeeCount attendeesSummary attendees meetingUrl meetingPlatform organizerSelf)
        )

      other ->
        other
    end)
    |> Map.update(:context, nil, fn
      %{} = ctx -> Map.drop(ctx, ~w(attendeeCount))
      other -> other
    end)
  end

  defp fingerprint_content(%{toolkit: "slack"} = content) do
    content
    |> Map.update(:facts, %{}, fn
      %{} = facts -> Map.drop(facts, ~w(channelName userNames channelNames botUserIds groupDm))
      other -> other
    end)
    |> Map.update(:context, nil, fn
      %{"scope" => "search_neighbors", "text" => text} when is_binary(text) ->
        stable_text =
          text
          |> String.split("\n")
          |> Enum.filter(
            &(String.starts_with?(&1, "sender: ") or
                String.starts_with?(&1, "previous_2: ") or
                String.starts_with?(&1, "previous: "))
          )
          |> Enum.sort()
          |> Enum.join("\n")

        if stable_text == "" do
          nil
        else
          %{"scope" => "search_neighbors", "text" => stable_text}
        end

      other ->
        other
    end)
  end

  defp fingerprint_content(%{toolkit: toolkit} = content) when toolkit in ~w(feishu lark) do
    Map.update(content, :facts, %{}, fn
      %{} = facts -> Map.drop(facts, ~w(channelName))
      other -> other
    end)
  end

  defp fingerprint_content(%{toolkit: "notion"} = content) do
    Map.update(content, :facts, %{}, fn
      %{} = facts -> Map.drop(facts, ~w(modifiedTime))
      other -> other
    end)
  end

  defp fingerprint_content(content), do: content

  defp slack_fingerprint_rebase?(
         %{toolkit: "slack"} = item,
         %MemberSourceItem{toolkit: "slack"} = old
       ) do
    if old.fingerprint != item.fingerprint do
      old_content =
        old
        |> Map.take(@content -- [:fingerprint])
        |> Map.update(:provider_ids, %{}, fn
          %{} = pids -> Map.drop(pids, ~w(_prior_urls _prior_fps))
          other -> other
        end)

      compute_fingerprint(old_content) == item.fingerprint
    else
      false
    end
  end

  defp slack_fingerprint_rebase?(_item, _old), do: false

  # One-time upgrade rebase when a Feishu/Lark item gains `messageId`/`threadId`
  # in `provider_ids` for the first time without any content change: preserves
  # `baseline`, `attention` (including future `next_at`), and `changed_at`.
  defp lark_provider_id_rebase?(
         %{toolkit: toolkit} = item,
         %MemberSourceItem{toolkit: toolkit} = old
       )
       when toolkit in ~w(feishu lark) do
    old_pids = if is_map(old.provider_ids), do: old.provider_ids, else: %{}
    new_pids = if is_map(item.provider_ids), do: item.provider_ids, else: %{}

    old_has_id? = map_size(Map.take(old_pids, ~w(messageId threadId))) > 0
    new_has_id? = map_size(Map.take(new_pids, ~w(messageId threadId))) > 0

    if not old_has_id? and new_has_id? and old.fingerprint != item.fingerprint do
      stripped = %{item | provider_ids: Map.drop(new_pids, ~w(messageId threadId))}
      compute_fingerprint(stripped) == old.fingerprint
    else
      false
    end
  end

  defp lark_provider_id_rebase?(_item, _old), do: false

  @envelope_fact_keys ~w(
    kind trust sender occurredAt messageTimestamp ts updated_at updatedAt
    modifiedTime start end channelName status isCancelled responseStatus
    identifier number dueDate priority groupDm attendeeCount allDay isAllDay
    eventType birthdayProperties eventDate eventEndDate momentKey interestTerm location supportingUrls
  )
  @droppable_fact_keys ~w(userNames channelNames botUserIds attendees attendeesSummary whyNow)

  # Truncate context per-field so structured metadata (`scope`, `attachments`,
  # `status`, `truncated`) never collapses into a sliced JSON blob.
  defp bound_context(value, limit) when is_map(value) do
    if byte_size(Jason.encode!(value)) <= limit do
      value
    else
      meta = Map.drop(value, ["text"]) |> Map.put("truncated", true)
      meta_bytes = byte_size(Jason.encode!(meta))
      text_budget = max(limit - meta_bytes - 32, 0)

      case value["text"] do
        text when is_binary(text) and text_budget > 0 ->
          Map.put(meta, "text", clip_utf8_bytes(text, text_budget))

        _ ->
          meta
      end
    end
  end

  defp bound_context(_value, _limit), do: nil

  # Truncate facts per-field so canonical envelope keys (`kind`, `trust`,
  # `sender`, `occurredAt`, provider timestamps) are never destroyed when
  # large lookup maps (`userNames`, `channelNames`) push facts past `limit`.
  defp bound_facts(value, limit) when is_map(value) do
    if byte_size(Jason.encode!(value)) <= limit do
      value
    else
      trimmed =
        Enum.reduce(@droppable_fact_keys, value, fn key, acc ->
          if byte_size(Jason.encode!(acc)) <= limit, do: acc, else: Map.delete(acc, key)
        end)

      if byte_size(Jason.encode!(trimmed)) <= limit do
        trimmed
      else
        trimmed
        |> Map.take(@envelope_fact_keys)
        |> Map.new(fn
          {k, v} when is_binary(v) -> {k, clip_utf8_bytes(v, 160)}
          {k, v} -> {k, v}
        end)
      end
    end
  end

  defp bound_facts(_value, _limit), do: %{}

  defp clip_utf8_bytes(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  defp clip_utf8_bytes(text, max_bytes) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({[], 0}, fn g, {acc, used} ->
      sz = byte_size(g)
      if used + sz > max_bytes, do: {:halt, {acc, used}}, else: {:cont, {[g | acc], used + sz}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp bounded_map(value, limit) when is_map(value) do
    if byte_size(Jason.encode!(value)) <= limit,
      do: value,
      else: %{"text" => value |> Jason.encode!() |> String.slice(0, limit), "truncated" => true}
  end

  defp bounded_map(_value, _limit), do: nil

  # Collection bounds a quote's lines. A larger quote is not stored.
  defp bounded_quote(quote) when is_map(quote) and map_size(quote) > 0,
    do: if(byte_size(Jason.encode!(quote)) <= 4_000, do: quote)

  defp bounded_quote(_quote), do: nil

  # An arrived or changed item without an outcome waits for consumers while
  # its source's latest successful collection still returns it and no later
  # attempt failed as a whole. A retryable, deferred, or due-woken item
  # from a rolling-window source or a truncated read keeps a bounded recovery
  # window after its key leaves the latest page; mail the member answered in a
  # non-truncated mailbox read stops waiting at once.
  defp pending_items(profile_id) do
    now = SystemsClock.system_time(:millisecond)
    due_overdue_floor = now - @off_window_due_overdue_ms
    waiting_overdue_floor = now - @off_window_deferred_s * 1_000

    legacy_budget_cutoff =
      DateTime.from_unix!(now - @legacy_budget_deferred_max_age_s * 1_000, :millisecond)

    from(i in MemberSourceItem,
      join: s in MemberSourceState,
      on: s.profile_id == i.profile_id and s.source_id == i.source_id,
      where:
        i.profile_id == ^profile_id and
          not i.baseline and
          not is_nil(s.collected_at) and
          (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
          (((is_nil(i.attention) or
               fragment("?->>'outcome' IS NULL", i.attention) or
               (fragment("?->>'outcome'", i.attention) == "retry" and
                  coalesce(json_int(i.attention, "attempts"), 0) < ^@judge_attempts) or
               (fragment("?->>'outcome'", i.attention) == "waiting" and
                  json_int(i.attention, "next_at") <= ^now) or
               (fragment("?->>'outcome'", i.attention) == "deferred" and
                  json_int(i.attention, "next_at") <= ^now and
                  not legacy_budget_expired?(i, legacy_budget_cutoff)) or
               (fragment("?->>'outcome'", i.attention) in ["deferred", "waiting", "quiet"] and
                  json_int(i.attention, "due_at") <= ^now)) and
              fragment("? = ANY(?)", i.item_key, s.current_keys)) or
             (fragment("?->>'outcome'", i.attention) in ["deferred", "waiting", "quiet"] and
                json_int(i.attention, "due_at") <= ^now and
                json_int(i.attention, "due_at") >= ^due_overdue_floor) or
             ((i.toolkit not in ["gmail", "outlook"] or
                 fragment("coalesce(?->>'truncated', '') = 'true'", s.bound)) and
                ((fragment("?->>'outcome'", i.attention) == "retry" and
                    coalesce(json_int(i.attention, "attempts"), 0) < ^@judge_attempts and
                    coalesce(json_int(i.attention, "failures"), 0) <
                      ^@off_window_retry_failures and
                    (off_window_waits?(i, s, @off_window_retry_s, now) or
                       (json_int(i.attention, "waiting_anchor") >= ^waiting_overdue_floor and
                          not quiet_withdrawn?(i.attention)))) or
                   (fragment("?->>'outcome'", i.attention) == "deferred" and
                      json_int(i.attention, "next_at") <= ^now and
                      off_window_waits?(i, s, @off_window_deferred_s, now) and
                      not legacy_budget_expired?(i, legacy_budget_cutoff)) or
                   (fragment("?->>'outcome'", i.attention) == "waiting" and
                      json_int(i.attention, "next_at") <= ^now and
                      json_int(i.attention, "next_at") >= ^waiting_overdue_floor and
                      not quiet_withdrawn?(i.attention)))))
    )
  end

  @doc """
  The deferred items of `source_ids` that `pending/2` still returns now or once
  their wake time comes: the conditions of `pending_items/1` for `deferred`,
  without the wake time. An item leaves when a check settles it, when its source
  withdraws it or when its recovery window ends. Rows carry only their
  identity: `id`, `item_key`, `source_id`, `url` and `provider_ids`.
  """
  def recoverable_deferred_items(
        profile_id,
        source_ids,
        now_ms \\ SystemsClock.system_time(:millisecond)
      )

  def recoverable_deferred_items(_profile_id, [], _now_ms), do: []

  def recoverable_deferred_items(profile_id, source_ids, now_ms)
      when is_binary(profile_id) and is_list(source_ids) and is_integer(now_ms) do
    due_overdue_floor = now_ms - @off_window_due_overdue_ms

    legacy_budget_cutoff =
      DateTime.from_unix!(now_ms - @legacy_budget_deferred_max_age_s * 1_000, :millisecond)

    from(i in MemberSourceItem,
      join: s in MemberSourceState,
      on: s.profile_id == i.profile_id and s.source_id == i.source_id,
      where:
        i.profile_id == ^profile_id and i.source_id in ^source_ids and
          not i.baseline and
          not is_nil(s.collected_at) and
          (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
          fragment("?->>'outcome'", i.attention) == "deferred" and
          ((fragment("? = ANY(?)", i.item_key, s.current_keys) and
              (not is_nil(json_int(i.attention, "due_at")) or
                 (not is_nil(json_int(i.attention, "next_at")) and
                    not legacy_budget_expired?(i, legacy_budget_cutoff)))) or
             json_int(i.attention, "due_at") >= ^due_overdue_floor or
             ((i.toolkit not in ["gmail", "outlook"] or
                 fragment("coalesce(?->>'truncated', '') = 'true'", s.bound)) and
                not is_nil(json_int(i.attention, "next_at")) and
                off_window_waits?(i, s, @off_window_deferred_s, now_ms) and
                not legacy_budget_expired?(i, legacy_budget_cutoff))),
      select: struct(i, [:id, :item_key, :source_id, :url, :provider_ids])
    )
    |> Repo.all()
  end

  @doc """
  Earliest upcoming wakeup time (Unix ms) in `(now_ms, now_ms + 24h]` for
  `profile_id` across deferred `next_at`, item `due_at`, and deferred
  `meeting_prep` (`prep_deferred_until` while still >= 5 minutes before meeting
  start), or `nil` when nothing needs a timed wakeup.
  """
  def next_wakeup_at(profile_id, now_ms \\ SystemsClock.system_time(:millisecond))
      when is_binary(profile_id) and is_integer(now_ms) do
    horizon_ms = now_ms + @wakeup_horizon_ms

    attention_wakes =
      from(i in MemberSourceItem,
        join: s in MemberSourceState,
        on: s.profile_id == i.profile_id and s.source_id == i.source_id,
        where:
          i.profile_id == ^profile_id and
            not is_nil(i.attention) and
            not is_nil(s.collected_at) and
            (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
            (fragment("(?->>'next_at') IS NOT NULL", i.attention) or
               fragment("(?->>'due_at') IS NOT NULL", i.attention) or
               fragment("(?->>'prep_deferred_until') IS NOT NULL", i.attention)),
        select: %{
          baseline: i.baseline,
          toolkit: i.toolkit,
          attention: i.attention,
          changed_at: i.changed_at,
          in_current: fragment("? = ANY(?)", i.item_key, s.current_keys),
          truncated: fragment("coalesce(?->>'truncated', '') = 'true'", s.bound)
        }
      )
      |> Repo.all()
      |> Enum.flat_map(&row_wakeup_candidates(&1, now_ms, horizon_ms))

    # Schedule upcoming non-solo calendar meetings to wake at T-35m so 60-minute
    # webhook polling profiles never skip the 30-minute meeting prep window.
    upcoming_prep_wakes = upcoming_meeting_prep_wakes(profile_id, now_ms, horizon_ms)

    (attention_wakes ++ upcoming_prep_wakes)
    |> Enum.min(fn -> nil end)
  end

  @prep_window_open_ms 35 * 60 * 1_000

  defp upcoming_meeting_prep_wakes(profile_id, now_ms, horizon_ms) do
    profile_id
    |> current_calendar_items(
      ~w(googlecalendar outlook),
      now_ms,
      @wakeup_horizon_ms + @prep_window_open_ms,
      20
    )
    |> Enum.flat_map(fn item ->
      att = item.attention || %{}
      facts = item.facts || %{}
      start_ms = calendar_start_ms(facts["start"] || facts["occurredAt"])
      attendees = facts["attendeeCount"]
      all_day? = facts["allDay"] == true or facts["isAllDay"] == true

      non_solo? =
        not all_day? and
          ((is_integer(attendees) and attendees > 0) or
             (is_list(facts["attendees"]) and length(facts["attendees"]) > 0))

      if is_integer(start_ms) and non_solo? and att["prep_start_ms"] != start_ms and
           att["prep_deferred_start_ms"] != start_ms do
        wake_ms = start_ms - @prep_window_open_ms
        if wake_ms > now_ms and wake_ms <= horizon_ms, do: [wake_ms], else: []
      else
        []
      end
    end)
  end

  defp calendar_start_ms(%{"dateTime" => dt}), do: calendar_start_ms(dt)

  defp calendar_start_ms(dt) when is_binary(dt) do
    case DateTime.from_iso8601(dt) do
      {:ok, parsed, _offset} -> DateTime.to_unix(parsed, :millisecond)
      _ -> nil
    end
  end

  defp calendar_start_ms(_), do: nil

  defp row_wakeup_candidates(row, now_ms, horizon_ms) do
    att = row.attention || %{}
    rolling_eligible? = row.toolkit not in ["gmail", "outlook"] or row.truncated == true
    outcome = att["outcome"]

    next_at =
      case att["next_at"] do
        at when is_integer(at) and at > now_ms and at <= horizon_ms ->
          age_at_ms = at - DateTime.to_unix(row.changed_at, :millisecond)

          stale_legacy_budget? =
            outcome == "deferred" and
              att["reason"] in @legacy_budget_defer_reasons and
              age_at_ms > @legacy_budget_deferred_max_age_s * 1_000

          hold = att["quiet_hold_until"] || if(att["reason"] == "quiet_hours", do: at)

          within_off_window? =
            rolling_eligible? and hold != 0 and
              (outcome == "waiting" or
                 age_at_ms <= @off_window_deferred_s * 1_000 or
                 (is_integer(hold) and hold >= at))

          if not row.baseline and not stale_legacy_budget? and
               outcome in ["deferred", "waiting"] and
               (row.in_current or within_off_window?),
             do: [at],
             else: []

        _ ->
          []
      end

    due_at =
      case att["due_at"] do
        at when is_integer(at) and at > now_ms and at <= horizon_ms ->
          if not row.baseline and outcome in ["deferred", "waiting", "quiet"],
            do: [at],
            else: []

        _ ->
          []
      end

    prep_at =
      case {att["prep_deferred_until"], att["prep_deferred_start_ms"]} do
        {at, start_ms}
        when is_integer(at) and is_integer(start_ms) and at > now_ms and at <= horizon_ms ->
          if row.in_current and row.toolkit in ["googlecalendar", "outlook"] and
               att["prep_start_ms"] != start_ms and at <= start_ms - @prep_min_lead_ms,
             do: [at],
             else: []

        _ ->
          []
      end

    next_at ++ due_at ++ prep_at
  end

  @doc "Check both wake reasons in the periodic collection's existing pending query."
  def proactive_work(profile, now) do
    items = pending_items(profile.id)
    threads = Comma.OpenThreads.due_query(profile, now)

    Repo.one(
      from(p in RecommendationProfile,
        where: p.id == ^profile.id,
        select: {exists(subquery(items)), exists(subquery(threads))}
      )
    ) || {false, false}
  end

  @doc "Whether the profile has items no consumer outcome covers yet."
  def pending?(profile_id), do: Repo.exists?(pending_items(profile_id))

  @doc """
  Whether the profile has any current non-baseline item that has not yet been
  screened (or changed since its last screening).
  """
  def unscreened_pending?(profile_id) when is_binary(profile_id) do
    from(i in MemberSourceItem,
      join: s in MemberSourceState,
      on: s.profile_id == i.profile_id and s.source_id == i.source_id,
      where:
        i.profile_id == ^profile_id and
          not i.baseline and
          not is_nil(s.collected_at) and
          (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
          (is_nil(i.attention) or fragment("?->>'outcome' IS NULL", i.attention)) and
          fragment("? = ANY(?)", i.item_key, s.current_keys),
      limit: 1
    )
    |> Repo.exists?()
  end

  @doc """
  Whether the profile has any non-retry pending item ready to process now:
  either an unscreened current item or a due `deferred`/`waiting`/`quiet`
  wakeup (`next_at <= now` or `due_at <= now`). Excludes `retry` items so
  failed screenings obey their backoff instead of spinning.
  """
  def ready_followup_pending?(profile_id) when is_binary(profile_id) do
    from(i in pending_items(profile_id),
      where:
        (is_nil(i.attention) or
           fragment("?->>'outcome' IS NULL", i.attention) or
           fragment("?->>'outcome'", i.attention) in ["deferred", "waiting", "quiet"]) and
          (is_nil(i.attention) or coalesce(json_int(i.attention, "failures"), 0) == 0),
      limit: 1
    )
    |> Repo.exists?()
  end

  @doc "Up to `limit` arrived or changed items without an outcome, reserving bounded slots for due wakeups and prioritizing by relationship tier across sources."
  def pending(profile_id, limit) when is_integer(limit) and limit > 0 do
    wakeup_reserve = min(@due_wakeup_reserve, max(div(limit, 4), 1))

    wakeups =
      from(i in pending_items(profile_id),
        where: fragment("?->>'outcome'", i.attention) in ["deferred", "waiting", "quiet"],
        order_by: [
          asc:
            fragment(
              "CASE WHEN ? = ANY(?) THEN 0 WHEN ? = ANY(?) THEN 2 ELSE 1 END",
              i.relationship,
              ^@high_priority_relationships,
              i.relationship,
              ^@low_priority_relationships
            ),
          asc:
            fragment(
              "LEAST(COALESCE(?, 9223372036854775807), COALESCE(?, 9223372036854775807))",
              json_int(i.attention, "due_at"),
              json_int(i.attention, "next_at")
            ),
          asc: i.changed_at,
          asc: i.id
        ],
        limit: ^(limit * 2)
      )
      |> Repo.all()
      |> fair_order_items()

    others =
      from(i in pending_items(profile_id),
        where:
          is_nil(i.attention) or
            fragment("?->>'outcome' IS NULL", i.attention) or
            fragment("?->>'outcome'", i.attention) == "retry",
        order_by: [
          asc: not is_nil(fragment("?->>'outcome'", i.attention)),
          asc:
            fragment(
              "CASE WHEN ? = ANY(?) THEN 0 WHEN ? = ANY(?) THEN 2 ELSE 1 END",
              i.relationship,
              ^@high_priority_relationships,
              i.relationship,
              ^@low_priority_relationships
            ),
          asc: i.changed_at,
          asc: i.id
        ],
        limit: ^(limit * 3)
      )
      |> Repo.all()
      |> fair_order_items()

    {fresh, retries} = Enum.split_with(others, &(retried_rank(&1) == 0))
    {reserved_wakeups, overflow_wakeups} = Enum.split(wakeups, wakeup_reserve)

    (reserved_wakeups ++ fresh ++ overflow_wakeups ++ retries)
    |> Enum.take(limit)
  end

  @doc "Newest pending Gmail/Outlook items by receipt timestamp (`facts.messageTimestamp`) since `since_dt` so fresh OTP candidates are not starved behind older backlogs even when ingested in the same batch."
  def pending_fresh_mail(profile_id, %DateTime{} = since_dt, limit \\ 24)
      when is_binary(profile_id) and is_integer(limit) and limit > 0 do
    from(i in pending_items(profile_id),
      where:
        i.toolkit in ["gmail", "outlook"] and
          (is_nil(i.attention) or fragment("?->>'outcome' IS NULL", i.attention)) and
          fragment(
            "CASE WHEN pg_input_is_valid(?->>'messageTimestamp', 'timestamptz') THEN (?->>'messageTimestamp')::timestamptz >= ? ELSE false END",
            i.facts,
            i.facts,
            ^since_dt
          ),
      order_by: [
        desc:
          fragment(
            "CASE WHEN pg_input_is_valid(?->>'messageTimestamp', 'timestamptz') THEN (?->>'messageTimestamp')::timestamptz ELSE NULL END",
            i.facts,
            i.facts
          ),
        desc: i.changed_at,
        desc: i.id
      ],
      limit: ^limit
    )
    |> Repo.all()
  end

  defp fair_order_items(items) do
    items
    |> Enum.group_by(fn item ->
      {retried_rank(item), relationship_priority(item.relationship), item.source_id}
    end)
    |> Enum.flat_map(fn {{retried, tier, _source_id}, group} ->
      group
      |> Enum.with_index()
      |> Enum.map(fn {item, index} ->
        {{retried, tier, index, DateTime.to_unix(item.changed_at, :microsecond)}, item}
      end)
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp retried_rank(%{attention: %{"outcome" => "retry"}}), do: 1
  defp retried_rank(_item), do: 0

  @doc false
  def relationship_priority(rel) when rel in @high_priority_relationships, do: 0
  def relationship_priority(rel) when rel in @low_priority_relationships, do: 2
  def relationship_priority(_rel), do: 1

  @doc """
  Runs `fun` only while the item still waits, unchanged since the consumer
  read it, and returns its `{:ok, result}` or `{:error, reason}`. The item and
  its source state stay locked until `fun` returns. A revocation, a source
  turned off or a collection that withdraws the item therefore commits either
  before the check, and `fun` does not run (`{:error, :withdrawn}`), or after
  `fun`.
  """
  def while_pending(%MemberSourceItem{} = item, fun) when is_function(fun, 0) do
    Repo.transaction(fn ->
      waiting =
        from([i] in pending_items(item.profile_id),
          where: i.id == ^item.id and i.fingerprint == ^item.fingerprint,
          select: i.id,
          lock: "FOR SHARE"
        )
        |> Repo.one()

      with id when is_binary(id) <- waiting,
           {:ok, result} <- fun.() do
        result
      else
        nil -> Repo.rollback(:withdrawn)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Runs `fun` only while `item` still exists unchanged in a collected,
  non-failed source (`FOR SHARE` lock on item and source state). Used by
  time-driven triggers (such as pre-meeting prep) that fire on already
  settled or baseline calendar rows.
  """
  def while_current(%MemberSourceItem{} = item, fun) when is_function(fun, 0) do
    Repo.transaction(fn ->
      current =
        from(i in MemberSourceItem,
          join: s in MemberSourceState,
          on: s.profile_id == i.profile_id and s.source_id == i.source_id,
          where:
            i.id == ^item.id and
              i.profile_id == ^item.profile_id and
              i.fingerprint == ^item.fingerprint and
              not is_nil(s.collected_at) and
              (is_nil(s.failure) or s.attempted_at <= s.collected_at) and
              fragment("? = ANY(?)", i.item_key, s.current_keys),
          select: i.id,
          lock: "FOR SHARE"
        )
        |> Repo.one()

      with id when is_binary(id) <- current,
           {:ok, result} <- fun.() do
        result
      else
        nil -> Repo.rollback(:withdrawn)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Records one consumer outcome for items it judged, atomically preserving any
  existing `prep_*` meeting-prep fields in SQL so primary settlement and
  meeting-prep updates cannot overwrite each other. An item that collection
  changed in the meantime keeps no outcome and is judged again; an in-place
  same-mail relocation retains its prior fingerprint so in-flight settlements
  still land on the relocated row.
  """
  def settle(items, attention) when is_list(items) and is_map(attention) do
    incoming_outcome = attention["outcome"]

    Enum.each(items, fn %MemberSourceItem{id: id, fingerprint: fingerprint} ->
      query =
        from(i in MemberSourceItem,
          where:
            i.id == ^id and
              (i.fingerprint == ^fingerprint or
                 fragment(
                   "coalesce(?->'_prior_fps', '[]'::jsonb) @> jsonb_build_array(?::text)",
                   i.provider_ids,
                   ^fingerprint
                 ))
        )

      query =
        if incoming_outcome == "resolved" do
          query
        else
          from(i in query,
            where:
              is_nil(i.attention) or
                not fragment(
                  "coalesce(?->>'outcome', '') = 'resolved' AND coalesce(?->>'reason', '') = 'replied'",
                  i.attention,
                  i.attention
                )
          )
        end

      from(i in query,
        update: [
          set: [
            attention:
              fragment(
                "jsonb_strip_nulls(jsonb_build_object('prep_start_ms', ?->'prep_start_ms', 'prep_checked_at', ?->'prep_checked_at', 'prep_deferred_start_ms', ?->'prep_deferred_start_ms', 'prep_deferred_until', ?->'prep_deferred_until', 'prep_deferred_reason', ?->'prep_deferred_reason')) || ?::jsonb",
                i.attention,
                i.attention,
                i.attention,
                i.attention,
                i.attention,
                ^attention
              )
          ]
        ]
      )
      |> Repo.update_all([])
    end)
  end

  @doc """
  Records a consumer outcome only while each item's `fingerprint` still matches
  and its stored `attention->>'outcome'` is not already a terminal outcome
  (`routed`, `routed_earlier`, `resolved`, `dismissed`, `duplicate`, `off`).
  Atomically preserves existing `prep_*` fields and `quiet_hold_until: 0`
  withdrawal markers across `quiet`/`deferred`/`retry`/`waiting` (stripping `next_at`
  when a withdrawn mail settles as `waiting`) so concurrent deferrals never
  overwrite a delivered or resolved item.
  """
  def settle_if_pending(items, attention) when is_list(items) and is_map(attention) do
    items |> settle_if_pending_ids(attention) |> length()
  end

  @doc """
  Like `settle_if_pending/2`, returning the list of `MemberSourceItem` IDs that
  actually transitioned so callers handling grouped matters can tell whether
  the primary item itself settled.
  """
  def settle_if_pending_ids(items, attention) when is_list(items) and is_map(attention) do
    new_hold =
      if attention["outcome"] == "deferred" and attention["reason"] == "quiet_hours" and
           is_integer(attention["next_at"]),
         do: attention["next_at"] + @off_window_deferred_s * 1_000

    items
    |> Enum.reduce([], fn %MemberSourceItem{id: id, fingerprint: fingerprint}, acc ->
      {count, _} =
        from(i in MemberSourceItem,
          where:
            i.id == ^id and
              (i.fingerprint == ^fingerprint or
                 fragment(
                   "coalesce(?->'_prior_fps', '[]'::jsonb) @> jsonb_build_array(?::text)",
                   i.provider_ids,
                   ^fingerprint
                 )) and
              (is_nil(i.attention) or
                 fragment("?->>'outcome' IS NULL", i.attention) or
                 fragment("?->>'outcome' != ALL(?)", i.attention, ^@terminal_outcomes)),
          update: [
            set: [
              attention:
                fragment(
                  "jsonb_strip_nulls(jsonb_build_object('prep_start_ms', ?->'prep_start_ms', 'prep_checked_at', ?->'prep_checked_at', 'prep_deferred_start_ms', ?->'prep_deferred_start_ms', 'prep_deferred_until', ?->'prep_deferred_until', 'prep_deferred_reason', ?->'prep_deferred_reason', 'waiting_withdrawn', CASE WHEN ? AND coalesce(?->>'waiting_withdrawn', 'false') = 'true' THEN to_jsonb(true) END, 'quiet_hold_until', CASE WHEN (? AND ?) OR (? AND coalesce(?->>'waiting_withdrawn', 'false') = 'true') THEN 0 WHEN ? THEN ? END)) || CASE WHEN ? AND (? OR coalesce(?->>'waiting_withdrawn', 'false') = 'true') THEN (?::jsonb - 'next_at') ELSE ?::jsonb END",
                  i.attention,
                  i.attention,
                  i.attention,
                  i.attention,
                  i.attention,
                  # Preserve waiting_withdrawn across subsequent retries until mail returns or settles.
                  type(^(attention["outcome"] == "retry"), :boolean),
                  i.attention,
                  # Preserve mailbox withdrawal marker (0) across quiet/deferred/retry/waiting,
                  # and promote waiting_withdrawn -> quiet_hold_until: 0 when settling as waiting.
                  type(^(attention["outcome"] in ~w(quiet deferred retry waiting)), :boolean),
                  quiet_withdrawn?(i.attention),
                  type(^(attention["outcome"] in ~w(quiet waiting)), :boolean),
                  i.attention,
                  # Only a deferral or a retry still waits on quiet hold.
                  type(^(attention["outcome"] in ~w(deferred retry)), :boolean),
                  capped_hold(
                    fragment("GREATEST(?, ?::bigint)", quiet_hold(i.attention), ^new_hold),
                    i.changed_at
                  ),
                  # A withdrawn mail settling as waiting must not gain a silence next_at.
                  type(^(attention["outcome"] == "waiting"), :boolean),
                  quiet_withdrawn?(i.attention),
                  i.attention,
                  ^attention,
                  ^attention
                )
            ]
          ]
        )
        |> Repo.update_all([])

      if count > 0, do: [id | acc], else: acc
    end)
    |> Enum.reverse()
  end

  @doc """
  Moves the `quiet_hours` deferrals in `query` to the new end of quiet,
  `target_ms`, with their hold. A sooner end pulls all of them forward. A later
  end needs `allow_extend?`, moves only what still waits, and keeps an earlier
  check `pierce_ms` before a due time.
  """
  def move_quiet_deferrals(query, target_ms, now_ms, pierce_ms, opts \\ []) do
    hold_ms = target_ms + @off_window_deferred_s * 1_000
    extend? = opts[:allow_extend?] == true and target_ms > now_ms

    from(i in query,
      where:
        fragment("? @> ?::jsonb", i.attention, ^%{outcome: "deferred", reason: "quiet_hours"}) and
          not quiet_withdrawn?(i.attention) and
          (json_int(i.attention, "next_at") > ^target_ms or
             (^extend? and json_int(i.attention, "next_at") < ^target_ms and
                quiet_held?(i.attention, ^now_ms) and
                fragment(
                  "coalesce(CASE WHEN pg_input_is_valid(?#>>'{assessment,due}', 'timestamptz') THEN extract(epoch from (?#>>'{assessment,due}')::timestamptz) * 1000 END >= ?::bigint, true)",
                  i.attention,
                  i.attention,
                  ^(target_ms + pierce_ms)
                ))),
      update: [
        set: [
          attention:
            fragment(
              "? || jsonb_build_object('next_at', ?::bigint, 'quiet_hold_until', ?)",
              i.attention,
              ^target_ms,
              capped_hold(fragment("?::bigint", ^hold_ms), i.changed_at)
            )
        ]
      ]
    )
    |> Repo.update_all([])
  end

  @doc """
  Atomically merges `patch` into the item's JSONB `attention` map without
  overwriting unrelated keys (such as `outcome`, `assessment`, or `due_at`),
  only while `fingerprint` matches.
  """
  def merge_attention(%MemberSourceItem{id: id, fingerprint: fingerprint}, patch)
      when is_map(patch) do
    from(i in MemberSourceItem,
      where:
        i.id == ^id and
          (i.fingerprint == ^fingerprint or
             fragment(
               "coalesce(?->'_prior_fps', '[]'::jsonb) @> jsonb_build_array(?::text)",
               i.provider_ids,
               ^fingerprint
             )),
      update: [
        set: [
          attention: fragment("coalesce(?, '{}'::jsonb) || ?::jsonb", i.attention, ^patch)
        ]
      ]
    )
    |> Repo.update_all([])

    :ok
  end

  @doc """
  Deletes the items and state of one revoked account, for one member or the
  whole workspace. A reconnected account records a new baseline.
  """
  def purge_source(workspace_id, source_id, user_id \\ nil) do
    with_locked_profiles(workspace_id, user_id, fn ids ->
      for schema <- @source_schemas do
        from(r in schema, where: r.source_id == ^source_id and r.profile_id in ^ids)
        |> Repo.delete_all()
      end

      # Silent PRD drafts the account contributed to leave in the same
      # transaction, under the same profile lock.
      Comma.ProactiveDrafts.purge_source(ids, source_id)
    end)
  end

  @doc """
  Deletes the profile's items, source states, open threads and silent PRD
  drafts, so the next collection records a new baseline.
  """
  def reset(profile_id) do
    {:ok, _} =
      Repo.transaction(fn ->
        from(p in RecommendationProfile, where: p.id == ^profile_id, lock: "FOR UPDATE")
        |> Repo.all()

        for schema <- @source_schemas do
          from(r in schema, where: r.profile_id == ^profile_id) |> Repo.delete_all()
        end

        Comma.ProactiveDrafts.purge_profile(profile_id)

        # A draft judged before this reset can no longer be written
        # (`Comma.ProactiveDrafts.put/3` compares it under this lock).
        from(p in RecommendationProfile, where: p.id == ^profile_id)
        |> Repo.update_all(inc: [proactive_reset_generation: 1])
      end)

    :ok
  end

  @doc """
  Atomically clears virtual open-web discovery items/state and advances
  `proactive_reset_generation` under the profile lock when automatic messages
  are turned off, closing concurrent late-write windows.
  """
  def pause_discovery(profile_id) when is_binary(profile_id) do
    {:ok, _} =
      Repo.transaction(fn ->
        from(p in RecommendationProfile, where: p.id == ^profile_id, lock: "FOR UPDATE")
        |> Repo.all()

        from(i in MemberSourceItem,
          where: i.profile_id == ^profile_id and i.source_id == ^@discovery_source_id
        )
        |> Repo.delete_all()

        from(s in MemberSourceState,
          where: s.profile_id == ^profile_id and s.source_id == ^@discovery_source_id
        )
        |> Repo.delete_all()

        from(p in RecommendationProfile, where: p.id == ^profile_id)
        |> Repo.update_all(inc: [proactive_reset_generation: 1])
      end)

    :ok
  end

  @doc "Deletes the workspace's items, states, open threads and drafts from removed apps."
  def purge_toolkits(workspace_id, toolkits) when is_list(toolkits) do
    with_locked_profiles(workspace_id, nil, fn ids ->
      for schema <- @source_schemas do
        from(r in schema, where: r.toolkit in ^toolkits and r.profile_id in ^ids)
        |> Repo.delete_all()
      end

      Comma.ProactiveDrafts.purge_toolkits(ids, toolkits)
    end)
  end

  # Collection validates consent while holding this same profile lock.
  # A purge must finish after any already-admitted recording, not before it.
  defp with_locked_profiles(workspace_id, user_id, fun) do
    {:ok, _} =
      Repo.transaction(fn ->
        ids =
          profiles(workspace_id, user_id)
          |> order_by([p], p.id)
          |> lock("FOR UPDATE")
          |> Repo.all()

        fun.(ids)
      end)

    :ok
  end

  defp profiles(workspace_id, nil),
    do: from(p in RecommendationProfile, where: p.workspace_id == ^workspace_id, select: p.id)

  defp profiles(workspace_id, user_id),
    do:
      from(p in RecommendationProfile,
        where: p.workspace_id == ^workspace_id and p.user_id == ^user_id,
        select: p.id
      )

  @due_retention_grace_ms 7 * 86_400 * 1_000
  @due_retention_max_days 90

  @doc """
  Deletes up to `batch` items that collection has not seen for the retention
  period, preserving items that still carry an active future or recently-overdue
  `due_at` wakeup or that a quiet window still holds (bounded to #{@due_retention_max_days} days from first sight).
  """
  def expire(now \\ SystemsClock.utc_now(), batch \\ 1_000) do
    cutoff = DateTime.add(now, -@retention_days * 86_400, :second)
    hard_cutoff = DateTime.add(now, -@due_retention_max_days * 86_400, :second)
    now_ms = DateTime.to_unix(now, :millisecond)
    due_floor_ms = now_ms - @due_retention_grace_ms

    ids =
      from(i in MemberSourceItem,
        left_join: s in MemberSourceState,
        on: s.profile_id == i.profile_id and s.source_id == i.source_id,
        where:
          i.last_seen_at < ^cutoff and
            (i.first_seen_at < ^hard_cutoff or
               ((is_nil(i.attention) or
                   fragment(
                     "coalesce(?->>'outcome', '') NOT IN ('quiet', 'deferred', 'waiting')",
                     i.attention
                   ) or
                   is_nil(json_int(i.attention, "due_at")) or
                   json_int(i.attention, "due_at") < ^due_floor_ms) and
                  not ((i.toolkit not in ["gmail", "outlook"] or
                          fragment("coalesce(?->>'truncated', '') = 'true'", s.bound)) and
                         quiet_held?(i.attention, ^now_ms)))),
        limit: ^batch,
        select: i.id
      )

    {count, _} = from(i in MemberSourceItem, where: i.id in subquery(ids)) |> Repo.delete_all()
    count
  end
end
