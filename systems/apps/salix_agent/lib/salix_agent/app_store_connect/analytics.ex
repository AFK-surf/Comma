defmodule SalixAgent.AppStoreConnect.Analytics do
  @moduledoc """
  App Store Connect Discovery Analytics: report requests, generated Discovery
  reports, bounded-gunzip TSV metric parsing, and enabling ONGOING/ONE_TIME_SNAPSHOT.
  """

  alias SalixAgent.AppStoreConnect.HTTP

  @spec get_analytics_summary(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_analytics_summary(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         {:ok, body} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/analyticsReportRequests",
             [{"limit", "50"}],
             nil,
             opts
           ) do
      requests =
        body
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn item ->
          attrs = Map.get(item, "attributes") || %{}

          %{
            "id" => Map.get(item, "id"),
            "access_type" => Map.get(attrs, "accessType"),
            "stopped_due_to_inactivity" => Map.get(attrs, "stoppedDueToInactivity", false)
          }
        end)

      active_ongoing =
        Enum.find(requests, fn r ->
          r["access_type"] == "ONGOING" and r["stopped_due_to_inactivity"] != true
        end)

      reports =
        if is_map(active_ongoing) and Keyword.get(opts, :include_reports, true) do
          fetch_analytics_reports(credentials, active_ongoing["id"], opts)
        else
          []
        end

      status =
        cond do
          is_nil(active_ongoing) -> "not_enabled"
          reports == [] -> "generating"
          true -> "ready"
        end

      metrics =
        if status == "ready" and Keyword.get(opts, :include_metrics, true) do
          fetch_analytics_discovery_metrics(credentials, reports, opts)
        else
          nil
        end

      {:ok,
       %{
         "app_id" => app_id,
         "count" => length(requests),
         "ongoing_enabled" => not is_nil(active_ongoing),
         "status" => status,
         "reports" => reports,
         "report_requests" => requests,
         "impressions" => metrics && metrics["impressions"],
         "page_views" => metrics && metrics["page_views"],
         "downloads" => metrics && metrics["downloads"],
         "conversion_rate" => metrics && metrics["conversion_rate"],
         "date_range" => metrics && metrics["date_range"],
         "metrics" => metrics
       }}
    end
  end

  @spec enable_analytics(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def enable_analytics(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    access_type =
      case Keyword.get(opts, :access_type) do
        "ONE_TIME_SNAPSHOT" -> "ONE_TIME_SNAPSHOT"
        _ -> "ONGOING"
      end

    with :ok <- HTTP.validate_id(app_id, :invalid_app_id) do
      payload = %{
        "data" => %{
          "type" => "analyticsReportRequests",
          "attributes" => %{"accessType" => access_type},
          "relationships" => %{
            "app" => %{"data" => %{"type" => "apps", "id" => app_id}}
          }
        }
      }

      case HTTP.asc_request(credentials, :post, "/analyticsReportRequests", [], payload, opts) do
        {:ok, body} ->
          data = Map.get(body, "data") || %{}
          attrs = Map.get(data, "attributes") || %{}

          {:ok,
           %{
             "app_id" => app_id,
             "already_enabled" => false,
             "status" => "generating",
             "report_request" => %{
               "id" => Map.get(data, "id"),
               "access_type" => Map.get(attrs, "accessType", access_type),
               "stopped_due_to_inactivity" => Map.get(attrs, "stoppedDueToInactivity", false)
             }
           }}

        {:error, {:conflict, _detail}} ->
          with {:ok, summary} <- get_analytics_summary(credentials, app_id, opts) do
            existing =
              Enum.find(summary["report_requests"], &(&1["access_type"] == access_type)) ||
                List.first(summary["report_requests"])

            {:ok,
             %{
               "app_id" => app_id,
               "already_enabled" => true,
               "status" => summary["status"],
               "report_request" => existing
             }}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # ---- Internal helpers ----

  defp fetch_analytics_reports(credentials, req_id, opts) when is_binary(req_id) do
    case HTTP.asc_request(
           credentials,
           :get,
           "/analyticsReportRequests/#{req_id}/reports",
           [{"limit", "50"}],
           nil,
           opts
         ) do
      {:ok, resp} ->
        resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.filter(&(Map.get(&1, "type") == "analyticsReports"))
        |> Enum.map(fn item ->
          attrs = Map.get(item, "attributes") || %{}

          %{
            "id" => Map.get(item, "id"),
            "name" => Map.get(attrs, "name"),
            "category" => Map.get(attrs, "category")
          }
        end)

      _ ->
        []
    end
  end

  defp fetch_analytics_reports(_, _, _), do: []

  defp fetch_analytics_discovery_metrics(credentials, reports, opts) when is_list(reports) do
    engagement_report =
      Enum.find(reports, fn r ->
        name = String.downcase(r["name"] || "")

        r["category"] == "APP_STORE_ENGAGEMENT" and
          String.contains?(name, "discovery and engagement")
      end) || Enum.find(reports, &(&1["category"] == "APP_STORE_ENGAGEMENT"))

    downloads_report =
      Enum.find(reports, fn r ->
        name = String.downcase(r["name"] || "")
        r["category"] == "APP_STORE_COMMERCE" and String.contains?(name, "download")
      end)

    with %{"id" => eng_id} when is_binary(eng_id) <- engagement_report,
         {:ok, eng_meta, eng_rows} <- fetch_latest_analytics_tsv(credentials, eng_id, opts) do
      {impressions, page_views, dates} = parse_engagement_tsv_rows(eng_rows)

      downloads =
        case downloads_report do
          %{"id" => dl_id} when is_binary(dl_id) ->
            case fetch_latest_analytics_tsv(
                   credentials,
                   dl_id,
                   Keyword.put(opts, :preferred_granularity, eng_meta.granularity)
                 ) do
              {:ok, _dl_meta, dl_rows} -> parse_downloads_tsv_rows(dl_rows)
              _ -> nil
            end

          _ ->
            nil
        end

      conversion_rate =
        if is_integer(downloads) and is_integer(impressions) and impressions > 0 do
          Float.round(downloads * 100.0 / impressions, 2)
        end

      date_range =
        case dates do
          [] ->
            if is_binary(eng_meta.processing_date) do
              %{
                "start_date" => eng_meta.processing_date,
                "end_date" => eng_meta.processing_date,
                "granularity" => eng_meta.granularity
              }
            end

          list ->
            sorted = Enum.sort(list)

            %{
              "start_date" => List.first(sorted),
              "end_date" => List.last(sorted),
              "granularity" => eng_meta.granularity
            }
        end

      %{
        "impressions" => impressions,
        "page_views" => page_views,
        "downloads" => downloads,
        "conversion_rate" => conversion_rate,
        "granularity" => eng_meta.granularity,
        "date_range" => date_range
      }
    else
      _ -> nil
    end
  end

  defp fetch_latest_analytics_tsv(credentials, report_id, opts) do
    granularities =
      case Keyword.get(opts, :preferred_granularity) do
        g when is_binary(g) and g != "" -> Enum.uniq([g, "MONTHLY", "WEEKLY", "DAILY"])
        _ -> ["MONTHLY", "WEEKLY", "DAILY"]
      end

    instance =
      Enum.find_value(granularities, fn gran ->
        case HTTP.asc_request(
               credentials,
               :get,
               "/analyticsReports/#{report_id}/instances",
               [{"filter[granularity]", gran}, {"limit", "5"}],
               nil,
               opts
             ) do
          {:ok, resp} ->
            resp
            |> Map.get("data", [])
            |> List.wrap()
            |> Enum.sort_by(&get_in(&1, ["attributes", "processingDate"]), :desc)
            |> List.first()

          _ ->
            nil
        end
      end)

    with %{"id" => inst_id} <- instance,
         {:ok, seg_resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/analyticsReportInstances/#{inst_id}/segments",
             [{"limit", "5"}],
             nil,
             opts
           ),
         %{"attributes" => %{"url" => seg_url}} <-
           seg_resp |> Map.get("data", []) |> List.wrap() |> List.first(),
         true <- is_binary(seg_url) and seg_url != "",
         {:ok, raw} <- HTTP.http_raw(:get, seg_url, [], nil, opts),
         {:ok, tsv} <- HTTP.maybe_gunzip(raw) do
      attrs = Map.get(instance, "attributes") || %{}

      meta = %{
        granularity: Map.get(attrs, "granularity"),
        processing_date: Map.get(attrs, "processingDate")
      }

      {:ok, meta, HTTP.parse_generic_tsv(tsv)}
    else
      _ -> {:error, :no_analytics_data}
    end
  end

  defp parse_engagement_tsv_rows(rows) do
    Enum.reduce(rows, {0, 0, []}, fn row, {imp, pv, dates} ->
      event = row |> Map.get("Event", "") |> String.trim() |> String.downcase()
      counts = HTTP.parse_int_or_zero(Map.get(row, "Counts"))
      date = row |> Map.get("Date") |> then(fn d -> if is_binary(d) and d != "", do: d end)
      next_dates = if date, do: [date | dates], else: dates

      cond do
        event == "impression" -> {imp + counts, pv, next_dates}
        event in ["page view", "product page view"] -> {imp, pv + counts, next_dates}
        true -> {imp, pv, next_dates}
      end
    end)
  end

  defp parse_downloads_tsv_rows(rows) do
    Enum.reduce(rows, 0, fn row, acc ->
      acc + HTTP.parse_int_or_zero(Map.get(row, "Counts"))
    end)
  end
end
