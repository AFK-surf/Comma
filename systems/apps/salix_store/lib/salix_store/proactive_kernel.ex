defmodule SalixStore.ProactiveKernel do
  @moduledoc """
  Pure state-lattice, anchor-equivalence, sensor-gating and bounded-deferral
  kernel shared by Comma proactive consumers and Bridge For Teams daily briefs.

  All inputs and outputs use plain terms (maps, lists, tuples, atoms, integers,
  booleans, binaries and `MapSet`) with no I/O, database access or clock reads,
  matching the verified-kernel data boundary.
  """

  @default_shared_limit 6
  @default_related_limit 4
  @default_related_bytes 300
  @default_burst_threshold 3
  @default_quiet_threshold_bp 9_000
  @default_recall_threshold_bp 2_500
  @default_lead_ms 60 * 60 * 1000
  @default_meeting_buffer_ms 2 * 60 * 1000
  @default_max_meeting_defer_ms 2 * 60 * 60 * 1000
  @max_meeting_duration_ms 8 * 60 * 60 * 1000
  @default_max_mine 40

  @issue_ref ~r/(?<![&\w\/])#(\d{2,7})\b/
  @item_ref ~r/\b(m\d+)\b/

  # ---------------------------------------------------------------------------
  # 1. Anchor extraction and two-tier equivalence grouping
  # ---------------------------------------------------------------------------

  defp patterns do
    [
      {"github", ~r<github\.com/([\w.-]+/[\w.-]+)/(?:pull|issues)/(\d+)>},
      {"github-run", ~r<github\.com/([\w.-]+/[\w.-]+)/actions/runs/(\d+)>},
      {"linear", ~r<linear\.app/[\w.-]+/issue/([A-Z][A-Z0-9]+-\d+)>},
      {"notion", ~r<notion\.so/(?:[\w.-]+/)*[\w-]*?([0-9a-f]{32})>},
      {"drive", ~r<docs\.google\.com/\w+/d/([\w-]{20,})>},
      {"drive", ~r<drive\.google\.com/file/d/([\w-]{20,})>},
      {"slack", ~r<archives/([CDG][A-Z0-9]+)/p\d+\?thread_ts=([\d.]+)>},
      {"email", ~r<[\w.+-]+@[\w-]+(?:\.[\w-]+)+>}
    ]
  end

  @doc """
  Extracts canonical object and sender keys named in `item`'s URL, title or
  excerpt. A root Slack message permalink (`archives/C.../p<16-digit-ts>`) also
  yields its `slack:<channel>/<ts>` thread anchor so replies in its thread join
  the root message.
  """
  def keys(item) when is_map(item) do
    text = item_text(item)

    scanned =
      for {kind, pattern} <- patterns(),
          match <- Regex.scan(pattern, text),
          into: MapSet.new(),
          do: kind <> ":" <> format_key(kind, match)

    Enum.reduce(slack_root_keys(text), scanned, &MapSet.put(&2, &1))
  end

  @doc "Strong resource anchors (`slack:`, `github:`, `linear:`, `notion:`, `drive:`), excluding shared email addresses."
  def strong_keys(item_or_keys) do
    set = if is_struct(item_or_keys, MapSet), do: item_or_keys, else: keys(item_or_keys)
    MapSet.filter(set, &(not weak_key?(&1)))
  end

  defp weak_key?(key), do: String.starts_with?(key, "email:")

  defp slack_root_keys(text) do
    for [whole, channel, digits] <-
          Regex.scan(~r<archives/([CDG][A-Z0-9]+)/p(\d+)(?!\?thread_ts=)>, text),
        not String.contains?(whole, "thread_ts="),
        byte_size(digits) > 6,
        {seconds, micros} = String.split_at(digits, -6),
        do: "slack:#{channel}/#{seconds}.#{micros}"
  end

  defp item_text(item) do
    Enum.map_join(
      [item["url"], item["title"], item["excerpt"], item["what"], item["summary"]],
      "\n",
      &(&1 || "")
    )
  end

  defp format_key("email", [address]), do: String.downcase(address)
  defp format_key(_kind, [_whole | parts]), do: Enum.join(parts, "/")

  @doc """
  Groups candidate items into matters by equivalence class.

  Strong resource keys always join regardless of count, so a busy Slack thread
  or pull request never splits into separate matters above `@shared_limit`.
  Weak `email:` keys shared by more than `:shared_limit` arrivals are dropped as
  notification senders, and never join two items that carry disjoint strong
  resource identities.
  """
  def group_candidates(items, opts \\ []) when is_list(items) do
    shared_limit = Keyword.get(opts, :shared_limit, @default_shared_limit)
    related_limit = Keyword.get(opts, :related_limit, @default_related_limit)
    related_bytes = Keyword.get(opts, :related_bytes, @default_related_bytes)

    indexed = Enum.with_index(items)

    # Partition by trust tier so untrusted/junk arrivals can never merge into,
    # taint, or hijack the lead of a trusted matter via shared URLs or emails.
    {untrusted_indexed, trusted_indexed} =
      Enum.split_with(indexed, fn {item, _idx} -> untrusted_candidate?(item) end)

    grouped =
      group_partition(trusted_indexed, shared_limit, related_limit, related_bytes) ++
        group_partition(untrusted_indexed, shared_limit, related_limit, related_bytes)

    grouped
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp untrusted_candidate?(%{"relationship" => "in_your_junk_folder"}), do: true
  defp untrusted_candidate?(%{"facts" => %{"trust" => "untrusted"}}), do: true
  defp untrusted_candidate?(_item), do: false

  defp group_partition([], _shared_limit, _related_limit, _related_bytes), do: []

  defp group_partition(indexed, shared_limit, related_limit, related_bytes) do
    keyed =
      Enum.map(indexed, fn {item, index} ->
        all = keys(item)
        strong = strong_keys(all)
        weak = MapSet.difference(all, strong)
        {index, strong, weak}
      end)

    common_weak =
      keyed
      |> Enum.flat_map(fn {_index, _strong, weak} -> MapSet.to_list(weak) end)
      |> Enum.frequencies()
      |> Enum.filter(fn {_key, count} -> count > shared_limit end)
      |> MapSet.new(&elem(&1, 0))

    keyed =
      Enum.map(keyed, fn {index, strong, weak} ->
        {index, strong, MapSet.difference(weak, common_weak)}
      end)

    # Pass 1: union strictly on shared strong resource keys so strong-anchored
    # components have fixed, order-independent resource identities.
    {parents, comp_strong} =
      Enum.reduce(keyed, {%{}, %{}}, fn {index, strong, _weak}, {parents, comp_strong} ->
        parents = Map.put_new(parents, index, index)
        comp_strong = Map.put_new(comp_strong, index, strong)

        Enum.reduce(keyed, {parents, comp_strong}, fn {other, o_strong, _o_weak}, {p, cs} ->
          if other < index and not MapSet.disjoint?(strong, o_strong) do
            union_with_strong(p, cs, index, other)
          else
            {p, cs}
          end
        end)
      end)

    # Weak keys that touch >= 2 distinct strong Pass-1 components span multiple
    # resources (e.g. a shared reviewer email across distinct PRs) and must not
    # bridge those components through anchorless items.
    cross_anchor_weak =
      keyed
      |> Enum.reduce(%{}, fn {index, _strong, weak}, acc ->
        r = root(parents, index)

        if MapSet.size(Map.get(comp_strong, r, MapSet.new())) > 0 do
          Enum.reduce(weak, acc, fn w, m ->
            Map.update(m, w, MapSet.new([r]), &MapSet.put(&1, r))
          end)
        else
          acc
        end
      end)
      |> Enum.filter(fn {_w, roots} -> MapSet.size(roots) > 1 end)
      |> MapSet.new(&elem(&1, 0))

    keyed =
      Enum.map(keyed, fn {index, strong, weak} ->
        {index, strong, MapSet.difference(weak, cross_anchor_weak)}
      end)

    # Pass 2: union on remaining weak keys only when the resulting component
    # merge never joins two components that carry disjoint strong identities.
    {parents, _comp_strong} =
      Enum.reduce(keyed, {parents, comp_strong}, fn {index, _strong, weak}, acc ->
        Enum.reduce(keyed, acc, fn {other, _o_strong, o_weak}, {p, cs} ->
          if other < index and not MapSet.disjoint?(weak, o_weak) do
            r1 = root(p, index)
            r2 = root(p, other)
            s1 = Map.get(cs, r1, MapSet.new())
            s2 = Map.get(cs, r2, MapSet.new())

            if r1 != r2 and strong_compatible?(s1, s2),
              do: union_with_strong(p, cs, r1, r2),
              else: {p, cs}
          else
            {p, cs}
          end
        end)
      end)

    indexed
    |> Enum.group_by(fn {_item, index} -> root(parents, index) end)
    |> Enum.map(fn {root_idx, members} ->
      {root_idx, build_matter(Enum.map(members, &elem(&1, 0)), related_limit, related_bytes)}
    end)
  end

  @doc "Every member item of the grouped `matters`."
  def items_of(matters) when is_list(matters),
    do: Enum.flat_map(matters, &(&1["members"] || [&1]))

  @doc """
  Coalesces automated template bursts of at least `:burst_threshold` (default `3`)
  matters that share the same `(source_bucket, normalized_template_signature)`.

  Only `github-run:` workflow bursts on the same repository and anchorless
  automated sender/template alerts are eligible. Matters naming distinct pull
  requests or issues (`github:`), Linear issues (`linear:`), Notion pages
  (`notion:`), Drive files (`drive:`) or Slack threads (`slack:`) never merge.
  """
  def coalesce_bursts(matters, opts \\ [])

  def coalesce_bursts(matters, opts) when is_list(matters) do
    burst_threshold = max(Keyword.get(opts, :burst_threshold, @default_burst_threshold), 2)
    related_limit = Keyword.get(opts, :related_limit, @default_related_limit)
    related_bytes = Keyword.get(opts, :related_bytes, @default_related_bytes)

    tagged =
      matters
      |> Enum.with_index()
      |> Enum.map(fn {matter, idx} -> {matter, idx, burst_signature(matter)} end)

    sig_counts =
      tagged
      |> Enum.reject(&(elem(&1, 2) == :none))
      |> Enum.frequencies_by(&elem(&1, 2))

    {burst_groups, singles} =
      Enum.split_with(tagged, fn {_matter, _idx, sig} ->
        sig != :none and Map.get(sig_counts, sig, 0) >= burst_threshold
      end)

    coalesced =
      burst_groups
      |> Enum.group_by(&elem(&1, 2))
      |> Enum.map(fn {_sig, entries} ->
        first_idx = entries |> Enum.map(&elem(&1, 1)) |> Enum.min()
        all_members = entries |> Enum.map(&elem(&1, 0)) |> items_of()

        merged =
          all_members
          |> build_matter(related_limit, related_bytes)
          |> Map.put("burst_count", length(all_members))

        {first_idx, merged}
      end)

    kept_singles = Enum.map(singles, fn {matter, idx, _sig} -> {idx, matter} end)

    (coalesced ++ kept_singles)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  def coalesce_bursts(_matters, _opts), do: []

  defp burst_signature(matter) when is_map(matter) do
    members = matter["members"] || [matter]
    all_keys = Enum.reduce(members, keys(matter), &MapSet.union(&2, keys(&1)))
    strong = strong_keys(all_keys)
    bucket = to_string(matter["toolkit"] || matter["source"] || matter["app"] || "")

    cond do
      direct_human_relation?(matter) or Enum.any?(members, &direct_human_relation?/1) ->
        :none

      MapSet.size(strong) > 0 ->
        if Enum.all?(strong, &String.starts_with?(&1, "github-run:")) do
          repos =
            strong
            |> Enum.map(fn "github-run:" <> rest ->
              rest |> String.split("/") |> Enum.take(2) |> Enum.join("/")
            end)
            |> Enum.uniq()

          case repos do
            [repo] when repo != "" ->
              raw =
                matter["title"] || matter["what"] || matter["summary"] || matter["excerpt"] || ""

              norm = normalize_burst_template(raw)
              {:github_run, bucket, repo, if(norm == "", do: "workflow", else: norm)}

            _ ->
              :none
          end
        else
          :none
        end

      true ->
        sender = burst_sender(matter, all_keys)
        title = matter["title"] || ""
        norm = normalize_burst_template(title)

        if sender != nil and norm != "" do
          {:template_alert, bucket, sender, norm}
        else
          :none
        end
    end
  end

  defp burst_signature(_other), do: :none

  defp direct_human_relation?(matter) do
    rel = matter["relationship"] || get_in(matter, ["facts", "memberRelation"])
    rel in ["mentioned_you", "direct_message_to_you"]
  end

  defp burst_sender(matter, all_keys) do
    explicit =
      matter["sender"] ||
        get_in(matter, ["facts", "sender"]) ||
        get_in(matter, ["facts", "from"]) ||
        get_in(matter, ["facts", "bot_id"])

    cond do
      is_binary(explicit) and String.trim(explicit) != "" ->
        {:sender, explicit |> String.trim() |> String.downcase()}

      true ->
        emails = all_keys |> Enum.filter(&String.starts_with?(&1, "email:")) |> Enum.sort()
        if emails != [], do: {:emails, emails}, else: nil
    end
  end

  defp normalize_burst_template(text) when is_binary(text) do
    text
    |> String.downcase()
    |> String.replace(~r<https?://\S+>, " ")
    |> String.replace(
      ~r/\b\d{4}-\d{2}-\d{2}(?:t\d{2}:\d{2}(?::\d{2})?(?:\.\d+)?(?:z|[+-]\d{2}:?\d{2})?)?\b/,
      " "
    )
    |> String.replace(~r/\b[0-9a-f]{7,40}\b/, "#hex")
    |> String.replace(~r/#?\d+/, "#n")
    |> String.replace(~r/[\s\p{P}]+/u, " ")
    |> String.trim()
  end

  defp normalize_burst_template(_other), do: ""

  defp strong_compatible?(s1, s2) do
    MapSet.size(s1) == 0 or MapSet.size(s2) == 0 or not MapSet.disjoint?(s1, s2)
  end

  defp union_with_strong(parents, comp_strong, a, b) do
    ra = root(parents, a)
    rb = root(parents, b)

    if ra == rb do
      {parents, comp_strong}
    else
      {keep, drop} = if ra < rb, do: {ra, rb}, else: {rb, ra}

      merged =
        MapSet.union(
          Map.get(comp_strong, keep, MapSet.new()),
          Map.get(comp_strong, drop, MapSet.new())
        )

      {Map.put(parents, drop, keep), Map.put(comp_strong, keep, merged)}
    end
  end

  defp build_matter([item], _related_limit, _related_bytes),
    do: Map.put(item, "members", [item])

  defp build_matter(items, related_limit, related_bytes) do
    lead =
      items
      |> Enum.with_index()
      |> Enum.max_by(fn {item, index} -> {item_ts(item), index} end)
      |> elem(0)

    related =
      for item <- items, item != lead do
        %{
          "title" => item["title"],
          "excerpt" => String.slice(item["excerpt"] || "", 0, related_bytes)
        }
        |> Map.reject(fn {_key, value} -> value in [nil, ""] end)
      end

    lead
    |> Map.put("members", items)
    |> Map.put("related", Enum.take(related, related_limit))
  end

  defp item_ts(%{"facts" => %{} = facts}) do
    cond do
      is_binary(facts["ts"]) ->
        case Float.parse(facts["ts"]) do
          {value, _} -> value
          :error -> parse_iso_unix(facts)
        end

      true ->
        parse_iso_unix(facts)
    end
  end

  defp item_ts(_item), do: 0.0

  defp parse_iso_unix(facts) do
    ~w(occurredAt messageTimestamp updated_at updatedAt modifiedTime start)
    |> Enum.find_value(0.0, fn key ->
      case facts[key] do
        iso when is_binary(iso) ->
          case DateTime.from_iso8601(iso) do
            {:ok, dt, _} -> DateTime.to_unix(dt, :microsecond) / 1_000_000
            _ -> nil
          end

        _ ->
          nil
      end
    end)
  end

  defp root(parents, index) do
    case parents[index] do
      ^index -> index
      parent -> root(parents, parent)
    end
  end

  @doc """
  Whether two entries or descriptions name the same underlying matter by strong
  resource anchor, `#number` reference set (without conflicting repo anchors),
  or normalized text.
  """
  def same_matter?(a, b) when is_map(a) and is_map(b) do
    sa = strong_keys(a)
    sb = strong_keys(b)

    cond do
      not MapSet.disjoint?(sa, sb) ->
        true

      MapSet.size(sa) > 0 and MapSet.size(sb) > 0 ->
        false

      true ->
        ta = primary_label(a)
        tb = primary_label(b)
        na = normalize_text(ta)
        nb = normalize_text(tb)

        (na != "" and na == nb) or
          (issue_numbers(ta) != [] and issue_numbers(ta) == issue_numbers(tb))
    end
  end

  def same_matter?(a, b) when is_binary(a) and is_binary(b),
    do: same_matter?(%{"what" => a}, %{"what" => b})

  def same_matter?(_a, _b), do: false

  defp primary_label(map), do: map["what"] || map["summary"] || map["title"] || ""

  @doc false
  def normalize_text(text) when is_binary(text),
    do: text |> String.downcase() |> String.replace(~r/[\s\p{P}]+/u, "")

  def normalize_text(_other), do: ""

  @doc false
  def issue_numbers(text) when is_binary(text) do
    @issue_ref
    |> Regex.scan(text, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.sort()
  end

  def issue_numbers(_other), do: []

  # ---------------------------------------------------------------------------
  # 2. Pure View Projections & Calibrated Jev Gate
  # ---------------------------------------------------------------------------

  @doc """
  Whether a pooled `MemberSourceItem`'s recorded `attention` outcome remains
  eligible for Routine candidate selection.

  Items already settled as `resolved`, `dismissed`, `duplicate`, `reference` or
  unowned (`subscribed` / `none`) at their current evidence fingerprint are
  excluded so Routine never re-recommends closed work. When source text changes,
  collection resets `attention` to `nil`, admitting the new version again.
  """
  def routine_candidate?(nil), do: true

  def routine_candidate?(attention) when is_map(attention) do
    outcome = attention["outcome"]
    role = attention["role"]
    link = get_in(attention, ["assessment", "link"])

    outcome not in ~w(resolved dismissed duplicate) and
      role != "reference" and
      link not in ~w(subscribed none)
  end

  def routine_candidate?(_other), do: true

  @doc """
  Asymmetric threshold gate for `SalixAgent.Decide` (`Jev`) System-1 outputs.

  - `:quiet` / `"quiet"` short-circuits only when `probability_bp` meets
    `:quiet_threshold_bp` (default `9_000` = 90%); anything lower escalates to
    the full model so uncertain items are never silently dropped.
  - `:recall` mode promotes edge candidates whenever `probability_bp` meets
    `:recall_threshold_bp` (default `2_500` = 25%).
  """
  def gate_jev_decision(attrs) when is_map(attrs) do
    mode = Map.get(attrs, :mode, attrs["mode"] || :screen)
    choice = Map.get(attrs, :choice, attrs["choice"])
    prob_bp = Map.get(attrs, :probability_bp, attrs["probability_bp"] || 0)

    case mode do
      :recall ->
        threshold = Map.get(attrs, :recall_threshold_bp, @default_recall_threshold_bp)
        if is_integer(prob_bp) and prob_bp >= threshold, do: :promote, else: :drop

      _screen ->
        threshold = Map.get(attrs, :quiet_threshold_bp, @default_quiet_threshold_bp)
        quiet_choice? = choice in [:quiet, "quiet", :irrelevant, "irrelevant"]
        prob = if is_integer(prob_bp), do: prob_bp, else: 0
        raw_threshold = if is_integer(threshold), do: threshold, else: @default_quiet_threshold_bp

        SalixVerifiedKernel.Proactive.gate_jev(quiet_choice?, prob, raw_threshold)
    end
  end

  @doc """
  Verified active-worker strong-anchor absorption: returns `true` iff a passive
  arrival (`direct_human? == false`, `code_hint? == false`, `incomplete? == false`)
  shares at least one strong resource anchor with an active `in_progress` station
  worker.
  """
  def absorb_by_worker?(direct_human?, code_hint?, incomplete?, item_anchors, worker_anchors) do
    SalixVerifiedKernel.Proactive.absorb_by_worker?(
      direct_human?,
      code_hint?,
      incomplete?,
      Enum.to_list(item_anchors),
      Enum.to_list(worker_anchors)
    )
  end

  @doc """
  Verified meeting busy-window bypass for `:code` and `:reserve` pools.
  """
  def effective_busy_until(pool, meeting_busy_until_ms)
      when pool in [:ordinary, :reserve, :code] do
    SalixVerifiedKernel.Proactive.effective_busy_until(pool, meeting_busy_until_ms)
  end

  @doc """
  Verified station-task stop state machine step (`SalixVerifiedKernel.Proactive.step_stop/4`).
  """
  def step_station_stop(track, phase, at_ms, since_ms) do
    SalixVerifiedKernel.Proactive.step_stop(track, phase, at_ms, since_ms)
  end

  @doc """
  Verified station-task Router reply absorption (`SalixVerifiedKernel.Proactive.router_replied/1`).
  """
  def station_router_replied(track) do
    SalixVerifiedKernel.Proactive.router_replied(track)
  end

  @doc """
  Monotonic status transition for `Comma.OpenThreads` updates.

  An owner-corrected thread keeps its status. An uncorrected `"resolved"` thread
  reopens only when `incoming_evidence_at` is strictly newer than
  `current_evidence_at`, preventing older or retried batches from resurrecting
  closed threads.
  """
  def merge_thread_status(current_status, _current_at, true, _incoming_status, _incoming_at),
    do: current_status

  def merge_thread_status("dismissed", _current_at, _corrected?, _incoming_status, _incoming_at),
    do: "dismissed"

  def merge_thread_status(
        "resolved",
        %DateTime{} = current_at,
        false,
        "open",
        %DateTime{} = incoming_at
      ) do
    if DateTime.compare(incoming_at, current_at) == :gt, do: "open", else: "resolved"
  end

  def merge_thread_status(_current_status, _current_at, false, incoming_status, _incoming_at)
      when incoming_status in ~w(open resolved),
      do: incoming_status

  def merge_thread_status(
        current_status,
        _current_at,
        _corrected?,
        _incoming_status,
        _incoming_at
      ),
      do: current_status

  # ---------------------------------------------------------------------------
  # 4. Bounded Deferral & Deadline Liveness Scheduler
  # ---------------------------------------------------------------------------

  @doc """
  Inspects normalized calendar events and returns `{:busy, busy_until_ms}` when
  one or more live meetings cover `now_ms`, or `:free` otherwise.

  Ignores cancelled or declined events, all-day / OOO blocks (`allDay == true`,
  date-only strings without `"T"`, or duration `>= 8` hours), and events not
  covering `now_ms`. Caps deferral at `now_ms + :max_defer_ms` (default 2 hours)
  with `:buffer_ms` (default 2 minutes) added after meeting end.
  """
  def active_meeting_end_ms(events, now_ms, opts \\ [])

  def active_meeting_end_ms(events, now_ms, opts) when is_list(events) and is_integer(now_ms) do
    buffer_ms = max(Keyword.get(opts, :buffer_ms, @default_meeting_buffer_ms), 0)
    max_defer_ms = max(Keyword.get(opts, :max_defer_ms, @default_max_meeting_defer_ms), 1)

    active_ends =
      for event <- events,
          {:ok, end_ms} <- [active_event_end_ms(event, now_ms)],
          do: end_ms

    case active_ends do
      [] ->
        :free

      ends ->
        max_end_ms = Enum.max(ends)
        {:busy, min(max_end_ms + buffer_ms, now_ms + max_defer_ms)}
    end
  end

  def active_meeting_end_ms(_events, _now_ms, _opts), do: :free

  @default_prep_min_lead_ms 5 * 60 * 1000
  @default_prep_max_lead_ms 35 * 60 * 1000

  @doc """
  Selects upcoming non-cancelled, non-declined, non-all-day, non-solo meetings
  starting within `[now_ms + :min_lead_ms, now_ms + :max_lead_ms]` (default
  5 to 35 minutes from now), sorted by earliest start time.

  Solo calendar holds (`attendeeCount == 0`, or empty `attendees` list when
  present) are excluded deterministically so personal focus blocks never wake
  the pre-meeting screening.
  """
  def upcoming_meetings(events, now_ms, opts \\ [])

  def upcoming_meetings(events, now_ms, opts) when is_list(events) and is_integer(now_ms) do
    min_lead_ms = max(Keyword.get(opts, :min_lead_ms, @default_prep_min_lead_ms), 0)
    max_lead_ms = max(Keyword.get(opts, :max_lead_ms, @default_prep_max_lead_ms), min_lead_ms + 1)

    events
    |> Enum.flat_map(fn event ->
      case upcoming_event_window(event, now_ms, min_lead_ms, max_lead_ms) do
        {:ok, start_ms, end_ms} ->
          [
            %{
              event: event,
              start_ms: start_ms,
              end_ms: end_ms,
              starts_in_min: max(div(start_ms - now_ms, 60_000), 1)
            }
          ]

        :ignore ->
          []
      end
    end)
    |> Enum.sort_by(& &1.start_ms)
  end

  def upcoming_meetings(_events, _now_ms, _opts), do: []

  @doc """
  Parses a non-all-day calendar event's `start` bound into Unix milliseconds
  (`{:ok, start_ms}`), returning `:all_day` or `:error` otherwise.
  """
  def calendar_start_ms(event) when is_map(event) do
    parse_calendar_bound(event_field(event, "start", :start))
  end

  def calendar_start_ms(_event), do: :error

  defp upcoming_event_window(event, now_ms, min_lead_ms, max_lead_ms) when is_map(event) do
    status = event_field(event, "status", :status)
    cancelled? = status == "cancelled" or event_field(event, "isCancelled", :isCancelled) == true
    declined? = event_field(event, "responseStatus", :responseStatus) == "declined"

    all_day? =
      event_field(event, "allDay", :allDay) == true or
        event_field(event, "isAllDay", :isAllDay) == true

    with false <- cancelled? or declined? or all_day?,
         false <- solo_event?(event),
         {:ok, start_ms} <- parse_calendar_bound(event_field(event, "start", :start)),
         {:ok, end_ms} <- parse_calendar_bound(event_field(event, "end", :end)),
         duration_ms = end_ms - start_ms,
         true <- duration_ms > 0 and duration_ms < @max_meeting_duration_ms,
         lead_ms = start_ms - now_ms,
         true <- lead_ms >= min_lead_ms and lead_ms <= max_lead_ms do
      {:ok, start_ms, end_ms}
    else
      _ -> :ignore
    end
  end

  defp upcoming_event_window(_event, _now_ms, _min_lead_ms, _max_lead_ms), do: :ignore

  defp solo_event?(event) do
    count = event_field(event, "attendeeCount", :attendeeCount)
    attendees = event_field(event, "attendees", :attendees)

    cond do
      is_integer(count) -> count <= 0
      is_list(attendees) -> attendees == []
      true -> true
    end
  end

  defp active_event_end_ms(event, now_ms) when is_map(event) do
    status = event_field(event, "status", :status)
    cancelled? = status == "cancelled" or event_field(event, "isCancelled", :isCancelled) == true
    declined? = event_field(event, "responseStatus", :responseStatus) == "declined"

    all_day? =
      event_field(event, "allDay", :allDay) == true or
        event_field(event, "isAllDay", :isAllDay) == true

    with false <- cancelled? or declined? or all_day?,
         {:ok, start_ms} <- parse_calendar_bound(event_field(event, "start", :start)),
         {:ok, end_ms} <- parse_calendar_bound(event_field(event, "end", :end)),
         duration_ms = end_ms - start_ms,
         true <- duration_ms > 0 and duration_ms < @max_meeting_duration_ms,
         true <- start_ms <= now_ms and end_ms > now_ms do
      {:ok, end_ms}
    else
      _ -> :ignore
    end
  end

  defp active_event_end_ms(_event, _now_ms), do: :ignore

  defp event_field(map, str_key, atom_key) do
    if Map.has_key?(map, str_key), do: Map.get(map, str_key), else: Map.get(map, atom_key)
  end

  defp parse_calendar_bound(ms) when is_integer(ms), do: {:ok, ms}

  defp parse_calendar_bound(%{} = map) do
    date = event_field(map, "date", :date)
    dt = event_field(map, "dateTime", :dateTime)
    tz = event_field(map, "timeZone", :timeZone)

    if is_binary(date) and is_nil(dt) do
      :all_day
    else
      parse_calendar_iso(dt, tz)
    end
  end

  defp parse_calendar_bound(str) when is_binary(str), do: parse_calendar_iso(str, nil)
  defp parse_calendar_bound(_other), do: :error

  defp parse_calendar_iso(str, tz) when is_binary(str) do
    if not String.contains?(str, "T") do
      :all_day
    else
      case DateTime.from_iso8601(str) do
        {:ok, dt, _offset} ->
          {:ok, DateTime.to_unix(dt, :millisecond)}

        {:error, _} ->
          case NaiveDateTime.from_iso8601(str) do
            {:ok, ndt} when tz in [nil, "", "UTC", "Etc/UTC"] ->
              {:ok, ndt |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond)}

            {:ok, ndt} when is_binary(tz) ->
              case DateTime.from_naive(ndt, tz) do
                {:ok, dt} -> {:ok, DateTime.to_unix(dt, :millisecond)}
                _ -> :error
              end

            _ ->
              :error
          end
      end
    end
  end

  defp parse_calendar_iso(_other, _tz), do: :error

  @doc """
  Computes `{next_at, due_at}` (Unix milliseconds) when an actionable or waiting
  matter is deferred behind closed budgets or busy windows.

  Guarantees:
  - `next_at > now_ms`;
  - For an `"act"` matter whose due time enters the reserve window before the
    closed pool reopens (`now_ms < reserve_window_at < opens_at`), `next_at`
    wakes at `reserve_window_at` so the matter can spend the reserve on time;
  - `due_at` wakes at `reserve_window_at`, else at `due_ms - lead_ms` when still
    ahead of `now_ms`, else at `due_ms` when still ahead of `now_ms`.
  """
  def schedule_deferral(attrs, now_ms) when is_map(attrs) and is_integer(now_ms) do
    opens_at = Map.get(attrs, :opens_at, now_ms + 1)
    busy_until_ms = Map.get(attrs, :busy_until_ms)
    role = Map.get(attrs, :role, "act")
    due_ms = Map.get(attrs, :due_ms)
    reserve_window_at = Map.get(attrs, :reserve_window_at)
    lead_ms = Map.get(attrs, :lead_ms, @default_lead_ms)

    {next_at, due_wake} =
      SalixVerifiedKernel.Proactive.schedule_deferral(
        if(is_integer(opens_at), do: opens_at, else: now_ms + 1),
        now_ms,
        if(is_integer(lead_ms), do: lead_ms, else: @default_lead_ms),
        if(is_integer(busy_until_ms), do: busy_until_ms, else: nil),
        if(is_integer(due_ms), do: due_ms, else: nil),
        if(is_integer(reserve_window_at), do: reserve_window_at, else: nil),
        role in ["act", :act]
      )

    %{next_at: next_at, due_at: due_wake}
  end

  # ---------------------------------------------------------------------------
  # 5. Daily Brief Obligation Ledger Reconciliation
  # ---------------------------------------------------------------------------

  @doc """
  Reconciles the `:mine` obligation list produced by the daily brief model
  against prior open `followups`, `closed` tombstones, live `issues`/`my_prs`
  terminal states, and `items` completeness markers (`only_mine`).

  Enforces four invariants:
  1. Completeness gate: brand-new obligations waiting on the member (`owner` is
     `"me"` or `kind` in `["asked", "decide"]`) whose cited message refs come
     exclusively from `only_mine` partial reads are dropped;
  2. Anti-resurrection: open entries not in `followups` that match a `closed`
     tombstone are dropped unless they cite a fresh non-`earlier`, non-`only_mine`
     message ref from the current window;
  3. Truth dominance: open entries whose named `#number` PR/issue anchors are
     all terminal (`merged` or `closed`) in `issues` or `my_prs` and that cite
     no fresh `to_me` ask settle as `"done (<state>)"`;
  4. No silent drop: open `followups` omitted by the model remain in the list
     with `evidence` cleared.
  """
  def reconcile_brief_mine(listed, context) when is_list(listed) and is_map(context) do
    followups = List.wrap(context["followups"])
    closed = List.wrap(context["closed"])
    items_by_ref = Map.new(List.wrap(context["items"]), &{&1["ref"], &1})
    only_mine_channels = only_mine_channels(List.wrap(context["items"]))
    terminal_issues = terminal_issue_map(context)
    max_items = Map.get(context, "max", @default_max_mine)

    checked =
      listed
      |> Enum.reject(&partial_invented_ask?(&1, followups, items_by_ref, only_mine_channels))
      |> Enum.reject(&resurrected_closed?(&1, followups, closed, items_by_ref))
      |> Enum.map(&apply_terminal_issue_truth(&1, terminal_issues, items_by_ref))

    open_followups =
      Enum.filter(followups, fn f -> is_map(f) and not done_status?(f["status"]) end)

    missing =
      for followup <- open_followups,
          not Enum.any?(checked, &same_matter?(&1, followup)),
          do: Map.put(followup, "evidence", "")

    if length(checked) + length(missing) <= max_items do
      checked ++ missing
    else
      kept_missing = Enum.take(missing, max_items)
      slots_for_checked = max(max_items - length(kept_missing), 0)

      indexed_checked = Enum.with_index(checked)

      {carried, fresh} =
        Enum.split_with(indexed_checked, fn {entry, _idx} ->
          Enum.any?(open_followups, &same_matter?(entry, &1))
        end)

      kept_carried = Enum.take(carried, slots_for_checked)
      slots_for_fresh = max(slots_for_checked - length(kept_carried), 0)
      kept_fresh = Enum.take(fresh, slots_for_fresh)

      kept_checked =
        (kept_carried ++ kept_fresh)
        |> Enum.sort_by(&elem(&1, 1))
        |> Enum.map(&elem(&1, 0))

      kept_checked ++ kept_missing
    end
  end

  defp done_status?(status) when is_binary(status), do: String.starts_with?(status, "done")
  defp done_status?(_other), do: false

  defp only_mine_channels(items) do
    grouped = Enum.group_by(items, & &1["in"])

    for {channel, list} <- grouped,
        is_binary(channel) and channel != "",
        Enum.all?(list, &(&1["only_mine"] == true)),
        into: MapSet.new(),
        do: channel
  end

  defp partial_invented_ask?(entry, followups, items_by_ref, only_mine_channels) do
    carried? = Enum.any?(followups, &same_matter?(entry, &1))

    me_ask? =
      not done_status?(entry["status"]) and
        (entry["owner"] == "me" or entry["kind"] in ~w(asked decide))

    if carried? or not me_ask? do
      false
    else
      refs = cited_refs(entry["evidence"], items_by_ref)

      cond do
        refs != [] ->
          Enum.all?(refs, &(items_by_ref[&1]["only_mine"] == true))

        is_binary(entry["evidence"]) and entry["evidence"] != "" ->
          Enum.any?(only_mine_channels, &String.contains?(entry["evidence"], &1))

        true ->
          false
      end
    end
  end

  defp resurrected_closed?(entry, followups, closed, items_by_ref) do
    open? = not done_status?(entry["status"])
    carried? = Enum.any?(followups, &same_matter?(entry, &1))
    was_closed? = Enum.any?(closed, &same_matter?(entry, &1))

    if open? and not carried? and was_closed? do
      refs = cited_refs(entry["evidence"], items_by_ref)

      not Enum.any?(refs, fn ref ->
        item = items_by_ref[ref]
        is_map(item) and item["earlier"] != true and item["only_mine"] != true
      end)
    else
      false
    end
  end

  defp apply_terminal_issue_truth(entry, terminal_issues, items_by_ref) do
    nums = issue_numbers((entry["what"] || "") <> " " <> (entry["status"] || ""))
    refs = cited_refs(entry["evidence"], items_by_ref)
    fresh_ask? = Enum.any?(refs, &(items_by_ref[&1]["to_me"] == true))

    if not done_status?(entry["status"]) and nums != [] and not fresh_ask? and
         Enum.all?(nums, &Map.has_key?(terminal_issues, &1)) do
      state = terminal_issues[hd(nums)]
      Map.put(entry, "status", "done (#{state})")
    else
      entry
    end
  end

  defp terminal_issue_map(context) do
    from_issues =
      for %{"ref" => "#" <> num, "state" => state} <- List.wrap(context["issues"]),
          state in ~w(merged closed),
          do: {num, state}

    from_prs =
      for %{"ref" => "#" <> num, "state" => state} <- List.wrap(context["my_prs"]),
          state in ~w(merged closed),
          do: {num, state}

    Map.new(from_issues ++ from_prs)
  end

  defp cited_refs(evidence, items_by_ref) when is_binary(evidence) do
    @item_ref
    |> Regex.scan(evidence, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.filter(&Map.has_key?(items_by_ref, &1))
  end

  defp cited_refs(_other, _items_by_ref), do: []
end
