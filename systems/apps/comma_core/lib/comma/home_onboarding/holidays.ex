defmodule Comma.HomeOnboarding.Holidays do
  @moduledoc """
  Pure deterministic next-holiday calculator for `default:next_holiday` (`1×1`).

  Zero LLM calls, zero network calls, <100µs execution. Evaluates both `today.year`
  and `today.year + 1` so cross-year boundaries (e.g., late December -> New Year's Day)
  always resolve accurately across `CN`, `US`, `JP`, `GB`, `SG`, `HK`, `TW`, `DE`, `FR`,
  and a global fallback.
  """

  @type holiday :: %{
          name: String.t(),
          date: Date.t(),
          days_left: non_neg_integer(),
          country: String.t()
        }

  # Verified Gregorian dates for Chinese lunar festivals: {spring_festival, dragon_boat, mid_autumn}.
  @lunar_table %{
    2024 => {{2, 10}, {6, 10}, {9, 17}},
    2025 => {{1, 29}, {5, 31}, {10, 6}},
    2026 => {{2, 17}, {6, 19}, {9, 25}},
    2027 => {{2, 6}, {6, 9}, {9, 15}},
    2028 => {{1, 26}, {5, 28}, {10, 3}},
    2029 => {{2, 13}, {6, 16}, {9, 22}},
    2030 => {{2, 3}, {6, 5}, {9, 12}},
    2031 => {{1, 23}, {6, 24}, {10, 1}},
    2032 => {{2, 11}, {6, 12}, {9, 19}},
    2033 => {{1, 31}, {6, 1}, {9, 8}},
    2034 => {{2, 19}, {6, 20}, {9, 27}},
    2035 => {{2, 8}, {6, 10}, {9, 16}},
    2036 => {{1, 28}, {5, 30}, {10, 4}},
    2037 => {{2, 15}, {6, 18}, {9, 24}},
    2038 => {{2, 4}, {6, 7}, {9, 13}},
    2039 => {{1, 24}, {5, 27}, {10, 2}},
    2040 => {{2, 12}, {6, 14}, {9, 21}}
  }

  @doc "Returns the nearest upcoming (or today's) holiday for `country_code` as of `today`."
  @spec next_holiday(String.t() | nil, Date.t()) :: holiday()
  def next_holiday(country_code, %Date{} = today) do
    country = normalize_country(country_code)

    candidates =
      (holidays_for_year(country, today.year) ++ holidays_for_year(country, today.year + 1))
      |> Enum.filter(fn {_name, date} -> Date.compare(date, today) in [:eq, :gt] end)
      |> Enum.sort_by(fn {_name, date} -> Date.to_erl(date) end)

    {name, date} = List.first(candidates)

    %{
      name: name,
      date: date,
      days_left: Date.diff(date, today),
      country: country
    }
  end

  @doc "Resolves the local calendar `Date` for `now` in `timezone`, falling back to UTC."
  @spec local_date(DateTime.t(), String.t() | nil) :: Date.t()
  def local_date(%DateTime{} = now, timezone) when is_binary(timezone) and timezone != "" do
    case DateTime.shift_zone(now, timezone) do
      {:ok, local_dt} -> DateTime.to_date(local_dt)
      _ -> DateTime.to_date(now)
    end
  end

  def local_date(%DateTime{} = now, _timezone), do: DateTime.to_date(now)

  @doc "Builds a `DynamicUIView`-valid `1×1` countdown widget spec for `default:next_holiday`."
  @spec build_widget_spec(map(), Date.t() | DateTime.t()) :: map()
  def build_widget_spec(geo, %DateTime{} = now) when is_map(geo) do
    timezone = Map.get(geo, :timezone) || Map.get(geo, "timezone")
    build_widget_spec(geo, local_date(now, timezone))
  end

  def build_widget_spec(geo, %Date{} = today) when is_map(geo) do
    country = Map.get(geo, :country) || Map.get(geo, "country") || "US"
    locale = Map.get(geo, :locale) || Map.get(geo, "locale") || "en"
    holiday = next_holiday(country, today)

    value_text = format_countdown(holiday.days_left, locale)
    date_iso = Date.to_iso8601(holiday.date)
    subtitle = format_subtitle(holiday.days_left, date_iso, locale)

    view = %{
      "type" => "surface",
      "title" => holiday.name,
      "icon" => "calendar",
      "density" => "compact",
      "children" => [
        %{
          "type" => "metric",
          "value" => value_text,
          "caption" => subtitle
        }
      ]
    }

    state = %{
      "holidayName" => holiday.name,
      "holidayDate" => date_iso,
      "daysLeft" => holiday.days_left,
      "country" => holiday.country
    }

    %{
      "seed_key" => "default:next_holiday",
      "kind" => "custom_ui",
      "size" => "regular",
      "title" => holiday.name,
      "icon" => "calendar",
      "ui_payload" => %{
        "version" => 5,
        "summary" => "#{holiday.name} · #{value_text} (#{date_iso})",
        "view" => view,
        "state" => state
      },
      "state_json" => state
    }
  end

  @doc "Returns all holidays for a given country code and calendar year."
  @spec holidays_for_year(String.t(), integer()) :: [{String.t(), Date.t()}]
  def holidays_for_year("CN", year) do
    fixed = [
      {"元旦", Date.new!(year, 1, 1)},
      {"清明节", Date.new!(year, 4, qingming_day(year))},
      {"劳动节", Date.new!(year, 5, 1)},
      {"国庆节", Date.new!(year, 10, 1)}
    ]

    lunar =
      case Map.get(@lunar_table, year) do
        {{cny_m, cny_d}, {db_m, db_d}, {ma_m, ma_d}} ->
          [
            {"春节", Date.new!(year, cny_m, cny_d)},
            {"端午节", Date.new!(year, db_m, db_d)},
            {"中秋节", Date.new!(year, ma_m, ma_d)}
          ]

        nil ->
          []
      end

    fixed ++ lunar
  end

  def holidays_for_year("HK", year) do
    fixed = [
      {"New Year's Day", Date.new!(year, 1, 1)},
      {"Ching Ming Festival", Date.new!(year, 4, qingming_day(year))},
      {"Labour Day", Date.new!(year, 5, 1)},
      {"HKSAR Establishment Day", Date.new!(year, 7, 1)},
      {"National Day", Date.new!(year, 10, 1)},
      {"Christmas Day", Date.new!(year, 12, 25)}
    ]

    lunar =
      case Map.get(@lunar_table, year) do
        {{cny_m, cny_d}, {db_m, db_d}, {ma_m, ma_d}} ->
          [
            {"Lunar New Year", Date.new!(year, cny_m, cny_d)},
            {"Tuen Ng Festival", Date.new!(year, db_m, db_d)},
            {"Mid-Autumn Festival", Date.new!(year, ma_m, ma_d)}
          ]

        nil ->
          []
      end

    fixed ++ lunar
  end

  def holidays_for_year("TW", year) do
    fixed = [
      {"元旦", Date.new!(year, 1, 1)},
      {"和平紀念日", Date.new!(year, 2, 28)},
      {"清明節", Date.new!(year, 4, qingming_day(year))},
      {"國慶日", Date.new!(year, 10, 10)}
    ]

    lunar =
      case Map.get(@lunar_table, year) do
        {{cny_m, cny_d}, {db_m, db_d}, {ma_m, ma_d}} ->
          [
            {"農曆春節", Date.new!(year, cny_m, cny_d)},
            {"端午節", Date.new!(year, db_m, db_d)},
            {"中秋節", Date.new!(year, ma_m, ma_d)}
          ]

        nil ->
          []
      end

    fixed ++ lunar
  end

  def holidays_for_year("SG", year) do
    fixed = [
      {"New Year's Day", Date.new!(year, 1, 1)},
      {"Labour Day", Date.new!(year, 5, 1)},
      {"National Day", Date.new!(year, 8, 9)},
      {"Christmas Day", Date.new!(year, 12, 25)}
    ]

    lunar =
      case Map.get(@lunar_table, year) do
        {{cny_m, cny_d}, _, _} -> [{"Chinese New Year", Date.new!(year, cny_m, cny_d)}]
        nil -> []
      end

    fixed ++ lunar
  end

  def holidays_for_year("US", year) do
    [
      {"New Year's Day", Date.new!(year, 1, 1)},
      {"Martin Luther King Jr. Day", nth_weekday(year, 1, 1, 3)},
      {"Memorial Day", last_weekday(year, 5, 1)},
      {"Juneteenth", Date.new!(year, 6, 19)},
      {"Independence Day", Date.new!(year, 7, 4)},
      {"Labor Day", nth_weekday(year, 9, 1, 1)},
      {"Thanksgiving", nth_weekday(year, 11, 4, 4)},
      {"Christmas Day", Date.new!(year, 12, 25)}
    ]
  end

  def holidays_for_year("JP", year) do
    [
      {"元日", Date.new!(year, 1, 1)},
      {"成人の日", nth_weekday(year, 1, 1, 2)},
      {"建国記念の日", Date.new!(year, 2, 11)},
      {"天皇誕生日", Date.new!(year, 2, 23)},
      {"昭和の日", Date.new!(year, 4, 29)},
      {"憲法記念日", Date.new!(year, 5, 3)},
      {"みどりの日", Date.new!(year, 5, 4)},
      {"こどもの日", Date.new!(year, 5, 5)},
      {"海の日", nth_weekday(year, 7, 1, 3)},
      {"山の日", Date.new!(year, 8, 11)},
      {"敬老の日", nth_weekday(year, 9, 1, 3)},
      {"スポーツの日", nth_weekday(year, 10, 1, 2)},
      {"文化の日", Date.new!(year, 11, 3)},
      {"勤労感謝の日", Date.new!(year, 11, 23)}
    ]
  end

  def holidays_for_year("GB", year) do
    [
      {"New Year's Day", Date.new!(year, 1, 1)},
      {"Early May Bank Holiday", nth_weekday(year, 5, 1, 1)},
      {"Spring Bank Holiday", last_weekday(year, 5, 1)},
      {"Summer Bank Holiday", last_weekday(year, 8, 1)},
      {"Christmas Day", Date.new!(year, 12, 25)},
      {"Boxing Day", Date.new!(year, 12, 26)}
    ]
  end

  def holidays_for_year("DE", year) do
    [
      {"Neujahr", Date.new!(year, 1, 1)},
      {"Tag der Arbeit", Date.new!(year, 5, 1)},
      {"Tag der Deutschen Einheit", Date.new!(year, 10, 3)},
      {"Weihnachten", Date.new!(year, 12, 25)}
    ]
  end

  def holidays_for_year("FR", year) do
    [
      {"Jour de l'an", Date.new!(year, 1, 1)},
      {"Fête du Travail", Date.new!(year, 5, 1)},
      {"Fête nationale", Date.new!(year, 7, 14)},
      {"Noël", Date.new!(year, 12, 25)}
    ]
  end

  def holidays_for_year(_other, year) do
    [
      {"New Year's Day", Date.new!(year, 1, 1)},
      {"Labour Day", Date.new!(year, 5, 1)},
      {"Christmas Day", Date.new!(year, 12, 25)}
    ]
  end

  # Qingming solar term day in April (4 or 5) for 2000..2099.
  defp qingming_day(year) do
    y = rem(year, 100)
    trunc(y * 0.2422 + 4.81) - div(y, 4)
  end

  # Returns the Nth occurrence of `weekday` (1=Mon..7=Sun) in `year-month`.
  defp nth_weekday(year, month, weekday, n) do
    first = Date.new!(year, month, 1)
    offset = rem(weekday - Date.day_of_week(first) + 7, 7)
    Date.add(first, offset + (n - 1) * 7)
  end

  # Returns the last occurrence of `weekday` (1=Mon..7=Sun) in `year-month`.
  defp last_weekday(year, month, weekday) do
    last = Date.new!(year, month, Date.days_in_month(Date.new!(year, month, 1)))
    offset = rem(Date.day_of_week(last) - weekday + 7, 7)
    Date.add(last, -offset)
  end

  defp format_countdown(0, "zh"), do: "今天"
  defp format_countdown(days, "zh"), do: "#{days} 天"
  defp format_countdown(0, _), do: "Today"
  defp format_countdown(1, _), do: "1 day"
  defp format_countdown(days, _), do: "#{days} days"

  defp format_subtitle(0, date_iso, "zh"), do: "#{date_iso} · 节日快乐"
  defp format_subtitle(_days, date_iso, "zh"), do: "#{date_iso} · 下一个节日"
  defp format_subtitle(0, date_iso, _), do: "#{date_iso} · Today"
  defp format_subtitle(_days, date_iso, _), do: "#{date_iso} · Next holiday"

  defp normalize_country(code) when is_binary(code) do
    up = code |> String.trim() |> String.upcase()
    if Regex.match?(~r/^[A-Z]{2}$/, up), do: up, else: "US"
  end

  defp normalize_country(_), do: "US"
end
