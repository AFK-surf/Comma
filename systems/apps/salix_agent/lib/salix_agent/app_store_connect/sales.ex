defmodule SalixAgent.AppStoreConnect.Sales do
  @moduledoc """
  App Store Connect Sales & Trends reports (`GET /v1/salesReports`):
  bounded-gunzip TSV parsing and multi-day/period/country rollups.
  """

  alias SalixAgent.AppStoreConnect.{HTTP, JWT}

  @valid_report_types ~w(SALES PRE_ORDER NEWSSTAND SUBSCRIPTION SUBSCRIPTION_EVENT SUBSCRIBER)
  @valid_sub_types ~w(SUMMARY DETAILED)
  @valid_frequencies ~w(DAILY WEEKLY MONTHLY YEARLY)
  @valid_report_date_regex ~r/\A\d{4}(-\d{2}(-\d{2})?)?\z/

  @spec get_sales_report(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_sales_report(credentials, params, opts \\ [])
      when is_map(credentials) and is_map(params) and is_list(opts) do
    vendor_number = HTTP.fetch_str(params, ["vendor_number", :vendor_number])
    report_type = HTTP.fetch_str(params, ["report_type", :report_type]) || "SALES"
    report_sub_type = HTTP.fetch_str(params, ["report_sub_type", :report_sub_type]) || "SUMMARY"
    frequency = HTTP.fetch_str(params, ["frequency", :frequency]) || "DAILY"
    report_date = HTTP.fetch_str(params, ["report_date", :report_date])
    version = HTTP.fetch_str(params, ["version", :version])
    days = HTTP.fetch_val(params, ["days", :days])
    filter_app_id = HTTP.fetch_str(params, ["app_id", :app_id])
    filter_sku = HTTP.fetch_str(params, ["sku", :sku])

    cond do
      is_nil(vendor_number) or HTTP.validate_id(vendor_number, :invalid_vendor_number) != :ok ->
        {:error, :invalid_vendor_number}

      report_type not in @valid_report_types ->
        {:error, :invalid_report_type}

      report_sub_type not in @valid_sub_types ->
        {:error, :invalid_report_sub_type}

      frequency not in @valid_frequencies ->
        {:error, :invalid_frequency}

      is_integer(days) and days > 0 ->
        bounded_days = min(days, 60)
        end_date = resolve_end_date(HTTP.fetch_str(params, ["end_date", :end_date]))

        include_prev? =
          case HTTP.fetch_val(params, ["include_previous_period", :include_previous_period]) do
            b when is_boolean(b) -> b
            _ -> bounded_days <= 30
          end

        fetch_daily_series(
          credentials,
          vendor_number,
          report_type,
          report_sub_type,
          version,
          end_date,
          bounded_days,
          include_prev?,
          filter_app_id,
          filter_sku,
          opts
        )

      is_binary(report_date) and Regex.match?(@valid_report_date_regex, report_date) ->
        fetch_single_day_summary(
          credentials,
          vendor_number,
          report_type,
          report_sub_type,
          frequency,
          report_date,
          version,
          filter_app_id,
          filter_sku,
          opts
        )

      true ->
        {:error, :invalid_report_date}
    end
  end

  # ---- Internal helpers ----

  @doc false
  def fetch_single_report_summary(
        credentials,
        vendor_number,
        frequency,
        report_date,
        app_id,
        opts
      ) do
    case fetch_single_sales_report(
           credentials,
           vendor_number,
           "SALES",
           "SUMMARY",
           frequency,
           report_date,
           nil,
           opts
         ) do
      {:ok, raw_rows} ->
        summary = raw_rows |> filter_sales_rows(app_id, nil) |> summarize_sales_rows()
        {:ok, summary}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_single_day_summary(
         credentials,
         vendor_number,
         report_type,
         report_sub_type,
         frequency,
         report_date,
         version,
         filter_app_id,
         filter_sku,
         opts
       ) do
    case fetch_single_sales_report(
           credentials,
           vendor_number,
           report_type,
           report_sub_type,
           frequency,
           report_date,
           version,
           opts
         ) do
      {:ok, raw_rows} ->
        rows = filter_sales_rows(raw_rows, filter_app_id, filter_sku)
        summary = summarize_sales_rows(rows)

        {:ok,
         %{
           "vendor_number" => vendor_number,
           "report_type" => report_type,
           "report_sub_type" => report_sub_type,
           "frequency" => frequency,
           "report_date" => report_date,
           "total_units" => summary.units,
           "proceeds_by_currency" => summary.proceeds_by_currency,
           "units_by_country" => summary.units_by_country,
           "row_count" => length(rows),
           "rows" => Enum.take(rows, 200)
         }}

      {:error, :not_found} ->
        {:ok,
         %{
           "vendor_number" => vendor_number,
           "report_type" => report_type,
           "report_sub_type" => report_sub_type,
           "frequency" => frequency,
           "report_date" => report_date,
           "total_units" => 0,
           "proceeds_by_currency" => %{},
           "units_by_country" => %{},
           "row_count" => 0,
           "rows" => []
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_end_date(str) when is_binary(str) do
    case Date.from_iso8601(str) do
      {:ok, d} -> d
      _ -> Date.add(DateTime.to_date(SystemsClock.utc_now()), -1)
    end
  end

  defp resolve_end_date(_), do: Date.add(DateTime.to_date(SystemsClock.utc_now()), -1)

  defp fetch_daily_series(
         credentials,
         vendor_number,
         report_type,
         report_sub_type,
         version,
         end_date,
         days,
         include_prev?,
         filter_app_id,
         filter_sku,
         opts
       ) do
    current_dates =
      for offset <- (days - 1)..0//-1, do: Date.add(end_date, -offset) |> Date.to_iso8601()

    prev_dates =
      if include_prev? do
        for offset <- (days * 2 - 1)..days//-1,
            do: Date.add(end_date, -offset) |> Date.to_iso8601()
      else
        []
      end

    fetched =
      (prev_dates ++ current_dates)
      |> SystemsClock.async_stream(
        fn date_str ->
          case fetch_single_sales_report(
                 credentials,
                 vendor_number,
                 report_type,
                 report_sub_type,
                 "DAILY",
                 date_str,
                 version,
                 opts
               ) do
            {:ok, raw_rows} ->
              s =
                raw_rows |> filter_sales_rows(filter_app_id, filter_sku) |> summarize_sales_rows()

              {:ok,
               %{
                 "date" => date_str,
                 "units" => s.units,
                 "proceeds_by_currency" => s.proceeds_by_currency,
                 "units_by_country" => s.units_by_country
               }}

            {:error, :not_found} ->
              {:ok,
               %{
                 "date" => date_str,
                 "units" => 0,
                 "proceeds_by_currency" => %{},
                 "units_by_country" => %{}
               }}

            {:error, reason} ->
              {:error, reason}
          end
        end,
        max_concurrency: 6,
        timeout: 30_000,
        on_timeout: :kill_task,
        ordered: true
      )
      |> Enum.reduce_while({:ok, []}, fn
        {:ok, {:ok, entry}}, {:ok, acc} -> {:cont, {:ok, [entry | acc]}}
        {:ok, {:error, reason}}, _acc -> {:halt, {:error, reason}}
        {:exit, _reason}, _acc -> {:halt, {:error, :deadline_exceeded}}
      end)

    case fetched do
      {:ok, reversed} ->
        {prev_series, series} = reversed |> Enum.reverse() |> Enum.split(length(prev_dates))
        agg = aggregate_series(series)

        previous_period =
          if include_prev? and prev_series != [] do
            prev_agg = aggregate_series(prev_series)

            %{
              "start_date" => List.first(prev_dates),
              "end_date" => List.last(prev_dates),
              "units" => prev_agg.units,
              "proceeds_by_currency" => prev_agg.proceeds_by_currency,
              "units_by_country" => prev_agg.units_by_country
            }
          end

        {:ok,
         %{
           "vendor_number" => vendor_number,
           "report_type" => report_type,
           "report_sub_type" => report_sub_type,
           "frequency" => "DAILY",
           "days" => days,
           "start_date" => List.first(current_dates),
           "end_date" => List.last(current_dates),
           "last_7_days_units" => series |> Enum.take(-7) |> Enum.reduce(0, &(&1["units"] + &2)),
           "last_30_days_units" =>
             if(days >= 30, do: series |> Enum.take(-30) |> Enum.reduce(0, &(&1["units"] + &2))),
           "total_units" => agg.units,
           "proceeds_by_currency" => agg.proceeds_by_currency,
           "units_by_country" => agg.units_by_country,
           "previous_period" => previous_period,
           "daily_series" => series,
           "recent" => series |> Enum.reverse() |> Enum.take(7)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp aggregate_series(series) do
    %{
      units: Enum.reduce(series, 0, &(&1["units"] + &2)),
      proceeds_by_currency:
        Enum.reduce(series, %{}, &merge_numeric_maps(&2, &1["proceeds_by_currency"])),
      units_by_country: Enum.reduce(series, %{}, &merge_int_maps(&2, &1["units_by_country"]))
    }
  end

  defp fetch_single_sales_report(
         credentials,
         vendor_number,
         report_type,
         report_sub_type,
         frequency,
         report_date,
         version,
         opts
       ) do
    query =
      [
        {"filter[vendorNumber]", vendor_number},
        {"filter[reportType]", report_type},
        {"filter[reportSubType]", report_sub_type},
        {"filter[frequency]", frequency},
        {"filter[reportDate]", report_date}
      ]
      |> HTTP.maybe_add_query("filter[version]", version)

    with {:ok, jwt} <- JWT.sign(credentials, opts) do
      url = HTTP.build_url(HTTP.asc_base_url(opts), "/salesReports", query)

      headers = [
        {"authorization", "Bearer " <> jwt},
        {"accept", "application/a-gzip"}
      ]

      with {:ok, raw_body} <- HTTP.http_raw(:get, url, headers, nil, opts),
           {:ok, tsv} <- HTTP.maybe_gunzip(raw_body) do
        {:ok, parse_sales_tsv(tsv)}
      end
    end
  end

  defp parse_sales_tsv(tsv) when is_binary(tsv) do
    tsv
    |> HTTP.parse_generic_tsv()
    |> Enum.map(fn row ->
      %{
        "sku" => Map.get(row, "SKU"),
        "title" => Map.get(row, "Title"),
        "apple_identifier" => Map.get(row, "Apple Identifier"),
        "product_type" => Map.get(row, "Product Type Identifier"),
        "units" => HTTP.parse_int_or_zero(Map.get(row, "Units")),
        "developer_proceeds" => HTTP.parse_float_or_zero(Map.get(row, "Developer Proceeds")),
        "customer_price" => HTTP.parse_float_or_zero(Map.get(row, "Customer Price")),
        "currency_of_proceeds" => Map.get(row, "Currency of Proceeds"),
        "customer_currency" => Map.get(row, "Customer Currency"),
        "country_code" => Map.get(row, "Country Code"),
        "begin_date" => Map.get(row, "Begin Date"),
        "end_date" => Map.get(row, "End Date")
      }
    end)
  end

  defp filter_sales_rows(rows, filter_app_id, filter_sku) do
    Enum.filter(rows, fn row ->
      (is_nil(filter_app_id) or row["apple_identifier"] == filter_app_id) and
        (is_nil(filter_sku) or row["sku"] == filter_sku)
    end)
  end

  defp summarize_sales_rows(rows) do
    Enum.reduce(rows, %{units: 0, proceeds_by_currency: %{}, units_by_country: %{}}, fn row,
                                                                                        acc ->
      units = row["units"] || 0
      proceeds = (row["developer_proceeds"] || 0.0) * units
      currency = row["currency_of_proceeds"]
      country = row["country_code"]

      proceeds_map =
        if is_binary(currency) and currency != "" and proceeds != 0.0 do
          Map.update(acc.proceeds_by_currency, currency, Float.round(proceeds, 2), fn prev ->
            Float.round(prev + proceeds, 2)
          end)
        else
          acc.proceeds_by_currency
        end

      country_map =
        if is_binary(country) and country != "" and units != 0 do
          Map.update(acc.units_by_country, country, units, &(&1 + units))
        else
          acc.units_by_country
        end

      %{
        units: acc.units + units,
        proceeds_by_currency: proceeds_map,
        units_by_country: country_map
      }
    end)
  end

  defp merge_numeric_maps(a, b), do: Map.merge(a, b, fn _k, v1, v2 -> Float.round(v1 + v2, 2) end)
  defp merge_int_maps(a, b), do: Map.merge(a, b, fn _k, v1, v2 -> v1 + v2 end)
end
