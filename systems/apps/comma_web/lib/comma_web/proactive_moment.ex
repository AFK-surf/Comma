defmodule CommaWeb.ProactiveMoment do
  @moduledoc """
  Unified domain policy for low-noise, high-relevance proactive human moments.

  Proactive attention separates loss-driven obligations (`role: "act"`) from
  five closed, non-obligation human moments (`assessment["moment"]`):

    * `"celebration"` — user's own positive personal milestone (birthday,
      anniversary, graduation, new baby, promotion, major launch)
    * `"relief"` — high-stakes good-news resolution / emotional closure
      (App Store approved/live, visa/offer/claim approved, long blocker merged)
    * `"transition"` — real-world travel or OOO/vacation transitions
      (pre-departure flight/train check-in, OOO/vacation start)
    * `"loved_one"` — advance heads-up for an explicitly owner-trusted
      important person's milestone (strictly grounded in owner portrait or
      conversation, never scraped contacts)
    * `"delight"` — rare, time-sensitive personal delight strictly grounded in
      an explicit owner portrait interest (concert drop, awaited release/order)

  All five share one deterministic safety envelope: never `role: "act"`, never
  `reserve`, never question cards, never OpenThreads, never Morning Brief
  pending decisions, always escalating to Home Router for authentic delivery,
  with canonical deduplication, per-day burst caps on `relief`/`delight`, and
  exact local-time wakeup / expiry guards.
  """

  alias CommaWeb.{ProactiveAttentionSource, ProactiveTrust}

  @kinds ~w(celebration relief transition loved_one delight)
  @celebration_keys ~w(
    birthday wedding_anniversary work_anniversary anniversary
    graduation new_baby promotion new_home launch personal_win
  )
  @daily_capped_kinds ~w(relief delight)

  @quiet_start_hour 22
  @quiet_end_hour 9
  @evening_pull_hour 20
  @max_wake_ahead_ms 30 * 86_400_000
  @fresh_window_ms 24 * 3_600_000
  @transition_lead_ms 3 * 3_600_000
  @transition_grace_ms 30 * 60_000
  @transition_dedup_window_ms 6 * 3_600_000
  @loved_one_lead_days 2
  @open_web_delight_lead_days 3
  @distinct_date_gap_days 7

  @default_links ~w(named assigned authored review_requested account portrait conversation)

  @policy %{
    "celebration" => %{
      toolkits: ~w(googlecalendar outlook gmail slack feishu lark),
      links: @default_links,
      cooldown_ms: 14 * 86_400_000,
      allow_promotion_rescue: false
    },
    "relief" => %{
      toolkits: ~w(app_store_connect github gmail outlook slack feishu lark linear),
      links: @default_links,
      cooldown_ms: 3 * 86_400_000,
      allow_promotion_rescue: false
    },
    "transition" => %{
      toolkits: ~w(googlecalendar outlook gmail),
      links: ~w(named assigned authored account portrait conversation),
      cooldown_ms: 3 * 86_400_000,
      allow_promotion_rescue: false
    },
    "loved_one" => %{
      toolkits: ~w(googlecalendar outlook gmail slack feishu lark),
      links: ~w(portrait conversation),
      cooldown_ms: 14 * 86_400_000,
      allow_promotion_rescue: false
    },
    "delight" => %{
      toolkits: ~w(gmail outlook slack feishu lark open_web),
      links: ~w(portrait),
      cooldown_ms: 7 * 86_400_000,
      allow_promotion_rescue: true
    }
  }

  @doc "Closed list of supported human moment kinds."
  def kinds, do: @kinds

  @doc "Cooldown duration in milliseconds for cross-source deduplication of `kind`."
  def cooldown_ms(kind), do: get_in(@policy, [kind, :cooldown_ms]) || 7 * 86_400_000

  @doc """
  Extracts the moment kind (`"celebration" | "relief" | "transition" |
  "loved_one" | "delight"`) from an item map or raw assessment map.
  """
  def kind(item_or_assessment) when is_map(item_or_assessment) do
    assessment = extract_assessment(item_or_assessment)

    if is_binary(assessment["moment"]) and assessment["moment"] in @kinds do
      assessment["moment"]
    end
  end

  def kind(_other), do: nil

  @doc "Whether an item or assessment represents any proactive human moment."
  def moment?(item_or_assessment), do: not is_nil(kind(item_or_assessment))

  @doc "Whether an item or assessment represents a personal celebration moment."
  def celebration?(item_or_assessment), do: kind(item_or_assessment) == "celebration"

  @doc "Canonical normalized dedup key for a human moment."
  def key(item_or_assessment) when is_map(item_or_assessment) do
    assessment = extract_assessment(item_or_assessment)
    moment_kind = kind(assessment)

    normalize_key(moment_kind, assessment["moment_key"]) || moment_kind || "moment"
  end

  def key(_other), do: "moment"

  @doc "Structured dedup signature `{kind, key, event_date, event_at_ms}`."
  def signature(item_or_assessment) when is_map(item_or_assessment) do
    {
      kind(item_or_assessment),
      key(item_or_assessment),
      event_date(item_or_assessment),
      event_at_ms(item_or_assessment)
    }
  end

  def signature(_other), do: {nil, "moment", nil, nil}

  @doc "Normalizes a moment key to a bounded canonical slug."
  def normalize_key(moment_kind, raw) when is_binary(raw) do
    slug =
      raw
      |> String.trim()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/u, "_")
      |> String.trim("_")
      |> String.slice(0, 48)

    cond do
      slug == "" ->
        nil

      moment_kind == "celebration" ->
        if slug in @celebration_keys, do: slug, else: "personal_win"

      true ->
        slug
    end
  end

  def normalize_key(_moment_kind, _raw), do: nil

  @doc "Extracts the stored ISO `event_date` (`Date.t()`) from an item or assessment."
  def event_date(item_or_assessment) when is_map(item_or_assessment) do
    assessment = extract_assessment(item_or_assessment)
    parse_iso_date(assessment["event_date"])
  end

  def event_date(_other), do: nil

  @doc "Extracts the optional stored ISO `event_end_date` (`Date.t()`) for multi-day events."
  def event_end_date(item_or_assessment) when is_map(item_or_assessment) do
    assessment = extract_assessment(item_or_assessment)
    parse_iso_date(assessment["event_end_date"])
  end

  def event_end_date(_other), do: nil

  @doc "Extracts the stored timed `event_at_ms` (Unix ms) from an item or assessment."
  def event_at_ms(item_or_assessment) when is_map(item_or_assessment) do
    assessment = extract_assessment(item_or_assessment)

    case assessment["event_at_ms"] do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> nil
    end
  end

  def event_at_ms(_other), do: nil

  @doc """
  Deterministically checks whether a screening `answer` on `matter` qualifies
  as a verified human moment.

  Enforces obligation priority: when the model identified an actionable
  obligation (`role == "act"` with a non-empty `cost`, a `due` time, or
  `reversible == false`), the moment flag is stripped so an embedded deadline
  or request is never swallowed.
  """
  def resolve_eligible(answer, matter, opts \\ [])
      when is_map(answer) and is_map(matter) and is_list(opts) do
    raw_kind = requested_kind(answer)
    policy = Map.get(@policy, raw_kind)
    link = answer["link"]
    promotion_rescue? = ProactiveAttentionSource.promotion_rescue?(matter)
    matched_portrait? = match?([_ | _], matter["matchedPortraitTerms"])

    slack_bystander? =
      ProactiveAttentionSource.slack_audience(matter, Keyword.get(opts, :member_identity)) in [
        :other_users,
        :other_thread,
        :unaddressed_group
      ]

    obligation_present? =
      answer["role"] == "act" and
        (non_blank_binary?(answer["cost"]) or
           non_blank_binary?(answer["due"]) or
           answer["reversible"] == false)

    with %{} = policy <- policy,
         false <- obligation_present?,
         false <- answer["code"] == true,
         false <- matter["meeting_prep"] == true,
         false <- ProactiveTrust.untrusted?(matter),
         false <- slack_bystander?,
         true <- matter["toolkit"] in policy.toolkits,
         true <- link in policy.links,
         true <- not promotion_rescue? or policy.allow_promotion_rescue,
         true <- raw_kind != "delight" or matched_portrait?,
         true <-
           raw_kind != "loved_one" or
             not is_nil(resolve_event_date(matter, answer, Keyword.get(opts, :timezone))) do
      {:ok, raw_kind}
    else
      _ -> :none
    end
  end

  defp requested_kind(%{"moment" => kind}) when is_binary(kind) and kind in @kinds, do: kind
  defp requested_kind(_answer), do: nil

  @doc """
  Classifies the authoritative timing of an eligible moment at `now` in
  `timezone`: `{:now, date, event_at_ms}`, `{:future, date, event_at_ms}`, or
  `:stale`.
  """
  def classify_timing(kind, matter, answer, %DateTime{} = now, timezone)
      when kind in @kinds and is_map(matter) and is_map(answer) do
    now_ms = DateTime.to_unix(now, :millisecond)
    today = local_date(now, timezone)

    case kind do
      "relief" ->
        if fresh_arrival?(matter, now), do: {:now, today, nil}, else: :stale

      "loved_one" ->
        case resolve_event_date(matter, answer, timezone) do
          %Date{} = date ->
            lead_date = Date.add(date, -@loved_one_lead_days)

            cond do
              Date.compare(today, lead_date) == :lt -> {:future, date, nil}
              Date.compare(today, date) in [:lt, :eq] -> {:now, date, nil}
              true -> :stale
            end

          nil ->
            :stale
        end

      "transition" ->
        classify_transition_timing(matter, answer, now, now_ms, today, timezone)

      "celebration" ->
        case resolve_event_date(matter, answer, timezone) do
          %Date{} = date ->
            case Date.compare(date, today) do
              :gt -> {:future, date, nil}
              :eq -> {:now, date, nil}
              :lt -> :stale
            end

          nil ->
            if fresh_arrival?(matter, now), do: {:now, today, nil}, else: :stale
        end

      "delight" ->
        classify_delight_timing(matter, answer, now, today, timezone)
    end
  end

  defp classify_delight_timing(matter, answer, now, today, timezone) do
    start_date = resolve_event_date(matter, answer, timezone)
    end_date = resolve_event_end_date(matter, answer)
    lead_days = if matter["toolkit"] == "open_web", do: @open_web_delight_lead_days, else: 0

    cond do
      is_struct(start_date, Date) and is_struct(end_date, Date) and
          Date.compare(end_date, start_date) == :lt ->
        :stale

      is_struct(end_date, Date) and Date.compare(today, end_date) == :gt ->
        :stale

      is_struct(start_date, Date) ->
        cond do
          Date.compare(today, Date.add(start_date, -lead_days)) == :lt ->
            {:future, start_date, nil}

          Date.compare(today, end_date || start_date) != :gt ->
            {:now, start_date, nil}

          true ->
            :stale
        end

      is_struct(end_date, Date) ->
        {:now, today, nil}

      true ->
        if fresh_arrival?(matter, now), do: {:now, today, nil}, else: :stale
    end
  end

  defp classify_transition_timing(matter, answer, now, now_ms, today, timezone) do
    case resolve_transition_start_ms(matter, answer, timezone) do
      start_ms when is_integer(start_ms) ->
        date = local_date(DateTime.from_unix!(start_ms, :millisecond), timezone)

        cond do
          start_ms < now_ms - @transition_grace_ms ->
            :stale

          now_ms < transition_wake_target_ms(start_ms, timezone) ->
            {:future, date, start_ms}

          true ->
            {:now, date, start_ms}
        end

      nil ->
        case resolve_event_date(matter, answer, timezone) do
          %Date{} = date ->
            case Date.compare(date, today) do
              :gt -> {:future, date, nil}
              :eq -> {:now, date, nil}
              :lt -> :stale
            end

          nil ->
            if fresh_arrival?(matter, now), do: {:now, today, nil}, else: :stale
        end
    end
  end

  @doc "Writes canonical human-moment fields onto a normalized screening assessment."
  def apply_assessment(assessment, kind, {timing, %Date{} = date, event_at_ms}, answer)
      when is_map(assessment) and kind in @kinds and timing in [:now, :future] and
             is_map(answer) do
    moment_key = normalize_key(kind, answer["momentKey"]) || kind

    assessment
    |> Map.put("moment", kind)
    |> Map.put("moment_key", moment_key)
    |> Map.put("event_date", Date.to_iso8601(date))
    |> Map.put("cost", "")
    |> Map.put("due", nil)
    |> Map.put("reversible", true)
    |> Map.put("code", false)
    |> then(fn map ->
      if is_integer(event_at_ms), do: Map.put(map, "event_at_ms", event_at_ms), else: map
    end)
    |> then(fn map ->
      with %Date{} = end_date <- parse_iso_date(answer["eventEndDate"]),
           true <- Date.compare(end_date, date) != :lt do
        Map.put(map, "event_end_date", Date.to_iso8601(end_date))
      else
        _ -> map
      end
    end)
  end

  def apply_assessment(assessment, _kind, _timing, _answer), do: assessment

  @doc """
  Computes the wakeup timestamp (Unix ms) for a future human moment in
  `timezone`, bounded to at most 30 days ahead, or `nil` when no wakeup applies.
  """
  def due_wake_for(assessment, now_ms, timezone \\ nil)

  def due_wake_for(assessment, now_ms, timezone)
      when is_map(assessment) and is_integer(now_ms) do
    case kind(assessment) do
      "relief" ->
        nil

      "transition" ->
        case event_at_ms(assessment) do
          start_ms when is_integer(start_ms) ->
            wake_ms = transition_wake_target_ms(start_ms, timezone)
            bound_wake_ms(wake_ms, now_ms)

          nil ->
            morning_wake_ms(event_date(assessment), now_ms, timezone)
        end

      "loved_one" ->
        case event_date(assessment) do
          %Date{} = date ->
            lead_date = Date.add(date, -@loved_one_lead_days)

            morning_wake_ms(lead_date, now_ms, timezone) ||
              morning_wake_ms(date, now_ms, timezone)

          nil ->
            nil
        end

      "celebration" ->
        morning_wake_ms(event_date(assessment), now_ms, timezone)

      "delight" ->
        with %Date{} = date <- event_date(assessment) do
          if assessment["open_web"] == true,
            do:
              morning_wake_ms(Date.add(date, -@open_web_delight_lead_days), now_ms, timezone) ||
                morning_wake_ms(date, now_ms, timezone),
            else: morning_wake_ms(date, now_ms, timezone)
        end

      _ ->
        nil
    end
  end

  def due_wake_for(_assessment, _now_ms, _timezone), do: nil

  @doc """
  Returns `true` if a human moment has already expired by `now_ms` in
  `timezone` (for example, a late-night birthday deferred past midnight into
  the next day, or a flight that already departed).
  """
  def expired?(item_or_assessment, now_ms, timezone \\ nil)

  def expired?(item_or_assessment, now_ms, timezone)
      when is_map(item_or_assessment) and is_integer(now_ms) do
    case kind(item_or_assessment) do
      nil ->
        false

      "relief" ->
        false

      "transition" ->
        case event_at_ms(item_or_assessment) do
          start_ms when is_integer(start_ms) ->
            start_ms < now_ms - @transition_grace_ms

          nil ->
            date_before_today?(event_date(item_or_assessment), now_ms, timezone)
        end

      "delight" ->
        start_d = event_date(item_or_assessment)
        end_d = event_end_date(item_or_assessment)

        effective_end =
          if is_struct(start_d, Date) and is_struct(end_d, Date) and
               Date.compare(end_d, start_d) != :lt,
             do: end_d,
             else: start_d

        date_before_today?(effective_end, now_ms, timezone)

      _other ->
        date_before_today?(event_date(item_or_assessment), now_ms, timezone)
    end
  end

  def expired?(_item, _now_ms, _timezone), do: false

  @doc """
  Removes human-moment metadata from an assessment map (for example when a
  second distinct `relief`/`delight` is held by the per-day live cap so it
  remains eligible for regular briefing/daily review instead of vanishing).
  """
  def strip_moment(assessment) when is_map(assessment) do
    Map.drop(assessment, ~w(moment moment_key event_date event_end_date event_at_ms))
  end

  def strip_moment(other), do: other

  @doc """
  Whether two same-batch moment signatures represent the same underlying human
  moment.
  """
  def same_moment?({k, _, _, _} = a, {k, _, _, _} = b) when is_binary(k) do
    same_moment_match?(a, b)
  end

  def same_moment?(_a, _b), do: false

  @doc """
  Whether an existing `MailInteraction` entry already covers the same incoming
  human moment within that moment kind's deduplication cooldown window.
  """
  def same_moment_entry?(entry, owner, item, now_ms)
      when is_map(entry) and is_binary(owner) and is_map(item) and is_integer(now_ms) do
    item_kind = kind(item)
    entry_kind = kind(entry)

    with true <- is_binary(item_kind) and entry_kind == item_kind,
         true <- entry["owner_id"] == owner and entry["state"] != "failed",
         true <- active_or_delivered_entry?(entry),
         true <- same_moment_match?(signature(item), signature(entry)) do
      changed = entry["changed_at"]

      is_map(entry["pending"]) or
        (is_integer(changed) and now_ms - changed < cooldown_ms(item_kind))
    else
      _ -> false
    end
  end

  def same_moment_entry?(_entry, _owner, _item, _now_ms), do: false

  @doc """
  Whether an existing `MailInteraction` entry already spent today's per-day
  live allowance for a daily-capped moment kind (`relief`, `delight`) in
  `timezone`.
  """
  def daily_capped_entry?(entry, owner, item, now_ms, timezone \\ nil)

  def daily_capped_entry?(entry, owner, item, now_ms, timezone)
      when is_map(entry) and is_binary(owner) and is_map(item) and is_integer(now_ms) do
    item_kind = kind(item)
    entry_kind = kind(entry)

    with true <- item_kind in @daily_capped_kinds and entry_kind == item_kind,
         true <- entry["owner_id"] == owner and entry["state"] != "failed",
         true <- active_or_delivered_entry?(entry) do
      changed = entry["changed_at"]

      is_map(entry["pending"]) or
        case event_date(entry) do
          %Date{} = d ->
            today = local_date(DateTime.from_unix!(now_ms, :millisecond), timezone)
            Date.compare(d, today) == :eq

          nil ->
            is_integer(changed) and same_local_day?(changed, now_ms, timezone)
        end
    else
      _ -> false
    end
  end

  def daily_capped_entry?(_entry, _owner, _item, _now_ms, _timezone), do: false

  # ---- Internal helpers ----

  defp active_or_delivered_entry?(entry) do
    decision = get_in(entry, ["decision", "decision"])

    is_map(entry["pending"]) or
      entry["state"] == "handled" or
      decision == "notify" or
      (entry["state"] == "active" and is_nil(decision))
  end

  defp same_moment_match?({"transition", _k1, _d1, t1}, {"transition", _k2, _d2, t2})
       when is_integer(t1) and is_integer(t2) do
    abs(t1 - t2) <= @transition_dedup_window_ms
  end

  # Production assessments written via `apply_assessment/4` always carry a
  # non-nil `event_date`; the `is_nil` fallback only tolerates undated test
  # or legacy inputs without requiring a synthetic date.
  defp same_moment_match?({k, key, d1, _t1}, {k, key, d2, _t2})
       when is_binary(k) and is_binary(key) do
    is_nil(d1) or is_nil(d2) or abs(Date.diff(d1, d2)) <= @distinct_date_gap_days
  end

  defp same_moment_match?(_a, _b), do: false

  defp same_local_day?(ms1, ms2, timezone) when is_integer(ms1) and is_integer(ms2) do
    d1 = ms1 |> DateTime.from_unix!(:millisecond) |> local_date(timezone)
    d2 = ms2 |> DateTime.from_unix!(:millisecond) |> local_date(timezone)
    Date.compare(d1, d2) == :eq
  end

  defp extract_assessment(%{"assessment" => %{} = assessment}), do: assessment
  defp extract_assessment(map) when is_map(map), do: map

  defp resolve_event_date(matter, answer, timezone) do
    case ProactiveAttentionSource.calendar_event_date(matter, timezone) do
      {:ok, %Date{} = date} -> date
      :error -> parse_iso_date(answer["eventDate"] || get_in(matter, ["facts", "eventDate"]))
    end
  end

  defp resolve_event_end_date(matter, answer) do
    parse_iso_date(answer["eventEndDate"] || get_in(matter, ["facts", "eventEndDate"]))
  end

  defp resolve_transition_start_ms(matter, answer, timezone) do
    facts = matter["facts"] || %{}

    cond do
      facts["eventType"] == "outOfOffice" ->
        nil

      ProactiveAttentionSource.confirmed_calendar_matter?(matter) and
          not ProactiveAttentionSource.all_day_calendar_event?(matter) ->
        case SalixStore.ProactiveKernel.calendar_start_ms(facts) do
          {:ok, start_ms} when is_integer(start_ms) -> start_ms
          _ -> parse_iso_datetime_ms(answer["eventAt"], timezone)
        end

      true ->
        parse_iso_datetime_ms(answer["eventAt"], timezone)
    end
  end

  # Wakes 3 hours before a timed departure, pulling early-morning departures
  # (whose 3h lead lands inside 22:00-09:00 local night quiet hours) back to
  # 20:00 local the evening before so the owner gets boarding details before
  # bed rather than after takeoff. Only applied when a member timezone is known
  # (including explicit `"Etc/UTC"`).
  defp transition_wake_target_ms(start_ms, timezone) when is_integer(start_ms) do
    ideal_ms = start_ms - @transition_lead_ms

    if has_timezone?(timezone) do
      tz = normalize_tz(timezone)
      ideal_local = ideal_ms |> DateTime.from_unix!(:millisecond) |> shift_to_zone(tz)
      start_local = start_ms |> DateTime.from_unix!(:millisecond) |> shift_to_zone(tz)

      if ideal_local.hour >= @quiet_start_hour or ideal_local.hour < @quiet_end_hour do
        evening_date =
          if start_local.hour < 12,
            do: Date.add(DateTime.to_date(start_local), -1),
            else: DateTime.to_date(ideal_local)

        evening_local = local_datetime(evening_date, @evening_pull_hour, tz)

        case DateTime.shift_zone(evening_local, "Etc/UTC") do
          {:ok, utc} -> DateTime.to_unix(utc, :millisecond)
          _ -> ideal_ms
        end
      else
        ideal_ms
      end
    else
      ideal_ms
    end
  end

  defp morning_wake_ms(%Date{} = date, now_ms, timezone) do
    tz = normalize_tz(timezone)
    local = local_datetime(date, @quiet_end_hour, tz)

    case DateTime.shift_zone(local, "Etc/UTC") do
      {:ok, utc} -> bound_wake_ms(DateTime.to_unix(utc, :millisecond), now_ms)
      _ -> nil
    end
  end

  defp morning_wake_ms(_date, _now_ms, _timezone), do: nil

  defp bound_wake_ms(wake_ms, now_ms)
       when is_integer(wake_ms) and wake_ms > now_ms and wake_ms <= now_ms + @max_wake_ahead_ms,
       do: wake_ms

  defp bound_wake_ms(_wake_ms, _now_ms), do: nil

  defp date_before_today?(%Date{} = date, now_ms, timezone) do
    today = local_date(DateTime.from_unix!(now_ms, :millisecond), timezone)
    Date.compare(date, today) == :lt
  end

  defp date_before_today?(_date, _now_ms, _timezone), do: false

  defp fresh_arrival?(matter, %DateTime{} = now) do
    now_ms = DateTime.to_unix(now, :millisecond)

    case ProactiveAttentionSource.age_from(matter) || parse_arrival_dt(matter["arrivedAt"]) do
      %DateTime{} = at ->
        now_ms - DateTime.to_unix(at, :millisecond) <= @fresh_window_ms

      _ ->
        true
    end
  end

  defp parse_arrival_dt(%DateTime{} = dt), do: dt

  defp parse_arrival_dt(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_arrival_dt(_other), do: nil

  defp parse_iso_date(iso) when is_binary(iso) do
    case Date.from_iso8601(String.trim(iso)) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp parse_iso_date(_other), do: nil

  defp parse_iso_datetime_ms(iso, timezone) when is_binary(iso) do
    trimmed = String.trim(iso)

    case DateTime.from_iso8601(trimmed) do
      {:ok, dt, _offset} ->
        DateTime.to_unix(dt, :millisecond)

      _ ->
        parse_naive_datetime_ms(trimmed, timezone)
    end
  end

  defp parse_iso_datetime_ms(_other, _timezone), do: nil

  defp parse_naive_datetime_ms(trimmed, timezone) do
    normalized =
      if Regex.match?(~r/^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}$/, trimmed),
        do: trimmed <> ":00",
        else: trimmed

    with {:ok, naive} <- NaiveDateTime.from_iso8601(normalized),
         %DateTime{} = local <- local_from_naive(naive, normalize_tz(timezone)),
         {:ok, utc} <- DateTime.shift_zone(local, "Etc/UTC") do
      DateTime.to_unix(utc, :millisecond)
    else
      _ -> nil
    end
  end

  defp local_from_naive(%NaiveDateTime{} = naive, tz) do
    case DateTime.from_naive(naive, tz) do
      {:ok, dt} -> dt
      {:ambiguous, dt, _} -> dt
      {:gap, _before, after_dt} -> after_dt
      _ -> DateTime.from_naive!(naive, "Etc/UTC")
    end
  end

  defp local_date(%DateTime{} = dt, timezone) do
    dt |> shift_to_zone(normalize_tz(timezone)) |> DateTime.to_date()
  end

  defp shift_to_zone(%DateTime{} = dt, tz) do
    case DateTime.shift_zone(dt, tz) do
      {:ok, local} -> local
      _ -> dt
    end
  end

  defp local_datetime(%Date{} = date, hour, tz) do
    time = Time.new!(hour, 0, 0)

    case DateTime.new(date, time, tz) do
      {:ok, dt} -> dt
      {:ambiguous, dt, _} -> dt
      {:gap, _before, after_dt} -> after_dt
      _ -> DateTime.new!(date, time, "Etc/UTC")
    end
  end

  defp has_timezone?(tz) when is_binary(tz), do: String.trim(tz) != ""
  defp has_timezone?(_tz), do: false

  defp normalize_tz(tz) when is_binary(tz) do
    trimmed = String.trim(tz)
    if trimmed == "", do: "Etc/UTC", else: trimmed
  end

  defp normalize_tz(_tz), do: "Etc/UTC"

  defp non_blank_binary?(value) when is_binary(value), do: String.trim(value) != ""
  defp non_blank_binary?(_value), do: false
end
