defmodule SalixAgent.AppStoreConnect.PublicMarket do
  @moduledoc """
  Zero-credential public App Store market intelligence:
  iTunes Lookup/Search, 43-country `X-Apple-Store-Front` search hints,
  batch app icon lookup, Top 200 RSS rankings, and keyword rank tracking.
  """

  alias SalixAgent.AppStoreConnect.HTTP

  @storefront_ids %{
    "us" => "143441",
    "cn" => "143465",
    "jp" => "143462",
    "gb" => "143444",
    "de" => "143443",
    "fr" => "143442",
    "kr" => "143466",
    "ca" => "143455",
    "au" => "143460",
    "tw" => "143470",
    "hk" => "143463",
    "sg" => "143464",
    "in" => "143467",
    "br" => "143503",
    "mx" => "143468",
    "es" => "143454",
    "it" => "143450",
    "nl" => "143452",
    "se" => "143456",
    "ch" => "143459",
    "ru" => "143469",
    "id" => "143476",
    "th" => "143475",
    "vn" => "143471",
    "my" => "143473",
    "ph" => "143474",
    "nz" => "143461",
    "ie" => "143449",
    "be" => "143446",
    "at" => "143445",
    "dk" => "143458",
    "no" => "143457",
    "fi" => "143447",
    "pt" => "143453",
    "pl" => "143478",
    "tr" => "143480",
    "sa" => "143479",
    "ae" => "143481",
    "il" => "143491",
    "za" => "143472",
    "ar" => "143505",
    "cl" => "143483",
    "co" => "143501"
  }

  @spec public_market(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def public_market(params, opts \\ [])

  def public_market(params, opts) when is_map(params) and is_list(opts) do
    action = HTTP.fetch_str(params, [:action, "action"]) || "search"
    country = HTTP.normalize_country(HTTP.fetch_str(params, [:country, "country"]) || "us")
    limit = HTTP.clamp_int(HTTP.fetch_val(params, [:limit, "limit"]), 10, 1, 50)

    case action do
      "lookup" -> lookup(params, country, opts)
      "search" -> search(params, country, limit, opts)
      "suggest" -> suggest(params, limit, opts)
      "category_rankings" -> category_rankings(params, country, opts)
      "keyword_ranks" -> keyword_ranks(params, country, opts)
      _ -> {:error, :invalid_action}
    end
  end

  def public_market(_, _), do: {:error, :invalid_params}

  @doc "Best-effort batch lookup of public App Store icon URLs (`%{app_id => icon_url}`)."
  @spec lookup_app_icons([String.t()], keyword()) :: %{String.t() => String.t()}
  def lookup_app_icons(app_ids, opts \\ []) when is_list(app_ids) and is_list(opts) do
    ids =
      app_ids
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.take(50)

    if ids == [] do
      %{}
    else
      url = HTTP.build_url(HTTP.itunes_base_url(opts), "/lookup", [{"id", Enum.join(ids, ",")}])

      case HTTP.http_json(:get, url, HTTP.public_headers(), nil, opts) do
        {:ok, body} ->
          body
          |> Map.get("results", [])
          |> List.wrap()
          |> Enum.reduce(%{}, fn item, acc ->
            norm = normalize_itunes_app(item)

            if is_binary(norm["app_id"]) and is_binary(norm["icon_url"]) do
              Map.put(acc, norm["app_id"], norm["icon_url"])
            else
              acc
            end
          end)

        _ ->
          %{}
      end
    end
  end

  # ---- Actions ----

  defp lookup(params, country, opts) do
    bundle_id = HTTP.fetch_str(params, [:bundle_id, "bundle_id"])
    app_id = HTTP.fetch_str(params, [:app_id, "app_id", :id, "id"])

    query =
      cond do
        is_binary(bundle_id) and bundle_id != "" ->
          [{"bundleId", bundle_id}, {"country", country}]

        is_binary(app_id) and app_id != "" ->
          [{"id", app_id}, {"country", country}]

        true ->
          nil
      end

    if is_nil(query) do
      {:error, :missing_lookup_identifier}
    else
      url = HTTP.build_url(HTTP.itunes_base_url(opts), "/lookup", query)

      with {:ok, body} <- HTTP.http_json(:get, url, HTTP.public_headers(), nil, opts) do
        results =
          body |> Map.get("results", []) |> List.wrap() |> Enum.map(&normalize_itunes_app/1)

        {:ok,
         %{
           "action" => "lookup",
           "country" => country,
           "result_count" => length(results),
           "results" => results
         }}
      end
    end
  end

  defp search(params, country, limit, opts) do
    term = HTTP.fetch_str(params, [:term, "term"])

    if not is_binary(term) or term == "" do
      {:error, :missing_search_term}
    else
      query = [
        {"term", term},
        {"country", country},
        {"entity", "software"},
        {"limit", Integer.to_string(limit)}
      ]

      url = HTTP.build_url(HTTP.itunes_base_url(opts), "/search", query)

      with {:ok, body} <- HTTP.http_json(:get, url, HTTP.public_headers(), nil, opts) do
        results =
          body |> Map.get("results", []) |> List.wrap() |> Enum.map(&normalize_itunes_app/1)

        {:ok,
         %{
           "action" => "search",
           "country" => country,
           "term" => term,
           "result_count" => length(results),
           "results" => results
         }}
      end
    end
  end

  defp suggest(params, limit, opts) do
    term = HTTP.fetch_str(params, [:term, "term"])
    suggest_country = (HTTP.fetch_str(params, [:country, "country"]) || "us") |> String.downcase()

    cond do
      not is_binary(term) or term == "" ->
        {:error, :missing_search_term}

      not Map.has_key?(@storefront_ids, suggest_country) ->
        {:error, :unsupported_country}

      true ->
        storefront_id = Map.fetch!(@storefront_ids, suggest_country)

        query = [
          {"clientApplication", "Software"},
          {"term", term},
          {"country", suggest_country}
        ]

        url =
          HTTP.build_url(
            HTTP.hints_base_url(opts),
            "/WebObjects/MZSearchHints.woa/wa/hints",
            query
          )

        headers = [{"X-Apple-Store-Front", "#{storefront_id}-1,29"} | HTTP.public_headers()]

        with {:ok, raw_body} <- HTTP.http_raw(:get, url, headers, nil, opts) do
          {:ok,
           %{
             "action" => "suggest",
             "country" => suggest_country,
             "term" => term,
             "suggestions" => parse_hints_response(raw_body) |> Enum.take(limit)
           }}
        end
    end
  end

  defp category_rankings(params, country, opts) do
    chart =
      case HTTP.fetch_str(params, [:chart, "chart"]) do
        "toppaid" -> "toppaid"
        "topgrossing" -> "topgrossing"
        _ -> "topfree"
      end

    chart_limit = HTTP.clamp_int(HTTP.fetch_val(params, [:limit, "limit"]), 200, 1, 200)

    explicit_genre =
      String.downcase(HTTP.fetch_str(params, [:genre_id, "genre_id"]) || "", :ascii)

    app_id = HTTP.fetch_str(params, [:app_id, "app_id", :id, "id"])
    bundle_id = HTTP.fetch_str(params, [:bundle_id, "bundle_id"])

    lookup_opts = chart_budget(opts)

    with {:ok, target_app_id, genre_id, primary_genre} <-
           resolve_category_target(app_id, bundle_id, explicit_genre, country, lookup_opts) do
      fetch = fn device ->
        fetch_rss_chart(country, chart, device, chart_limit, genre_id, target_app_id, opts)
      end

      iphone_chart = fetch.(:iphone)
      ipad_chart = fetch.(:ipad)

      {:ok,
       %{
         "action" => "category_rankings",
         "country" => country,
         "chart" => chart,
         "limit" => chart_limit,
         "app_id" => target_app_id,
         "genre_id" => genre_id,
         "primary_genre" => primary_genre,
         "checked_at" => SystemsClock.utc_now() |> DateTime.to_iso8601(),
         "iphone" => iphone_chart,
         "ipad" => ipad_chart
       }}
    end
  end

  defp resolve_category_target(app_id, bundle_id, explicit_genre, country, opts) do
    cond do
      explicit_genre != "" ->
        if explicit_genre == "all" or Regex.match?(~r/\A\d{1,12}\z/, explicit_genre) do
          cond do
            is_binary(app_id) and app_id != "" ->
              {:ok, app_id, explicit_genre, nil}

            is_binary(bundle_id) and bundle_id != "" ->
              case lookup(%{"bundle_id" => bundle_id}, country, opts) do
                {:ok, %{"results" => [first | _]}} ->
                  {:ok, first["app_id"], explicit_genre, first["primary_genre"]}

                {:ok, _} ->
                  {:ok, nil, explicit_genre, nil}

                {:error, reason} ->
                  {:error, reason}
              end

            true ->
              {:ok, nil, explicit_genre, nil}
          end
        else
          {:error, :invalid_genre_id}
        end

      (is_binary(app_id) and app_id != "") or (is_binary(bundle_id) and bundle_id != "") ->
        lookup_params =
          %{}
          |> HTTP.put_optional_str("app_id", app_id)
          |> HTTP.put_optional_str("bundle_id", bundle_id)

        with {:ok, %{"results" => results}} <- lookup(lookup_params, country, opts) do
          case results do
            [first | _] ->
              {:ok, first["app_id"] || app_id, first["primary_genre_id"], first["primary_genre"]}

            [] ->
              {:error, :not_found}
          end
        end

      true ->
        {:error, :missing_lookup_identifier}
    end
  end

  # Reserve time for each of the lookup and two feeds inside the 30-second tool deadline.
  defp chart_budget(opts) do
    deadline = SystemsClock.monotonic_time(:millisecond) + 9_000
    Keyword.update(opts, :deadline_ms, deadline, &min(&1, deadline))
  end

  defp fetch_rss_chart(country, chart, device, limit, genre_id, target_app_id, opts) do
    feed_name =
      case {chart, device} do
        {"topfree", :iphone} -> "topfreeapplications"
        {"toppaid", :iphone} -> "toppaidapplications"
        {"topgrossing", :iphone} -> "topgrossingapplications"
        {"topfree", :ipad} -> "topfreeipadapplications"
        {"toppaid", :ipad} -> "toppaidipadapplications"
        {"topgrossing", :ipad} -> "topgrossingipadapplications"
      end

    genre_seg =
      if is_binary(genre_id) and genre_id not in ["", "all"], do: "/genre=#{genre_id}", else: ""

    url =
      HTTP.build_url(
        HTTP.itunes_base_url(opts),
        "/#{country}/rss/#{feed_name}/limit=#{limit}#{genre_seg}/json",
        []
      )

    result =
      case HTTP.http_json(:get, url, HTTP.public_headers(), nil, chart_budget(opts)) do
        {:ok, %{"feed" => %{"entry" => entries} = feed}} ->
          chart_result(List.wrap(entries), target_app_id, limit, label(feed["updated"]))

        {:ok, _} ->
          unavailable_chart("invalid_feed")

        {:error, :not_found} ->
          unavailable_chart("not_found")

        {:error, _} ->
          unavailable_chart("request_failed")
      end

    Map.put(result, "device", Atom.to_string(device))
  end

  defp chart_result([], _, _, _), do: unavailable_chart("empty_feed")

  defp chart_result(entries, target, limit, updated) do
    size = length(entries)

    if size <= limit and Enum.all?(entries, &valid_entry?/1) and
         Enum.uniq_by(entries, &get_in(&1, ["id", "attributes", "im:id"])) == entries do
      ranked =
        Enum.with_index(entries, 1)
        |> Enum.map(fn {%{"id" => %{"attributes" => attrs}} = entry, rank} ->
          %{
            "rank" => rank,
            "app_id" => attrs["im:id"],
            "bundle_id" => attrs["im:bundleId"],
            "name" => label(entry["im:name"]),
            "artist" => label(entry["im:artist"])
          }
        end)

      match = Enum.find(ranked, &(&1["app_id"] == target))
      rank = match && match["rank"]

      %{
        "status" => "ok",
        "feed_updated_at" => updated,
        "rank" => rank,
        "display_rank" => if(rank, do: "##{rank}", else: target && ">#{size}"),
        "in_top_limit" => target && is_integer(rank),
        "chart_size" => size,
        "top_entries" => Enum.take(ranked, 10),
        "neighbors" => neighbors(ranked, rank)
      }
    else
      unavailable_chart("invalid_feed")
    end
  end

  defp neighbors(ranked, rank) when is_integer(rank) and rank > 10 do
    Enum.slice(ranked, rank - 3, 2) ++ Enum.slice(ranked, rank, 2)
  end

  defp neighbors(_, _), do: []

  defp valid_entry?(%{"id" => %{"attributes" => %{"im:id" => id}}}) when is_binary(id),
    do: Regex.match?(~r/\A[0-9]+\z/, id)

  defp valid_entry?(_), do: false

  defp label(%{"label" => value}) when is_binary(value), do: value
  defp label(_), do: nil

  defp unavailable_chart(reason) do
    %{
      "status" => "unavailable",
      "reason" => reason,
      "feed_updated_at" => nil,
      "rank" => nil,
      "display_rank" => nil,
      "in_top_limit" => nil,
      "chart_size" => nil,
      "top_entries" => [],
      "neighbors" => []
    }
  end

  defp keyword_ranks(params, country, opts) do
    app_id = HTTP.fetch_str(params, [:app_id, "app_id", :id, "id"])
    bundle_id = HTTP.fetch_str(params, [:bundle_id, "bundle_id"])
    rank_limit = HTTP.clamp_int(HTTP.fetch_val(params, [:limit, "limit"]), 200, 1, 200)

    keywords =
      HTTP.fetch_val(params, [:keywords, "keywords"])
      |> List.wrap()
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.take(20)

    cond do
      (is_nil(app_id) or app_id == "") and (is_nil(bundle_id) or bundle_id == "") ->
        {:error, :missing_lookup_identifier}

      keywords == [] ->
        {:error, :missing_keywords}

      true ->
        Enum.reduce_while(keywords, {:ok, []}, fn kw, {:ok, acc} ->
          query = [
            {"term", kw},
            {"country", country},
            {"entity", "software"},
            {"limit", Integer.to_string(rank_limit)}
          ]

          url = HTTP.build_url(HTTP.itunes_base_url(opts), "/search", query)

          case HTTP.http_json(:get, url, HTTP.public_headers(), nil, opts) do
            {:ok, body} ->
              results =
                body |> Map.get("results", []) |> List.wrap() |> Enum.map(&normalize_itunes_app/1)

              rank =
                results
                |> Enum.find_index(fn item ->
                  (is_binary(app_id) and item["app_id"] == app_id) or
                    (is_binary(bundle_id) and item["bundle_id"] == bundle_id)
                end)
                |> case do
                  idx when is_integer(idx) -> idx + 1
                  nil -> nil
                end

              entry = %{
                "keyword" => kw,
                "rank" => rank,
                "display_rank" => if(is_integer(rank), do: "##{rank}", else: ">#{rank_limit}"),
                "in_top_limit" => is_integer(rank),
                "total_results" => length(results),
                "top_competitors" =>
                  results
                  |> Enum.take(5)
                  |> Enum.with_index(1)
                  |> Enum.map(fn {r, idx} ->
                    %{
                      "rank" => idx,
                      "app_id" => r["app_id"],
                      "bundle_id" => r["bundle_id"],
                      "name" => r["name"]
                    }
                  end)
              }

              {:cont, {:ok, [entry | acc]}}

            {:error, reason} ->
              {:halt, {:error, reason}}
          end
        end)
        |> case do
          {:ok, reversed} ->
            {:ok,
             %{
               "action" => "keyword_ranks",
               "country" => country,
               "app_id" => app_id,
               "bundle_id" => bundle_id,
               "limit" => rank_limit,
               "checked_at" => SystemsClock.utc_now() |> DateTime.to_iso8601(),
               "rankings" => Enum.reverse(reversed)
             }}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  # ---- Parsing & normalization ----

  defp normalize_itunes_app(item) when is_map(item) do
    %{
      "app_id" => item["trackId"] && to_string(item["trackId"]),
      "bundle_id" => item["bundleId"],
      "name" => item["trackName"],
      "icon_url" => item["artworkUrl512"] || item["artworkUrl100"] || item["artworkUrl60"],
      "seller_name" => item["sellerName"],
      "version" => item["version"],
      "price" => item["price"],
      "formatted_price" => item["formattedPrice"],
      "average_user_rating" => item["averageUserRating"],
      "user_rating_count" => item["userRatingCount"],
      "primary_genre" => item["primaryGenreName"],
      "primary_genre_id" => item["primaryGenreId"] && to_string(item["primaryGenreId"]),
      "genres" => List.wrap(item["genres"]),
      "language_codes" =>
        item["languageCodesISO2A"]
        |> List.wrap()
        |> Enum.filter(&(is_binary(&1) and String.trim(&1) != "")),
      "track_view_url" => item["trackViewUrl"],
      "description" => item["description"],
      "release_notes" => item["releaseNotes"]
    }
  end

  defp normalize_itunes_app(_), do: %{}

  defp parse_hints_response(%{"hints" => hints}) when is_list(hints) do
    hints
    |> Enum.map(fn
      %{"term" => term} when is_binary(term) -> term
      term when is_binary(term) -> term
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp parse_hints_response(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} ->
        parse_hints_response(decoded)

      {:error, _} ->
        Regex.scan(~r/<key>term<\/key>\s*<string>([^<]+)<\/string>/s, body)
        |> Enum.map(fn [_, term] -> unescape_xml(term) end)
    end
  end

  defp parse_hints_response(_), do: []

  defp unescape_xml(str) do
    str
    |> String.replace("&amp;", "&")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&apos;", "'")
  end
end
