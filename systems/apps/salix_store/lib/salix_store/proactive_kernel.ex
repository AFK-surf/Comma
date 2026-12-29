defmodule SalixStore.ProactiveKernel do
  @moduledoc """
  Pure state-lattice, anchor-equivalence, sensor-gating and bounded-deferral
  kernel shared by Comma proactive consumers and Bridge For Teams daily briefs.

  Implemented in pure Elixir: all inputs and outputs use plain terms (maps,
  lists, tuples, atoms, integers, booleans, binaries and `MapSet`) with no I/O,
  database access or clock reads.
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
      {"feishu",
       ~r<applink\.feishu\.cn/client/message/open\?[^\s#]*\bid=(om_[A-Za-z0-9_-]{1,128})>},
      {"feishu",
       ~r<feishu\.cn/messenger/(?:(?:thread|message)/)?((?:omt|om)_[A-Za-z0-9_-]{1,128})>},
      {"lark",
       ~r<applink\.larksuite\.com/client/message/open\?[^\s#]*\bid=(om_[A-Za-z0-9_-]{1,128})>},
      {"lark",
       ~r<larksuite\.com/messenger/(?:(?:thread|message)/)?((?:omt|om)_[A-Za-z0-9_-]{1,128})>},
      {"gmail",
       ~r<mail\.google\.com/mail/(?:u/[0-9]+/|\?[^\s#]*authuser=[^\s&#]*[^\s#]*)#(?:inbox|all|sent|starred|snoozed|drafts|imp|label/[^/\s#]+)/([A-Za-z0-9_-]{8,128})>},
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

    scanned
    |> then(&Enum.reduce(slack_root_keys(text), &1, fn k, acc -> MapSet.put(acc, k) end))
    |> then(&Enum.reduce(outlook_url_keys(text), &1, fn k, acc -> MapSet.put(acc, k) end))
  end

  @doc "Strong resource anchors (`slack:`, `github:`, `github-run:`, `linear:`, `notion:`, `drive:`, `feishu:`, `lark:`, `gmail:`, `outlook:`), excluding shared email addresses."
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

  defp outlook_url_keys(text) do
    for [_, encoded] <-
          Regex.scan(
            ~r{outlook\.(?:office|office365|live|cloud)\.(?:com|microsoft)/mail/(?:[A-Za-z0-9_-]+/)*id/([^/\s?#"'<>]+)},
            text
          ),
        decoded = URI.decode(encoded),
        match?({:ok, _}, anchor_from_key("outlook", "outlook:" <> decoded)),
        do: "outlook:" <> decoded
  end

  defp item_text(item) do
    Enum.map_join(
      [
        item["url"],
        item["source_url"],
        item["title"],
        item["subject"],
        item["excerpt"],
        item["what"],
        item["summary"]
      ],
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
    brief_only? = get_in(attention, ["assessment", "scope_brief_only"]) == true

    outcome not in ~w(resolved dismissed duplicate) and
      (brief_only? or (role != "reference" and link not in ~w(subscribed none)))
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
        clamped = raw_threshold |> max(5_000) |> min(10_000)

        if quiet_choice? and prob >= clamped, do: :quiet, else: :escalate_to_llm
    end
  end

  @doc """
  Active-worker strong-anchor absorption: returns `true` iff a passive arrival
  (`direct_human? == false`, `code_hint? == false`, `incomplete? == false`)
  shares at least one strong resource anchor with an active `in_progress` station
  worker.
  """
  def absorb_by_worker?(direct_human?, code_hint?, incomplete?, item_anchors, worker_anchors)
      when is_boolean(direct_human?) and is_boolean(code_hint?) and is_boolean(incomplete?) do
    item_list = item_anchors |> Enum.to_list() |> Enum.map(&to_string/1)
    worker_set = worker_anchors |> Enum.to_list() |> MapSet.new(&to_string/1)

    if direct_human? or code_hint? or incomplete? do
      false
    else
      Enum.any?(item_list, &MapSet.member?(worker_set, &1))
    end
  end

  @doc """
  Meeting busy-window bypass for `:code` and `:reserve` pools.
  """
  def effective_busy_until(pool, meeting_busy_until_ms)
      when pool in [:ordinary, :reserve, :code] and
             (is_integer(meeting_busy_until_ms) or is_nil(meeting_busy_until_ms)) do
    case pool do
      :ordinary -> meeting_busy_until_ms
      _ -> nil
    end
  end

  @doc """
  Station-task stop state machine step.

  Advances `track` against `(phase, at_ms)` with recent cutoff `since_ms`.
  """
  def step_station_stop(track, phase, at_ms, since_ms)
      when is_integer(at_ms) and is_integer(since_ms) do
    validate_track!(track)
    {obs, urgent_card?} = decode_stop_phase!(phase, at_ms)

    case obs do
      nil ->
        case track do
          :unseen -> {:unseen, :noop}
          {:left, _tag, _prev_at} -> {track, :noop}
          {:open, tag, prev_at} -> {{:left, tag, prev_at}, {:close, {tag, prev_at}}}
          {:handled, tag, prev_at} -> {{:left, tag, prev_at}, {:close, {tag, prev_at}}}
        end

      {tag, ^at_ms} ->
        if track in [{:open, tag, at_ms}, {:handled, tag, at_ms}] do
          {track, :noop}
        else
          pool = if urgent_card?, do: :code, else: :ordinary

          urgency =
            case phase do
              :need -> if at_ms >= since_ms, do: :high, else: :normal
              {:need, _} -> if urgent_card? or at_ms >= since_ms, do: :high, else: :normal
              :failed -> if at_ms >= since_ms, do: :high, else: :normal
              _ -> :normal
            end

          {{:open, tag, at_ms}, {:present, {tag, at_ms}, pool, urgency}}
        end
    end
  end

  @doc """
  Station-task Router reply absorption: transitions `{:open, tag, at_ms}` to
  `{{:handled, tag, at_ms}, true}` and leaves all other valid states unchanged
  with `false`.
  """
  def station_router_replied({:open, tag, at_ms})
      when is_integer(tag) and is_integer(at_ms),
      do: {{:handled, tag, at_ms}, true}

  def station_router_replied(:unseen), do: {:unseen, false}

  def station_router_replied({state, tag, at_ms} = track)
      when state in [:handled, :left] and is_integer(tag) and is_integer(at_ms),
      do: {track, false}

  def station_router_replied(_invalid),
    do: raise(ArgumentError, "invalid matter track")

  defp validate_track!(:unseen), do: :ok

  defp validate_track!({state, tag, at_ms})
       when state in [:open, :handled, :left] and is_integer(tag) and is_integer(at_ms),
       do: :ok

  defp validate_track!(_invalid), do: raise(ArgumentError, "invalid matter track")

  defp decode_stop_phase!(:working, _at_ms), do: {nil, false}
  defp decode_stop_phase!(:done, at_ms), do: {{2, at_ms}, false}
  defp decode_stop_phase!(:failed, at_ms), do: {{3, at_ms}, false}
  defp decode_stop_phase!(:need, at_ms), do: {{1, at_ms}, false}

  defp decode_stop_phase!({:need, card}, at_ms) when is_atom(card) or is_binary(card) do
    card_name =
      case card do
        a when is_atom(a) -> Atom.to_string(a)
        b when is_binary(b) -> if String.valid?(b), do: b, else: ""
      end

    urgent? = card_name in ~w(login secret vault signin device adb rig)
    {{1, at_ms}, urgent?}
  end

  defp decode_stop_phase!(_invalid, _at_ms), do: raise(ArgumentError, "invalid stop phase")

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

    non_meeting_event? =
      event_field(event, "allDay", :allDay) == true or
        event_field(event, "isAllDay", :isAllDay) == true or
        event_field(event, "eventType", :eventType) in ~w(birthday outOfOffice)

    with false <- cancelled? or declined? or non_meeting_event?,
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

    non_meeting_event? =
      event_field(event, "allDay", :allDay) == true or
        event_field(event, "isAllDay", :isAllDay) == true or
        event_field(event, "eventType", :eventType) in ~w(birthday outOfOffice)

    with false <- cancelled? or declined? or non_meeting_event?,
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

    opens_at = if is_integer(opens_at), do: opens_at, else: now_ms + 1
    lead_ms = if is_integer(lead_ms), do: lead_ms, else: @default_lead_ms
    busy_until_ms = if is_integer(busy_until_ms), do: busy_until_ms, else: nil
    due_ms = if is_integer(due_ms), do: due_ms, else: nil
    reserve_window_at = if is_integer(reserve_window_at), do: reserve_window_at, else: nil
    is_act? = role in ["act", :act]

    due_wake =
      cond do
        is_integer(reserve_window_at) and reserve_window_at > now_ms ->
          reserve_window_at

        is_integer(due_ms) and due_ms - lead_ms > now_ms ->
          due_ms - lead_ms

        is_integer(due_ms) and due_ms > now_ms ->
          due_ms

        true ->
          nil
      end

    base_open =
      if is_integer(busy_until_ms) and busy_until_ms > opens_at,
        do: busy_until_ms,
        else: opens_at

    bounded =
      if is_act? and is_integer(reserve_window_at) and reserve_window_at > now_ms,
        do: min(base_open, reserve_window_at),
        else: base_open

    %{next_at: max(bounded, now_ms + 1), due_at: due_wake}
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

  # ---------------------------------------------------------------------------
  # 7. Desktop T/R anchors: strict grammar, stable root identity, evidence edges
  # ---------------------------------------------------------------------------

  @anchor_types ~w(slack github github_run linear notion drive feishu lark gmail outlook)
  @lark_host ~r/\A([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)\.(feishu\.cn|larksuite\.com)\z/
  @document_anchor_types ~w(notion drive)
  @ticket_anchor_types ~w(github linear)
  @max_evidence_edges 4
  @max_anchor_url_bytes 2_048

  @slack_host ~r/^([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)\.slack\.com$/
  @slack_channel ~r/^C[A-Z0-9]{6,}$/
  @slack_ts ~r/^\d{1,12}\.\d{6}$/
  @github_owner ~r/^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$/
  @github_repo ~r/^[A-Za-z0-9._-]{1,100}$/
  @positive_int ~r/^[1-9]\d{0,19}$/
  @linear_slug ~r/^[a-z0-9][a-z0-9-]{0,63}$/
  @linear_ident ~r/^([A-Za-z][A-Za-z0-9]{0,9})-([1-9]\d{0,8})$/
  @notion_path ~r<^/(?:[^/?#]+/)*[^/?#]*?([0-9a-fA-F]{32})$>
  @drive_id ~r/^[A-Za-z0-9_-]{20,128}$/

  @anchor_keys %{
    "gmail" => ~r/\Agmail:([A-Za-z0-9_-]{8,128})\z/,
    "outlook" => ~r/\Aoutlook:(?=.{8,256}\z)([A-Za-z0-9_+-]+={0,2})\z/,
    "feishu" => ~r/\Afeishu:((?:oc|omt|om)_[A-Za-z0-9_-]{1,128})\z/,
    "lark" => ~r/\Alark:((?:oc|omt|om)_[A-Za-z0-9_-]{1,128})\z/,
    "slack" =>
      ~r<^slack:([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)/(C[A-Z0-9]{6,})/(\d{1,12}\.\d{6})$>,
    "github" =>
      ~r<^github:([a-z0-9](?:[a-z0-9-]{0,38}))/([a-z0-9._-]{1,100})/(pull|issues)/([1-9]\d{0,19})$>,
    "github_run" =>
      ~r<^github_run:([a-z0-9](?:[a-z0-9-]{0,38}))/([a-z0-9._-]{1,100})/([1-9]\d{0,19})$>,
    "linear" => ~r<^linear:([a-z0-9][a-z0-9-]{0,63})/([A-Z][A-Z0-9]{0,9})-([1-9]\d{0,8})$>,
    "notion" => ~r<^notion:([0-9a-f]{32})$>,
    "drive" => ~r<^drive:([A-Za-z0-9_-]{20,128})$>
  }

  @doc "The strong desktop anchor types (`REQ-TR-01`)."
  def anchor_types, do: @anchor_types

  @doc """
  Whether `type` is a document anchor (`notion`, `drive`). A document never
  carries a root identity, never carries a dismissal and never claims a draft.
  """
  def document_anchor?(type), do: type in @document_anchor_types

  @doc "Whether `type` is a ticket anchor (`github`, `linear`)."
  def ticket_anchor?(type), do: type in @ticket_anchor_types

  @doc """
  Parses one strong anchor URL with `URI.new/1` and the closed per-type path
  grammar. Only `https` on the default port, with no userinfo, on the exact
  provider host. Slack accepts only `C` channels: `D` and `G` channels are
  out of V1 scope (`:dm_or_private_group_out_of_scope`).

  Returns `{:ok, %{"type", "key", ...}}` with the canonical `anchor_key`, or
  `{:error, reason}`.
  """
  def anchor(url) when is_binary(url) and byte_size(url) <= @max_anchor_url_bytes do
    with {:ok, %URI{scheme: "https", userinfo: nil, host: host, path: path} = uri}
         when is_binary(host) and is_binary(path) <- URI.new(url),
         true <- uri.port in [nil, 443] and not String.contains?(url, ["\\", " "]) do
      parse_anchor(String.downcase(host), path, uri)
    else
      _ -> {:error, :invalid_anchor}
    end
  end

  def anchor(_url), do: {:error, :invalid_anchor}

  @gmail_fragment ~r{\A(?:inbox|all|sent|starred|snoozed|drafts|imp|label/([^/]+))/([^/]+)\z}
  defp parse_anchor("mail.google.com", path, uri) do
    valid_path? =
      Regex.match?(~r{\A/mail/u/[0-9]+/\z}, path) or
        (path == "/mail/" and is_binary(uri.query) and
           Map.has_key?(URI.decode_query(uri.query), "authuser"))

    with true <- valid_path?,
         [_, label, id] <- Regex.run(@gmail_fragment, uri.fragment || ""),
         name = URI.decode(label),
         true <-
           String.valid?(name) and name != "." and
             not Regex.match?(~r"[\\/\p{Cc}]|\.\.|%[0-9a-f]{2}"iu, name) do
      anchor_from_key("gmail", "gmail:" <> id)
    else
      _ -> {:error, :invalid_anchor}
    end
  end

  defp parse_anchor(host, path, _uri)
       when host in ~w(outlook.office.com outlook.office365.com outlook.live.com outlook.cloud.microsoft) do
    case Regex.run(~r{\A/mail/(?:[A-Za-z0-9_-]+/)*id/([^/]+)\z}, path) do
      [_, id] -> anchor_from_key("outlook", "outlook:" <> URI.decode(id))
      _ -> {:error, :invalid_anchor}
    end
  end

  defp parse_anchor(host, path, %URI{query: query}) do
    cond do
      match = Regex.run(@slack_host, host) -> slack_anchor(Enum.at(match, 1), path, query)
      match = Regex.run(@lark_host, host) -> lark_anchor(match, path, query)
      host == "github.com" -> github_anchor(String.split(path, "/"))
      host == "linear.app" -> linear_anchor(String.split(path, "/"))
      host in ["notion.so", "www.notion.so"] -> notion_anchor(path)
      host == "docs.google.com" -> drive_anchor(:docs, String.split(path, "/"))
      host == "drive.google.com" -> drive_anchor(:drive, String.split(path, "/"))
      true -> {:error, :invalid_anchor}
    end
  end

  # A copied message link contains a share token, not a live IM object ID.
  defp lark_anchor([_, subdomain, domain], path, query) do
    type = if domain == "feishu.cn", do: "feishu", else: "lark"

    id =
      case {subdomain, path, query} do
        {"applink", "/client/chat/open", "openChatId=oc_" <> rest} -> "oc_" <> rest
        {"applink", "/client/message/open", "id=om_" <> rest} -> "om_" <> rest
        {"applink", _, _} -> nil
        {_, "/messenger/chat/oc_" <> rest, nil} -> "oc_" <> rest
        {_, "/messenger/thread/omt_" <> rest, nil} -> "omt_" <> rest
        {_, "/messenger/message/om_" <> rest, nil} -> "om_" <> rest
        {_, "/messenger/" <> id, nil} -> id
        _ -> nil
      end

    anchor_from_key(type, "#{type}:#{id}")
  end

  defp slack_anchor(workspace_host, path, query) do
    with ["", "archives", channel, "p" <> digits] <- String.split(path, "/"),
         true <- Regex.match?(~r/^\d{7,20}$/, digits),
         :ok <- slack_channel(channel),
         {:ok, thread_ts} <- slack_thread_ts(query, digits) do
      {seconds, micros} = String.split_at(digits, -6)

      {:ok,
       %{
         "type" => "slack",
         "key" => "slack:#{workspace_host}/#{channel}/#{thread_ts}",
         "workspace_host" => workspace_host,
         "channel" => channel,
         "thread_ts" => thread_ts,
         "message_ts" => seconds <> "." <> micros
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_anchor}
    end
  end

  defp slack_channel(<<first, _::binary>>) when first in [?D, ?G],
    do: {:error, :dm_or_private_group_out_of_scope}

  defp slack_channel(channel) do
    if Regex.match?(@slack_channel, channel), do: :ok, else: {:error, :invalid_anchor}
  end

  defp slack_thread_ts(query, digits) do
    case (query && URI.decode_query(query)["thread_ts"]) || nil do
      nil ->
        {seconds, micros} = String.split_at(digits, -6)
        {:ok, seconds <> "." <> micros}

      ts when is_binary(ts) ->
        if Regex.match?(@slack_ts, ts), do: {:ok, ts}, else: {:error, :invalid_anchor}
    end
  rescue
    _ -> {:error, :invalid_anchor}
  end

  defp github_anchor(["", owner, repo, kind, number]) when kind in ["pull", "issues"] do
    with :ok <- github_repo(owner, repo),
         true <- Regex.match?(@positive_int, number) do
      {:ok,
       %{
         "type" => "github",
         "key" => "github:#{String.downcase(owner)}/#{String.downcase(repo)}/#{kind}/#{number}",
         "owner" => String.downcase(owner),
         "repo" => String.downcase(repo),
         "kind" => kind,
         "number" => number
       }}
    else
      _ -> {:error, :invalid_anchor}
    end
  end

  defp github_anchor(["", owner, repo, "actions", "runs", number]) do
    with :ok <- github_repo(owner, repo),
         true <- Regex.match?(@positive_int, number) do
      {:ok,
       %{
         "type" => "github_run",
         "key" => "github_run:#{String.downcase(owner)}/#{String.downcase(repo)}/#{number}",
         "owner" => String.downcase(owner),
         "repo" => String.downcase(repo),
         "number" => number
       }}
    else
      _ -> {:error, :invalid_anchor}
    end
  end

  defp github_anchor(_segments), do: {:error, :invalid_anchor}

  defp github_repo(owner, repo) do
    if Regex.match?(@github_owner, owner) and Regex.match?(@github_repo, repo) and
         repo not in [".", ".."],
       do: :ok,
       else: :error
  end

  defp linear_anchor(["", slug, "issue", ident | _rest]) do
    slug = String.downcase(slug)

    with true <- Regex.match?(@linear_slug, slug),
         [_, team, number] <- Regex.run(@linear_ident, ident) do
      id = String.upcase(team) <> "-" <> number

      {:ok,
       %{
         "type" => "linear",
         "key" => "linear:#{slug}/#{id}",
         "workspace_slug" => slug,
         "identifier" => id
       }}
    else
      _ -> {:error, :invalid_anchor}
    end
  end

  defp linear_anchor(_segments), do: {:error, :invalid_anchor}

  defp notion_anchor(path) do
    case Regex.run(@notion_path, path) do
      [_, hex] ->
        hex = String.downcase(hex)
        {:ok, %{"type" => "notion", "key" => "notion:" <> hex, "page_id" => hex}}

      _ ->
        {:error, :invalid_anchor}
    end
  end

  defp drive_anchor(:docs, ["", kind, "d", id | _rest])
       when kind in ["document", "spreadsheets", "presentation"],
       do: drive_file(id)

  defp drive_anchor(:drive, ["", "file", "d", id | _rest]), do: drive_file(id)
  defp drive_anchor(_host, _segments), do: {:error, :invalid_anchor}

  defp drive_file(id) do
    if Regex.match?(@drive_id, id),
      do: {:ok, %{"type" => "drive", "key" => "drive:" <> id, "file_id" => id}},
      else: {:error, :invalid_anchor}
  end

  @doc """
  Validates a client-supplied canonical `anchor_key` of `type` against the
  same grammar `anchor/1` produces. Returns `{:ok, anchor}` with the parsed
  parts, or `{:error, :invalid_anchor}`.
  """
  def anchor_from_key(type, key) when is_binary(type) and is_binary(key) do
    with %Regex{} = regex <- Map.get(@anchor_keys, type),
         [_ | parts] <- Regex.run(regex, key) do
      {:ok, Map.merge(%{"type" => type, "key" => key}, anchor_parts(type, parts))}
    else
      _ -> {:error, :invalid_anchor}
    end
  end

  def anchor_from_key(_type, _key), do: {:error, :invalid_anchor}

  defp anchor_parts(type, [id]) when type in ~w(gmail outlook), do: %{"mail_id" => id}
  defp anchor_parts(type, [id]) when type in ~w(feishu lark), do: %{"im_id" => id}

  defp anchor_parts("slack", [host, channel, ts]),
    do: %{"workspace_host" => host, "channel" => channel, "thread_ts" => ts, "message_ts" => ts}

  defp anchor_parts("github", [owner, repo, kind, number]),
    do: %{"owner" => owner, "repo" => repo, "kind" => kind, "number" => number}

  defp anchor_parts("github_run", [owner, repo, number]),
    do: %{"owner" => owner, "repo" => repo, "number" => number}

  defp anchor_parts("linear", [slug, team, number]),
    do: %{"workspace_slug" => slug, "identifier" => team <> "-" <> number}

  defp anchor_parts("notion", [hex]), do: %{"page_id" => hex}
  defp anchor_parts("drive", [id]), do: %{"file_id" => id}

  @doc """
  The immutable server-owned root key of a discussion root:
  `rk1:` and the first 32 hex digits of the SHA-256 of the canonical JSON
  `[owner_id, workspace_id, source_account_subject, root_anchor_key]`
  (36 bytes). It never changes when later messages add links.
  """
  def root_key(owner_id, workspace_id, subject, anchor_key)
      when is_binary(owner_id) and is_binary(workspace_id) and is_binary(subject) and
             is_binary(anchor_key) do
    digest =
      [owner_id, workspace_id, subject, anchor_key]
      |> Jason.encode!()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 32)

    "rk1:" <> digest
  end

  @doc """
  The depth-1 evidence edges a root names: `urls` are the links its own
  messages carry, in message order. At most four distinct strong anchors
  other than the root, in order of first mention. Each edge is `document` (Notion, Drive), `ticket` (GitHub issue or
  pull request, Linear), `run` (GitHub Actions) or `thread` (Slack, Feishu, or Lark).
  Edges are never followed further and never join two roots.
  """
  def evidence_edges(root_key, urls, companions \\ [])
      when is_binary(root_key) and is_list(urls) do
    urls
    |> Enum.flat_map(fn url ->
      case anchor(url) do
        {:ok, %{"key" => key} = edge} when key != root_key -> [Map.put(edge, "url", url)]
        _ -> []
      end
    end)
    |> Enum.concat(companions)
    |> Enum.uniq_by(& &1["key"])
    |> Enum.take(@max_evidence_edges)
    |> Enum.map(&Map.put(&1, "kind", edge_kind(&1["type"])))
  end

  defp edge_kind(type) when type in @document_anchor_types, do: "document"
  defp edge_kind(type) when type in @ticket_anchor_types, do: "ticket"
  defp edge_kind("github_run"), do: "run"
  defp edge_kind(type) when type in ~w(slack feishu lark gmail outlook), do: "thread"

  @doc """
  Whether a ticket edge joins the root's context: only when the root names the
  ticket and the ticket names the root back (mutual explicit reference). A
  document edge, or a one-way reference, never joins.
  """
  def mutual_ticket_edge?(root_anchor_key, edge, edge_reference_keys)
      when is_binary(root_anchor_key) and is_map(edge) do
    ticket_anchor?(edge["type"]) and root_anchor_key in List.wrap(edge_reference_keys)
  end

  @doc """
  The canonical strong key (`keys/1`) of a strictly parsed anchor, covering all
  10 anchor types (`github:<owner>/<repo>/<num>`, `github-run:<owner>/<repo>/<num>`,
  `linear:<KEY>-<num>`, `slack:<channel>/<thread_ts>`, `notion:<hex>`,
  `drive:<id>`, `feishu:<im_id>`, `lark:<im_id>`, `gmail:<mail_id>`,
  `outlook:<mail_id>`). GitHub keys are lowercased; compare them with
  `legacy_key_normal/1` of the worker side.
  """
  def worker_match_key(%{"type" => "github", "owner" => o, "repo" => r, "number" => n}),
    do: String.downcase("github:#{o}/#{r}/#{n}")

  def worker_match_key(%{"type" => "github_run", "owner" => o, "repo" => r, "number" => n}),
    do: String.downcase("github-run:#{o}/#{r}/#{n}")

  def worker_match_key(%{"type" => "linear", "identifier" => id}), do: "linear:" <> id

  def worker_match_key(%{"type" => "slack", "channel" => c, "thread_ts" => ts}),
    do: "slack:#{c}/#{ts}"

  def worker_match_key(%{"type" => "notion", "page_id" => hex}), do: "notion:" <> hex
  def worker_match_key(%{"type" => "drive", "file_id" => id}), do: "drive:" <> id

  def worker_match_key(%{"type" => "feishu", "im_id" => id}) when is_binary(id),
    do: "feishu:" <> id

  def worker_match_key(%{"type" => "lark", "im_id" => id}) when is_binary(id),
    do: "lark:" <> id

  def worker_match_key(%{"type" => "gmail", "mail_id" => id}) when is_binary(id),
    do: "gmail:" <> id

  def worker_match_key(%{"type" => "outlook", "mail_id" => id}) when is_binary(id),
    do: "outlook:" <> id

  def worker_match_key(_anchor), do: nil

  @doc "A legacy strong key in the form `worker_match_key/1` compares (GitHub keys lowercased)."
  def legacy_key_normal("github:" <> _ = key), do: String.downcase(key)
  def legacy_key_normal("github-run:" <> _ = key), do: String.downcase(key)
  def legacy_key_normal(key), do: key

  @doc """
  Authoritative cross-source identity keys for read-time deduplication and
  suppression across cloud reminders, morning briefs, and desktop T/R proposals.

  Unlike `keys/1` (which scans title/excerpt text for grouping), this function:
    * extracts ONLY from primary object coordinates (`anchor`, `anchor_key`,
      `tr["anchor"]`, `source_url`, `url`, `rk1:` root_key, and provider-scoped
      message/thread IDs) — NEVER from `title`, `subject`, `excerpt`, `what`,
      `summary`, or document edges (`notion`, `drive`);
    * requires explicit message/thread IDs (`om_*` / `omt_*`) for Feishu and
      Lark and NEVER emits chat-level `oc_*` keys;
    * preserves Linear workspace slugs (`linear:<org>/<KEY>-<num>`) so
      identical issue numbers in different organizations never collide;
    * keeps Gmail/Outlook message IDs (`<provider>:message:<id>`) distinct from
      thread IDs (`<provider>:thread:<id>`) instead of flattening them.
  """
  def canonical_identity_keys(%MapSet{} = set), do: set

  def canonical_identity_keys(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        MapSet.new()

      String.starts_with?(trimmed, "rk1:") ->
        MapSet.new([trimmed])

      true ->
        from_anchor =
          case anchor(trimmed) do
            {:ok, parsed} -> List.wrap(identity_key_from_anchor(parsed))
            _ -> []
          end

        from_typed_key =
          case String.split(trimmed, ":", parts: 2) do
            [type, _] when type in @anchor_types ->
              case anchor_from_key(type, trimmed) do
                {:ok, parsed} -> List.wrap(identity_key_from_anchor(parsed))
                _ -> []
              end

            _ ->
              []
          end

        MapSet.new(from_anchor ++ from_typed_key)
    end
  end

  def canonical_identity_keys(%_{} = struct) do
    struct
    |> Map.from_struct()
    |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
    |> canonical_identity_keys()
  end

  def canonical_identity_keys(%{} = item) do
    provider = infer_provider_type(item)
    provider_keys = provider_id_identity_keys(item)

    base =
      case identity_key_from_anchor(item) do
        key when is_binary(key) -> MapSet.new([key])
        _ -> MapSet.new()
      end

    has_structured_gmail_pids? =
      provider == "gmail" and provider_keys != [] and
        (is_binary(item["threadId"]) or is_binary(item["messageId"]) or
           item["anchor_type"] == "gmail" or
           (is_map(item["provider_ids"]) and
              Enum.any?(~w(threadId thread_id messageId message_id), fn k ->
                is_binary(item["provider_ids"][k]) and String.trim(item["provider_ids"][k]) != ""
              end)))

    explicit_gmail_msg_ids =
      if provider == "gmail" do
        MapSet.new(for "gmail:message:" <> id <- provider_keys, do: id)
      else
        MapSet.new()
      end

    filter_gmail_guess = fn set ->
      cond do
        has_structured_gmail_pids? ->
          MapSet.reject(set, &String.starts_with?(&1, "gmail:thread:"))

        MapSet.size(explicit_gmail_msg_ids) > 0 ->
          MapSet.reject(set, fn
            "gmail:thread:" <> id -> MapSet.member?(explicit_gmail_msg_ids, id)
            _ -> false
          end)

        true ->
          set
      end
    end

    anchor_keys =
      [get_in(item, ["tr", "anchor"]), item["anchor"], item["anchor_key"]]
      |> Enum.reduce(MapSet.new(), fn
        str, acc when is_binary(str) -> MapSet.union(acc, canonical_identity_keys(str))
        %{} = map, acc -> MapSet.union(acc, canonical_identity_keys(map))
        _, acc -> acc
      end)
      |> filter_gmail_guess.()

    url_keys =
      [item["source_url"], item["url"]]
      |> Enum.reduce(MapSet.new(), fn
        str, acc when is_binary(str) -> MapSet.union(acc, canonical_identity_keys(str))
        _, acc -> acc
      end)
      |> filter_gmail_guess.()

    base = base |> MapSet.union(anchor_keys) |> MapSet.union(url_keys)

    base =
      case item["thread_id"] do
        "rk1:" <> _ = rk -> MapSet.put(base, rk)
        _ -> base
      end

    Enum.reduce(provider_keys, base, &MapSet.put(&2, &1))
  end

  def canonical_identity_keys(_other), do: MapSet.new()

  @doc "Whether `left` and `right` share at least one cross-source identity key."
  def canonical_identity_match?(left, right) do
    left_set = canonical_identity_keys(left)

    if MapSet.size(left_set) == 0 do
      false
    else
      right_set = canonical_identity_keys(right)
      MapSet.size(right_set) > 0 and not MapSet.disjoint?(left_set, right_set)
    end
  end

  defp identity_key_from_anchor(%{"type" => "github", "owner" => o, "repo" => r, "number" => n}),
    do: String.downcase("github:#{o}/#{r}/#{n}")

  defp identity_key_from_anchor(%{
         "type" => "github_run",
         "owner" => o,
         "repo" => r,
         "number" => n
       }),
       do: String.downcase("github-run:#{o}/#{r}/#{n}")

  defp identity_key_from_anchor(%{
         "type" => "linear",
         "workspace_slug" => slug,
         "identifier" => id
       })
       when is_binary(slug) and slug != "" and is_binary(id),
       do: "linear:#{String.downcase(slug)}/#{String.upcase(id)}"

  defp identity_key_from_anchor(%{"type" => "slack", "channel" => c, "thread_ts" => ts}),
    do: "slack:#{c}/#{ts}"

  # Feishu/Lark cross-source identity requires an explicit message (`om_*`) or
  # thread (`omt_*`) ID; chat-level `oc_*` IDs never suppress sibling messages.
  defp identity_key_from_anchor(%{"type" => type, "im_id" => id})
       when type in ~w(feishu lark) and is_binary(id) do
    if String.starts_with?(id, ["om_", "omt_"]), do: "#{type}:#{id}", else: nil
  end

  defp identity_key_from_anchor(%{"type" => "gmail", "mail_id" => id}) when is_binary(id),
    do: "gmail:thread:" <> id

  defp identity_key_from_anchor(%{"type" => "outlook", "mail_id" => id}) when is_binary(id),
    do: "outlook:message:" <> id

  # Document anchors (`notion`, `drive`) never carry cross-source suppression identity.
  defp identity_key_from_anchor(_anchor), do: nil

  defp provider_id_identity_keys(item) do
    provider = infer_provider_type(item)
    pids = if is_map(item["provider_ids"]), do: item["provider_ids"], else: %{}
    tr_entry? = item["account_id"] == "proactive_root" or is_map(item["tr"])

    cond do
      provider in ~w(feishu lark) ->
        candidates =
          [
            item["threadId"],
            item["messageId"],
            pids["thread_id"],
            pids["threadId"],
            pids["message_id"],
            pids["messageId"]
          ] ++ if(tr_entry?, do: [], else: [item["thread_id"], item["message_id"]])

        for id when is_binary(id) <- candidates,
            trimmed = String.trim(id),
            String.starts_with?(trimmed, ["om_", "omt_"]),
            key = "#{provider}:#{trimmed}",
            match?({:ok, _}, anchor_from_key(provider, key)),
            do: key

      provider in ~w(gmail outlook) ->
        thread_candidates =
          [item["threadId"], pids["thread_id"], pids["threadId"]] ++
            if(tr_entry?, do: [], else: [item["thread_id"]])

        message_candidates =
          [item["messageId"], pids["message_id"], pids["messageId"]] ++
            if(tr_entry?, do: [], else: [item["message_id"]])

        thread_ids =
          for id when is_binary(id) <- thread_candidates,
              trimmed = String.trim(id),
              trimmed != "",
              not synthetic_mail_id?(trimmed),
              match?({:ok, _}, anchor_from_key(provider, "#{provider}:#{trimmed}")),
              do: "#{provider}:thread:#{trimmed}"

        message_ids =
          for id when is_binary(id) <- message_candidates,
              trimmed = String.trim(id),
              trimmed != "",
              not synthetic_mail_id?(trimmed),
              match?({:ok, _}, anchor_from_key(provider, "#{provider}:#{trimmed}")),
              do: "#{provider}:message:#{trimmed}"

        thread_ids ++ message_ids

      true ->
        []
    end
  end

  defp synthetic_mail_id?(id) when is_binary(id) do
    String.starts_with?(id, ["routine:", "slack:", "rk1:", "meeting_prep:"]) or
      (byte_size(id) == 64 and Regex.match?(~r/\A[0-9a-f]{64}\z/, id))
  end

  defp infer_provider_type(item) do
    [
      item["toolkit"],
      item["source_kind"],
      item["anchor_type"],
      item["app"],
      tr_anchor_provider(item),
      url_provider_hint(item["source_url"]),
      url_provider_hint(item["url"])
    ]
    |> Enum.find_value(fn
      raw when is_binary(raw) ->
        case raw |> String.trim() |> String.downcase() do
          p when p in ~w(feishu lark gmail outlook) -> p
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp tr_anchor_provider(item) do
    case get_in(item, ["tr", "anchor"]) || item["anchor"] || item["anchor_key"] do
      "gmail:" <> _ -> "gmail"
      "outlook:" <> _ -> "outlook"
      "feishu:" <> _ -> "feishu"
      "lark:" <> _ -> "lark"
      _ -> nil
    end
  end

  defp url_provider_hint(url) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{host: host} when is_binary(host) ->
        down = String.downcase(host)

        cond do
          down == "mail.google.com" ->
            "gmail"

          down in ~w(outlook.office.com outlook.office365.com outlook.live.com outlook.cloud.microsoft) ->
            "outlook"

          down == "applink.feishu.cn" or String.ends_with?(down, ".feishu.cn") ->
            "feishu"

          down == "applink.larksuite.com" or String.ends_with?(down, ".larksuite.com") ->
            "lark"

          true ->
            nil
        end

      _ ->
        nil
    end
  end

  defp url_provider_hint(_), do: nil

  @doc """
  The normalized evidence revision of an anchored read (`REQ-TR-03`):
  `ev1:` and the SHA-256 of the canonical JSON of the root identity, the
  source subjects, the human messages in the anchored window (`id`,
  `author_id`, `edited_ts`, `text`, the owner's own included) and the evidence
  edges (`id`, `normalized_content`). Bot messages, link unfurls, join and
  leave notices and reactions are excluded before hashing, so they never
  change it.
  """
  def evidence_rev(%{} = read) do
    # The digest of a message's whole text (`text_sha256`) and of an edge's
    # whole human content (`content_sha256`) count too: an edit past the
    # prompt's cut still changes the revision.
    messages =
      for %{} = m <- List.wrap(read["messages"]), human_message?(m) do
        [to_string(m["id"]), to_string(m["author_id"]), m["edited_ts"], m["text"] || ""] ++
          List.wrap(m["text_sha256"])
      end

    edges =
      for %{} = e <- List.wrap(read["edges"]),
          do: [to_string(e["key"]), e["normalized_content"]] ++ List.wrap(e["content_sha256"])

    payload = [
      to_string(read["root_key"]),
      Enum.sort(Enum.map(List.wrap(read["source_subjects"]), &to_string/1)),
      messages,
      Enum.sort(edges)
    ]

    "ev1:" <>
      (payload
       |> Jason.encode!()
       |> then(&:crypto.hash(:sha256, &1))
       |> Base.encode16(case: :lower))
  end

  @non_human_subtypes ~w(bot_message channel_join channel_leave group_join group_leave
    channel_topic channel_purpose channel_name pinned_item unpinned_item)

  @doc "Whether a normalized message is a person's message (not a bot or system notice)."
  def human_message?(%{} = m) do
    m["bot"] != true and m["subtype"] not in @non_human_subtypes and is_binary(m["text"])
  end

  def human_message?(_m), do: false

  @doc """
  Arbitrates one T/R evaluation of a root at the owner's breakpoint
  (`REQ-TR-04`), pure over the stored T/R state of the root's Home matter:

    * an accepted proposal (`task_id` or an acceptance receipt) absorbs both
      lanes (`:already_accepted`);
    * a dismissal holds both lanes at its `intent_epoch` (`:already_handled`);
    * a draft that is ready or a delivered proposal at this epoch is not
      offered again (`:already_handled`);
    * R needs the owner's verifiable responsibility, a complete anchored
      window and the R bar; it wins over T;
    * T needs the T bar; in place of an R that failed at this epoch it is
      offered only at the anchor (`{:lane, "T", :fallback}`).
  """
  def tr_lane(%{} = attrs) do
    tr = attrs[:tr] || %{}
    epoch = attrs[:intent_epoch]

    r_ready? =
      attrs[:r?] == true and attrs[:owner_responsible?] == true and attrs[:complete?] == true

    r_failed? = not is_nil(tr["r_failed"]) and tr["r_failed"] == epoch

    cond do
      attrs[:accepted?] == true ->
        {:skip, :already_accepted}

      tr["dismissed"] != nil and tr["dismissed"] == epoch ->
        {:skip, :already_handled}

      is_map(tr["draft"]) ->
        {:skip, :already_handled}

      tr["delivered"] == epoch and tr["lane"] == "T" ->
        {:skip, :already_handled}

      r_ready? and not r_failed? ->
        {:lane, "R"}

      # T in place of an R that failed at this epoch: only while the owner
      # pauses at the anchor, and marked so the client checks it again.
      r_ready? and attrs[:t?] == true ->
        if attrs[:at_anchor?] == true, do: {:lane, "T", :fallback}, else: {:skip, :abstain}

      attrs[:t?] == true ->
        {:lane, "T"}

      true ->
        {:skip, :abstain}
    end
  end
end
