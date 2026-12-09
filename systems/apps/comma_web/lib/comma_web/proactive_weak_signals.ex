defmodule CommaWeb.ProactiveWeakSignals do
  @moduledoc """
  Aggregates quiet/briefing pool items carrying calibrated Jev weak-signal
  scores (`attention["weak_signal_bp"]`) into bounded cross-source emerging
  patterns for `/Comma/Notebook.md` and `proactive.state`, without creating
  database tables or interrupting Home.
  """

  alias Comma.Data.MemberSourceItem
  alias Comma.{ProactiveText, ProviderDisplay}
  alias CommaWeb.MemberPortrait
  alias SalixAgent.Decide
  alias SalixStore.ProactiveKernel

  @item_floor_bp 7_500
  @cluster_mean_floor_bp 8_000
  @same_issue_floor_bp 1_000
  @window_ms 5 * 24 * 60 * 60 * 1000
  @max_patterns 3
  @max_items_per_pattern 3
  @max_jev_checks 6
  @jev_deadline_ms 1_500
  @umbrella_abs_floor 10
  @umbrella_rel_floor 5
  @umbrella_min_pool 20
  @eligible_outcomes ~w(quiet waiting)
  @portrait_anchor_kinds ~w(ongoing interest)

  @generic_anchors MapSet.new(~w(
    app web api test work team bug fix docs doc email mail slack github gmail
    outlook linear notion calendar drive update release build issue project
    product meeting review report news digest weekly daily monthly status check
    alert notification chat task tasks client server backend frontend ios macos
    android windows linux deploy staging prod production staging-deploy ci cd
    sale sales deal deals promo promos offer offers discount shop store invoice
    receipt order payment billing security login code summary roundup bulletin
    today tomorrow monday tuesday wednesday thursday friday saturday sunday
    january february march april may june july august september october november
    december happy hello thanks please action required reminder notice
  ))

  @title_phrase_re ~r/\b([A-Z][A-Za-z0-9]{2,}(?:\s+[A-Z][A-Za-z0-9]{1,}){1,2})\b/u
  @camel_or_ticket_re ~r/\b([A-Z]{2,8}-\d{1,6}|[A-Z][a-z]+[A-Z][A-Za-z0-9]{1,})\b/u
  @resolved_title_re ~r/^\s*(?:\[\s*(?:resolved|recovered|已恢复|已解决)\b|(?:resolved|recovered|已恢复|已解决)\s*[:\-–—])/iu

  @doc "Thresholds calibrated on Eval v5 Track 2D (`dev` -> blind `holdout`)."
  def item_floor_bp, do: @item_floor_bp
  def cluster_mean_floor_bp, do: @cluster_mean_floor_bp
  def same_issue_floor_bp, do: @same_issue_floor_bp

  @doc """
  Builds the Jev `same_issue` verification payload calibrated in Eval v5 Track 2D-1c
  (blind holdout AUC 1.000, 0 false positives) for two cross-source candidate items.
  """
  def same_issue_request(%MemberSourceItem{} = item_a, %MemberSourceItem{} = item_b) do
    %{
      "state" => %{
        "itemA" => item_snapshot(item_a),
        "itemB" => item_snapshot(item_b)
      },
      "questions" => %{
        "same_issue" => %{
          "type" => "noul",
          "instructions" =>
            "Do itemA and itemB refer to the SAME underlying concrete issue, customer risk, technical failure, deadline, or real-world personal decision (even across different languages or tools without shared URLs)? Return FALSE if they merely share generic company, product, or domain words about unrelated topics.",
          "criteria" => %{
            "true" =>
              "Both items clearly point to the same concrete underlying issue, risk, customer, incident, or decision",
            "false" =>
              "Unrelated topics or only superficial overlap on a company, product, or generic domain word"
          }
        }
      }
    }
  end

  @doc """
  Detects up to #{@max_patterns} cross-source emerging weak-signal patterns from
  recent quiet/waiting pool items. Never interrupts Home.

  Options:
  - `:decide_ctx` — when provided as a map, confirms surviving cross-source
    candidate pairs via Jev (`same_issue >= #{@same_issue_floor_bp} bp`), failing
    closed on provider error or unavailability.
  """
  def detect(
        items,
        portrait_statements,
        now_ms \\ SystemsClock.system_time(:millisecond),
        opts \\ []
      )

  def detect(items, portrait_statements, now_ms, opts)
      when is_list(items) and is_integer(now_ms) and is_list(opts) do
    portrait_terms = extract_portrait_terms(portrait_statements)

    recent_pool =
      items
      |> Enum.filter(&recent_pool_item?(&1, now_ms))
      |> Enum.uniq_by(&(&1.url || &1.id))

    eligible = Enum.filter(recent_pool, &eligible_item?(&1, now_ms))

    if length(eligible) < 2 do
      []
    else
      umbrella = umbrella_anchor_keys(recent_pool, portrait_terms)

      candidates =
        eligible
        |> Enum.map(fn item ->
          anchors =
            item
            |> item_anchors(portrait_terms)
            |> Enum.reject(fn {key, _display, _portrait?} -> MapSet.member?(umbrella, key) end)

          {item, anchors}
        end)
        |> Enum.reduce(%{}, fn {item, anchors}, acc ->
          Enum.reduce(anchors, acc, fn {key, display, portrait?}, groups ->
            Map.update(groups, key, {display, portrait?, [item]}, fn {d0, p0, list} ->
              {if(portrait? and not p0, do: display, else: d0), p0 or portrait?, [item | list]}
            end)
          end)
        end)
        |> Enum.flat_map(fn {key, {display, portrait?, group_items}} ->
          build_pattern(key, display, portrait?, group_items)
        end)
        |> Enum.sort_by(
          fn p ->
            {p["portrait_match"], length(p["sources"]), p["score_bp"], p["newest_at_ms"]}
          end,
          :desc
        )
        |> dedup_overlapping_patterns()

      kept =
        case Keyword.get(opts, :decide_ctx) do
          ctx when is_map(ctx) -> confirm_patterns_with_jev(candidates, ctx)
          _ -> Enum.take(candidates, @max_patterns)
        end

      Enum.map(kept, &Map.drop(&1, ["portrait_match", "newest_at_ms", "item_urls", "jev_pair"]))
    end
  end

  def detect(_items, _portrait_statements, _now_ms, _opts), do: []

  defp recent_pool_item?(%MemberSourceItem{} = item, now_ms) do
    at_ms = item_at_ms(item)

    item.baseline != true and
      item.relationship != "in_your_junk_folder" and
      is_integer(at_ms) and now_ms - at_ms <= @window_ms and now_ms - at_ms >= -60_000
  end

  defp recent_pool_item?(_other, _now_ms), do: false

  defp eligible_item?(%MemberSourceItem{} = item, now_ms) do
    attention = item.attention || %{}
    bp = attention["weak_signal_bp"]
    outcome = attention["outcome"]
    decision = attention["decision"]

    recent_pool_item?(item, now_ms) and
      outcome in @eligible_outcomes and
      decision != "resolved" and
      get_in(attention, ["assessment", "code"]) != true and
      not resolved_alert_title?(item.title) and
      is_integer(bp) and bp >= @item_floor_bp and bp <= 10_000
  end

  defp eligible_item?(_other, _now_ms), do: false

  defp resolved_alert_title?(title) when is_binary(title),
    do: Regex.match?(@resolved_title_re, title)

  defp resolved_alert_title?(_other), do: false

  defp item_at_ms(%MemberSourceItem{changed_at: %DateTime{} = dt}),
    do: DateTime.to_unix(dt, :millisecond)

  defp item_at_ms(%MemberSourceItem{first_seen_at: %DateTime{} = dt}),
    do: DateTime.to_unix(dt, :millisecond)

  defp item_at_ms(%MemberSourceItem{attention: %{"at" => at}}) when is_integer(at), do: at
  defp item_at_ms(_item), do: nil

  defp extract_portrait_terms(statements) when is_list(statements) do
    parsed = MemberPortrait.entries(statements)

    excluded =
      for %{"kind" => "exclusion"} = e <- parsed,
          "term:" <> raw <- e["watch"] || [],
          t = String.trim(raw),
          t != "",
          into: MapSet.new(),
          do: String.downcase(t)

    for %{"kind" => kind} = e <- parsed,
        kind in @portrait_anchor_kinds,
        "term:" <> raw <- e["watch"] || [],
        term = String.trim(raw),
        term != "",
        not MapSet.member?(excluded, String.downcase(term)),
        uniq: true do
      term
    end
  end

  defp extract_portrait_terms(_other), do: []

  defp umbrella_anchor_keys(recent_pool, portrait_terms) do
    total = length(recent_pool)

    freq =
      Enum.reduce(recent_pool, %{}, fn item, acc ->
        item
        |> item_anchors(portrait_terms)
        |> Enum.reduce(acc, fn {key, _display, _portrait?}, counts ->
          if df_filterable_key?(key),
            do: Map.update(counts, key, 1, &(&1 + 1)),
            else: counts
        end)
      end)

    for {key, count} <- freq,
        count >= @umbrella_abs_floor or
          (total >= @umbrella_min_pool and count >= @umbrella_rel_floor and count * 4 >= total),
        into: MapSet.new() do
      key
    end
  end

  defp df_filterable_key?("term:" <> _), do: true
  defp df_filterable_key?("phrase:" <> _), do: true
  defp df_filterable_key?("id:" <> _), do: true
  defp df_filterable_key?(_strong_key), do: false

  defp item_anchors(%MemberSourceItem{} = item, portrait_terms) do
    title = ProviderDisplay.humanize_text(item.title || "", item.facts || %{})
    excerpt = ProviderDisplay.humanize_text(item.excerpt || "", item.facts || %{})
    body = get_in(item.context || %{}, ["text"]) || ""
    haystack = Enum.join([title, excerpt, body], "\n")
    down = String.downcase(haystack)

    portrait_hits =
      for term <- portrait_terms,
          ProactiveText.term_in_text?(term, haystack, down) do
        {"term:" <> String.downcase(term), term, true}
      end

    strong =
      ProactiveKernel.strong_keys(%{
        "url" => item.url,
        "title" => title,
        "excerpt" => excerpt
      })
      |> Enum.flat_map(fn
        "email:" <> _ -> []
        key when is_binary(key) -> [{String.downcase(key), format_strong_key(key), false}]
        _ -> []
      end)

    phrases =
      Regex.scan(@title_phrase_re, title <> "\n" <> excerpt)
      |> Enum.flat_map(fn [_, phrase] -> expand_phrase_anchors(String.trim(phrase)) end)
      |> Enum.filter(&valid_phrase_anchor?/1)
      |> Enum.map(fn phrase -> {"phrase:" <> String.downcase(phrase), phrase, false} end)

    identifiers =
      Regex.scan(@camel_or_ticket_re, title <> "\n" <> excerpt)
      |> Enum.map(fn [_, tok] -> String.trim(tok) end)
      |> Enum.filter(&valid_identifier_anchor?/1)
      |> Enum.map(fn tok -> {"id:" <> String.downcase(tok), tok, false} end)

    (portrait_hits ++ strong ++ phrases ++ identifiers)
    |> Enum.uniq_by(&elem(&1, 0))
  end

  defp format_strong_key("github:" <> rest), do: rest
  defp format_strong_key("linear:" <> rest), do: rest
  defp format_strong_key(other), do: other

  defp expand_phrase_anchors(phrase) when is_binary(phrase) do
    case String.split(phrase, ~r/\s+/u, trim: true) do
      [w1, w2, _w3] -> [phrase, w1 <> " " <> w2]
      _ -> [phrase]
    end
  end

  defp valid_phrase_anchor?(phrase) when is_binary(phrase) do
    words = String.split(phrase, ~r/\s+/u, trim: true)

    length(words) in 2..3 and
      String.length(phrase) in 5..48 and
      not Enum.all?(words, &MapSet.member?(@generic_anchors, String.downcase(&1))) and
      not MapSet.member?(@generic_anchors, String.downcase(hd(words)))
  end

  defp valid_identifier_anchor?(tok) when is_binary(tok) do
    down = String.downcase(tok)
    String.length(tok) in 4..40 and not MapSet.member?(@generic_anchors, down)
  end

  defp build_pattern(_key, display, portrait?, items) do
    unique_items =
      items
      |> Enum.uniq_by(&(&1.url || &1.id))
      |> Enum.sort_by(fn it ->
        {-(it.attention["weak_signal_bp"] || 0), -(item_at_ms(it) || 0)}
      end)

    toolkits =
      unique_items
      |> Enum.map(&normalize_toolkit(&1.toolkit, &1.app))
      |> Enum.uniq()

    pair = pick_cross_source_pair(unique_items)
    top2 = Enum.take(unique_items, 2)

    top2_mean =
      if length(top2) == 2 do
        div(
          Enum.sum(Enum.map(top2, &(&1.attention["weak_signal_bp"] || 0))),
          2
        )
      else
        0
      end

    if length(unique_items) >= 2 and length(toolkits) >= 2 and is_tuple(pair) and
         top2_mean >= @cluster_mean_floor_bp do
      kept = Enum.take(unique_items, @max_items_per_pattern)
      newest_ms = kept |> Enum.map(&(item_at_ms(&1) || 0)) |> Enum.max(fn -> 0 end)

      [
        %{
          "anchor" => display,
          "score_bp" => top2_mean,
          "sources" => toolkits,
          "portrait_match" => portrait?,
          "newest_at_ms" => newest_ms,
          "item_urls" => MapSet.new(kept, &(&1.url || &1.id)),
          "jev_pair" => pair,
          "items" =>
            Enum.map(kept, fn it ->
              %{
                "title" => ProviderDisplay.humanize_text(it.title || "", it.facts || %{}),
                "toolkit" => normalize_toolkit(it.toolkit, it.app),
                "url" => it.url,
                "weak_signal_bp" => it.attention["weak_signal_bp"]
              }
            end)
        }
      ]
    else
      []
    end
  end

  defp pick_cross_source_pair([first | rest]) do
    tk_a = normalize_toolkit(first.toolkit, first.app)

    case Enum.find(rest, &(normalize_toolkit(&1.toolkit, &1.app) != tk_a)) do
      nil -> nil
      second -> {first, second}
    end
  end

  defp pick_cross_source_pair(_items), do: nil

  defp confirm_patterns_with_jev([], _ctx), do: []

  defp confirm_patterns_with_jev(candidates, ctx) do
    candidates
    |> Enum.take(@max_jev_checks)
    |> Enum.reduce_while([], fn candidate, acc ->
      if length(acc) >= @max_patterns do
        {:halt, acc}
      else
        case candidate["jev_pair"] do
          {%MemberSourceItem{} = item_a, %MemberSourceItem{} = item_b} ->
            if jev_confirms_same_issue?(item_a, item_b, ctx),
              do: {:cont, [candidate | acc]},
              else: {:cont, acc}

          _ ->
            {:cont, acc}
        end
      end
    end)
    |> Enum.reverse()
  end

  defp jev_confirms_same_issue?(item_a, item_b, ctx) do
    deadline = SystemsClock.monotonic_time(:millisecond) + @jev_deadline_ms

    case Decide.system_call(same_issue_request(item_a, item_b), ctx,
           entrypoint: "weak_signal_link",
           admission_deadline: deadline
         ) do
      {:ok, answer} ->
        bp = get_in(answer, ["answers", "same_issue", "probability_bp"]) || 0
        is_integer(bp) and bp >= @same_issue_floor_bp

      {:error, _reason} ->
        false
    end
  end

  defp item_snapshot(%MemberSourceItem{} = item) do
    title = ProviderDisplay.humanize_text(item.title || "", item.facts || %{})
    excerpt = ProviderDisplay.humanize_text(item.excerpt || "", item.facts || %{})

    text =
      [title, excerpt] |> Enum.reject(&(&1 == "")) |> Enum.join(" — ") |> String.slice(0, 400)

    %{
      "source" => normalize_toolkit(item.toolkit, item.app),
      "text" => text
    }
  end

  defp normalize_toolkit(toolkit, app) do
    cond do
      is_binary(toolkit) and String.trim(toolkit) != "" -> String.downcase(String.trim(toolkit))
      is_binary(app) and String.trim(app) != "" -> String.downcase(String.trim(app))
      true -> "source"
    end
  end

  defp dedup_overlapping_patterns(patterns) do
    {kept, _seen} =
      Enum.reduce(patterns, {[], []}, fn p, {acc, sets} ->
        urls = p["item_urls"]

        overlaps? =
          Enum.any?(sets, fn prev ->
            MapSet.size(MapSet.intersection(prev, urls)) >= min(MapSet.size(urls), 2)
          end)

        if overlaps?, do: {acc, sets}, else: {[p | acc], [urls | sets]}
      end)

    Enum.reverse(kept)
  end
end
