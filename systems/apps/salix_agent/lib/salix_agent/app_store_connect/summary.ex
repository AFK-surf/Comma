defmodule SalixAgent.AppStoreConnect.Summary do
  @moduledoc """
  Cross-domain concurrent Studio summary aggregator (8 lightweight probes with
  strictly bounded concurrency and `SystemsClock` deadline propagation).
  """

  alias SalixAgent.AppStoreConnect.{HTTP, Sales}

  @summary_views ~w(testflight aso app-review sales-reports xcode-cloud app-info iap app-clips)

  @spec fetch_studio_summary(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def fetch_studio_summary(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    with :ok <- HTTP.validate_id(app_id, :invalid_app_id) do
      budget_ms = HTTP.clamp_int(Keyword.get(opts, :budget_ms), 3_500, 200, 10_000)
      deadline_ms = SystemsClock.monotonic_time(:millisecond) + budget_ms
      receive_timeout = min(Keyword.get(opts, :receive_timeout, 3_000), budget_ms)

      probe_opts =
        opts
        |> Keyword.put(:deadline_ms, deadline_ms)
        |> Keyword.put(:receive_timeout, receive_timeout)

      results =
        @summary_views
        |> SystemsClock.async_stream(
          fn view -> {view, probe_view(view, credentials, app_id, probe_opts)} end,
          max_concurrency: length(@summary_views),
          timeout: budget_ms + 500,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.zip(@summary_views)
        |> Enum.map(fn
          {{:ok, {view, res}}, _expected} -> {view, res}
          {{:exit, _reason}, view} -> {view, {:ok, %{status: :unavailable}}}
        end)

      if Enum.any?(results, &match?({_view, {:error, :unauthorized}}, &1)) do
        {:error, :unauthorized}
      else
        facts =
          Enum.map(results, fn
            {view, {:ok, fact}} -> {view, fact}
            {view, {:error, _reason}} -> {view, %{status: :unavailable}}
          end)

        partial? = Enum.any?(facts, fn {_view, fact} -> fact[:status] == :unavailable end)

        {:ok,
         %{
           app_id: app_id,
           generated_at: DateTime.to_iso8601(SystemsClock.utc_now()),
           partial: partial?,
           facts: facts
         }}
      end
    end
  end

  # ---- Probes ----

  defp probe_view("testflight", credentials, app_id, opts) do
    query = [
      {"filter[app]", app_id},
      {"sort", "-uploadedDate"},
      {"limit", "10"},
      {"fields[builds]", "version,processingState,expired,expirationDate,uploadedDate"}
    ]

    with {:ok, resp} <- HTTP.asc_request(credentials, :get, "/builds", query, nil, opts) do
      builds = resp |> Map.get("data", []) |> List.wrap()
      now = SystemsClock.utc_now()

      {processing, invalid, active, expiring_soon, min_days, latest_ver} =
        Enum.reduce(builds, {0, 0, 0, 0, nil, nil}, fn item,
                                                       {proc, inv, act, exp_c, min_d, lat} ->
          attrs = Map.get(item, "attributes") || %{}
          state = Map.get(attrs, "processingState")
          expired? = Map.get(attrs, "expired") == true
          lat = lat || Map.get(attrs, "version")

          cond do
            state == "PROCESSING" ->
              {proc + 1, inv, act, exp_c, min_d, lat}

            state in ["FAILED", "INVALID"] ->
              {proc, inv + 1, act, exp_c, min_d, lat}

            expired? ->
              {proc, inv, act, exp_c, min_d, lat}

            true ->
              case days_until_expiration(Map.get(attrs, "expirationDate"), now) do
                d when is_integer(d) and d >= 0 and d <= 7 ->
                  next_min = if is_nil(min_d), do: d, else: min(min_d, d)
                  {proc, inv, act + 1, exp_c + 1, next_min, lat}

                _ ->
                  {proc, inv, act + 1, exp_c, min_d, lat}
              end
          end
        end)

      {:ok,
       %{
         status: :ok,
         total: length(builds),
         active: active,
         processing: processing,
         invalid: invalid,
         expiring_soon: expiring_soon,
         min_expiring_days: min_days,
         latest_version: latest_ver
       }}
    end
  end

  defp probe_view("aso", credentials, app_id, opts) do
    query = [
      {"sort", "-createdDate"},
      {"limit", "20"},
      {"include", "response"},
      {"fields[customerReviews]", "rating,createdDate"},
      {"fields[customerReviewResponses]", "state"}
    ]

    with {:ok, resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/customerReviews",
             query,
             nil,
             opts
           ) do
      reviews = resp |> Map.get("data", []) |> List.wrap()

      resp_ids =
        resp |> HTTP.index_included("customerReviewResponses") |> Map.keys() |> MapSet.new()

      {unanswered, unanswered_low, rating_sum, rating_cnt} =
        Enum.reduce(reviews, {0, 0, 0, 0}, fn rev, {unans, unans_low, r_sum, r_cnt} ->
          rating = get_in(rev, ["attributes", "rating"])
          resp_id = HTTP.relationship_id(rev, "response")

          has_resp? =
            is_binary(resp_id) and
              (MapSet.size(resp_ids) == 0 or MapSet.member?(resp_ids, resp_id))

          {r_sum, r_cnt} =
            if is_integer(rating) and rating >= 1 and rating <= 5,
              do: {r_sum + rating, r_cnt + 1},
              else: {r_sum, r_cnt}

          if has_resp? do
            {unans, unans_low, r_sum, r_cnt}
          else
            low_inc = if is_integer(rating) and rating <= 3, do: 1, else: 0
            {unans + 1, unans_low + low_inc, r_sum, r_cnt}
          end
        end)

      {:ok,
       %{
         status: :ok,
         recent_count: length(reviews),
         unanswered: unanswered,
         unanswered_low: unanswered_low,
         avg_rating: if(rating_cnt > 0, do: Float.round(rating_sum / rating_cnt, 1))
       }}
    end
  end

  defp probe_view("app-review", credentials, app_id, opts) do
    query = [
      {"limit", "5"},
      {"fields[appStoreVersions]", "versionString,appStoreState,platform"}
    ]

    with {:ok, resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/appStoreVersions",
             query,
             nil,
             opts
           ) do
      versions =
        resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn item ->
          attrs = Map.get(item, "attributes") || %{}
          %{version: Map.get(attrs, "versionString"), state: Map.get(attrs, "appStoreState")}
        end)

      chosen =
        Enum.find(
          versions,
          &(&1.state in ~w(REJECTED METADATA_REJECTED INVALID_BINARY DEVELOPER_REJECTED))
        ) ||
          Enum.find(versions, &(&1.state == "IN_REVIEW")) ||
          Enum.find(
            versions,
            &(&1.state in ~w(WAITING_FOR_REVIEW PENDING_DEVELOPER_RELEASE PENDING_APPLE_RELEASE PROCESSING_FOR_APP_STORE))
          ) ||
          Enum.find(versions, &(&1.state == "PREPARE_FOR_SUBMISSION")) ||
          List.first(versions)

      {:ok, %{status: :ok, version: chosen && chosen.version, state: chosen && chosen.state}}
    end
  end

  defp probe_view("sales-reports", credentials, app_id, opts) do
    vendor_number = HTTP.fetch_str(credentials, [:vendor_number, "vendor_number"])

    if is_nil(vendor_number) do
      {:ok, %{status: :ok, vendor_available: false}}
    else
      yesterday = Date.add(DateTime.to_date(SystemsClock.utc_now()), -1)
      dow = Date.day_of_week(yesterday)
      last_sunday = if dow == 7, do: yesterday, else: Date.add(yesterday, -dow)

      case Sales.fetch_single_report_summary(
             credentials,
             vendor_number,
             "WEEKLY",
             Date.to_iso8601(last_sunday),
             app_id,
             opts
           ) do
        {:ok, summary} ->
          {:ok, %{status: :ok, vendor_available: true, period: :week, units: summary.units}}

        {:error, :not_found} ->
          case Sales.fetch_single_report_summary(
                 credentials,
                 vendor_number,
                 "DAILY",
                 Date.to_iso8601(yesterday),
                 app_id,
                 opts
               ) do
            {:ok, summary} ->
              {:ok, %{status: :ok, vendor_available: true, period: :day, units: summary.units}}

            {:error, :not_found} ->
              {:ok, %{status: :ok, vendor_available: true, period: :none, units: 0}}

            {:error, reason} ->
              {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp probe_view("xcode-cloud", credentials, app_id, opts) do
    case HTTP.asc_request(credentials, :get, "/apps/#{app_id}/ciProduct", [], nil, opts) do
      {:ok, %{"data" => %{"id" => product_id}}} when is_binary(product_id) ->
        query = [
          {"sort", "-number"},
          {"limit", "1"},
          {"fields[ciBuildRuns]", "number,executionProgress,completionStatus"}
        ]

        with {:ok, runs_resp} <-
               HTTP.asc_request(
                 credentials,
                 :get,
                 "/ciProducts/#{product_id}/buildRuns",
                 query,
                 nil,
                 opts
               ) do
          latest = runs_resp |> Map.get("data", []) |> List.wrap() |> List.first()
          attrs = (latest && Map.get(latest, "attributes")) || %{}

          {:ok,
           %{
             status: :ok,
             configured: true,
             has_runs: not is_nil(latest),
             number: Map.get(attrs, "number"),
             execution_progress: Map.get(attrs, "executionProgress"),
             completion_status: Map.get(attrs, "completionStatus")
           }}
        end

      {:ok, _} ->
        {:ok, %{status: :ok, configured: false}}

      {:error, :not_found} ->
        {:ok, %{status: :ok, configured: false}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp probe_view("app-info", credentials, app_id, opts) do
    query = [{"limit", "2"}, {"fields[appInfos]", "appStoreState"}]

    with {:ok, resp} <-
           HTTP.asc_request(credentials, :get, "/apps/#{app_id}/appInfos", query, nil, opts) do
      states =
        resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(&get_in(&1, ["attributes", "appStoreState"]))
        |> Enum.reject(&is_nil/1)

      chosen =
        Enum.find(states, &(&1 in ~w(REJECTED DEVELOPER_REJECTED METADATA_REJECTED))) ||
          Enum.find(states, &(&1 in ~w(IN_REVIEW WAITING_FOR_REVIEW))) ||
          Enum.find(states, &(&1 == "PREPARE_FOR_SUBMISSION")) ||
          List.first(states)

      {:ok, %{status: :ok, state: chosen}}
    end
  end

  defp probe_view("iap", credentials, app_id, opts) do
    query = [{"limit", "50"}, {"fields[inAppPurchases]", "state"}]

    with {:ok, resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/inAppPurchasesV2",
             query,
             nil,
             opts
           ) do
      items = resp |> Map.get("data", []) |> List.wrap()

      {attention, in_review} =
        Enum.reduce(items, {0, 0}, fn item, {att, rev} ->
          case get_in(item, ["attributes", "state"]) do
            s when s in ~w(MISSING_METADATA DEVELOPER_ACTION_NEEDED REJECTED) -> {att + 1, rev}
            s when s in ~w(WAITING_FOR_REVIEW IN_REVIEW) -> {att, rev + 1}
            _ -> {att, rev}
          end
        end)

      {:ok, %{status: :ok, total: length(items), attention: attention, in_review: in_review}}
    end
  end

  defp probe_view("app-clips", credentials, app_id, opts) do
    query = [{"limit", "10"}, {"fields[appClips]", "bundleId"}]

    with {:ok, resp} <-
           HTTP.asc_request(credentials, :get, "/apps/#{app_id}/appClips", query, nil, opts) do
      {:ok, %{status: :ok, count: resp |> Map.get("data", []) |> List.wrap() |> length()}}
    end
  end

  defp days_until_expiration(iso_str, now) when is_binary(iso_str) do
    case DateTime.from_iso8601(iso_str) do
      {:ok, dt, _offset} ->
        diff_secs = DateTime.diff(dt, now, :second)
        if diff_secs >= 0, do: max(1, div(diff_secs + 86_399, 86_400)), else: -1

      _ ->
        nil
    end
  end

  defp days_until_expiration(_, _), do: nil
end
