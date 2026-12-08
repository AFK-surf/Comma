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
  alias SalixStore.ProactiveKernel

  @item_floor_bp 7_500
  @cluster_mean_floor_bp 8_000
  @window_ms 5 * 24 * 60 * 60 * 1000
  @max_patterns 3
  @max_items_per_pattern 3
  @eligible_outcomes ~w(quiet waiting)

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
  @email_re ~r/[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/u

  @doc "Thresholds calibrated on Eval v5 Track 2D (`dev` -> blind `holdout`)."
  def item_floor_bp, do: @item_floor_bp
  def cluster_mean_floor_bp, do: @cluster_mean_floor_bp

  @doc """
  Detects up to #{@max_patterns} cross-source emerging weak-signal patterns from
  recent quiet/waiting pool items. Never interrupts Home.
  """
  def detect(items, portrait_statements, now_ms \\ SystemsClock.system_time(:millisecond))

  def detect(items, portrait_statements, now_ms)
      when is_list(items) and is_integer(now_ms) do
    portrait_terms = extract_portrait_terms(portrait_statements)

    eligible =
      items
      |> Enum.filter(&eligible_item?(&1, now_ms))
      |> Enum.uniq_by(&(&1.url || &1.id))

    if length(eligible) < 2 do
      []
    else
      indexed =
        Enum.map(eligible, fn item ->
          anchors = item_anchors(item, portrait_terms)
          {item, anchors}
        end)

      indexed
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
      |> Enum.take(@max_patterns)
      |> Enum.map(&Map.drop(&1, ["portrait_match", "newest_at_ms", "item_urls"]))
    end
  end

  def detect(_items, _portrait_statements, _now_ms), do: []

  defp eligible_item?(%MemberSourceItem{} = item, now_ms) do
    attention = item.attention || %{}
    bp = attention["weak_signal_bp"]
    outcome = attention["outcome"]
    decision = attention["decision"]
    at_ms = item_at_ms(item)

    item.baseline != true and
      item.relationship != "in_your_junk_folder" and
      outcome in @eligible_outcomes and
      decision != "resolved" and
      get_in(attention, ["assessment", "code"]) != true and
      is_integer(bp) and bp >= @item_floor_bp and bp <= 10_000 and
      is_integer(at_ms) and now_ms - at_ms <= @window_ms and now_ms - at_ms >= -60_000
  end

  defp eligible_item?(_other, _now_ms), do: false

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
        kind not in ~w(exclusion preference alias),
        raw <- e["watch"] || [],
        term = extract_watch_term(raw),
        is_binary(term) and term != "",
        not MapSet.member?(excluded, String.downcase(term)),
        uniq: true do
      term
    end
  end

  defp extract_portrait_terms(_other), do: []

  defp extract_watch_term("term:" <> t), do: String.trim(t)
  defp extract_watch_term("repo:" <> r), do: String.trim(r)
  defp extract_watch_term(_other), do: nil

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
      |> Enum.map(fn [_, phrase] -> String.trim(phrase) end)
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

    cross_source? =
      length(toolkits) >= 2 or
        (portrait? and distinct_mail_senders?(unique_items))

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

    if length(unique_items) >= 2 and cross_source? and top2_mean >= @cluster_mean_floor_bp do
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

  defp distinct_mail_senders?(items) do
    mail_only? = Enum.all?(items, &(&1.toolkit in ~w(gmail outlook)))

    if mail_only? do
      senders =
        items
        |> Enum.map(&extract_sender/1)
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()

      threads =
        items
        |> Enum.map(&(get_in(&1.provider_ids || %{}, ["threadId"]) || &1.url))
        |> Enum.uniq()

      length(senders) >= 2 and length(threads) >= 2
    else
      false
    end
  end

  defp extract_sender(%MemberSourceItem{facts: facts, quote: quote}) do
    raw =
      [
        is_map(facts) && (facts["from"] || facts["sender"]),
        is_map(quote) && quote["author"]
      ]
      |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))

    case raw do
      text when is_binary(text) ->
        case Regex.run(@email_re, text) do
          [email] -> String.downcase(email)
          _ -> text |> String.trim() |> String.downcase() |> String.slice(0, 80)
        end

      _ ->
        nil
    end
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
