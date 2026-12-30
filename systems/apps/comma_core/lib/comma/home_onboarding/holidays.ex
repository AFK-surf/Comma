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
  @spec next_holiday(String.t() | nil, Date.t(), String.t()) :: holiday()
  def next_holiday(country_code, %Date{} = today, locale \\ "en") do
    country = normalize_country(country_code)

    candidates =
      (holidays_for_year(country, today.year, locale) ++
         holidays_for_year(country, today.year + 1, locale))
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
    holiday = next_holiday(country, today, locale)

    value_text = format_countdown(holiday.days_left, Comma.Locale.zh?(locale))
    date_iso = Date.to_iso8601(holiday.date)
    subtitle = format_subtitle(holiday.days_left, date_iso, Comma.Locale.zh?(locale))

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

  # Prior releases stored local names even when the viewer used English.
  @legacy_names ~w(和平紀念日 清明節 國慶日 農曆春節 端午節 中秋節 元日 成人の日 建国記念の日 天皇誕生日 昭和の日 憲法記念日 みどりの日 こどもの日 海の日 山の日 敬老の日 スポーツの日 文化の日 勤労感謝の日 Neujahr Weihnachten Noël) ++
                  [
                    "Tag der Arbeit",
                    "Tag der Deutschen Einheit",
                    "Jour de l'an",
                    "Fête du Travail",
                    "Fête nationale"
                  ]

  @doc "Recognizes a previous default title even after a date or country change."
  def known_name?(name) do
    # Any year with lunar dates includes the complete set of festival names.
    name in @legacy_names or
      Enum.any?(~w(CN HK TW SG US JP GB DE FR), fn country ->
        Enum.any?(calendar(country, 2026), fn {en, zh, _} -> name == en or name == zh end)
      end)
  end

  @doc "Returns all holidays for a given country code and calendar year."
  @spec holidays_for_year(String.t(), integer(), String.t()) :: [{String.t(), Date.t()}]
  def holidays_for_year(country, year, locale \\ "en") do
    zh? = Comma.Locale.zh?(locale)
    for {en, zh, date} <- calendar(country, year), do: {if(zh?, do: zh, else: en), date}
  end

  defp calendar("CN", year) do
    fixed = [
      {"New Year's Day", "元旦", Date.new!(year, 1, 1)},
      {"Qingming Festival", "清明节", Date.new!(year, 4, qingming_day(year))},
      {"Labor Day", "劳动节", Date.new!(year, 5, 1)},
      {"National Day", "国庆节", Date.new!(year, 10, 1)}
    ]

    lunar =
      case Map.get(@lunar_table, year) do
        {{cny_m, cny_d}, {db_m, db_d}, {ma_m, ma_d}} ->
          [
            {"Spring Festival", "春节", Date.new!(year, cny_m, cny_d)},
            {"Dragon Boat Festival", "端午节", Date.new!(year, db_m, db_d)},
            {"Mid-Autumn Festival", "中秋节", Date.new!(year, ma_m, ma_d)}
          ]

        nil ->
          []
      end

    fixed ++ lunar
  end

  defp calendar("HK", year) do
    fixed = [
      {"New Year's Day", "元旦", Date.new!(year, 1, 1)},
      {"Ching Ming Festival", "清明节", Date.new!(year, 4, qingming_day(year))},
      {"Labour Day", "劳动节", Date.new!(year, 5, 1)},
      {"HKSAR Establishment Day", "香港特别行政区成立纪念日", Date.new!(year, 7, 1)},
      {"National Day", "国庆节", Date.new!(year, 10, 1)},
      {"Christmas Day", "圣诞节", Date.new!(year, 12, 25)}
    ]

    lunar =
      case Map.get(@lunar_table, year) do
        {{cny_m, cny_d}, {db_m, db_d}, {ma_m, ma_d}} ->
          [
            {"Lunar New Year", "农历新年", Date.new!(year, cny_m, cny_d)},
            {"Tuen Ng Festival", "端午节", Date.new!(year, db_m, db_d)},
            {"Mid-Autumn Festival", "中秋节", Date.new!(year, ma_m, ma_d)}
          ]

        nil ->
          []
      end

    fixed ++ lunar
  end

  defp calendar("TW", year) do
    fixed = [
      {"New Year's Day", "元旦", Date.new!(year, 1, 1)},
      {"Peace Memorial Day", "和平纪念日", Date.new!(year, 2, 28)},
      {"Qingming Festival", "清明节", Date.new!(year, 4, qingming_day(year))},
      {"National Day", "国庆日", Date.new!(year, 10, 10)}
    ]

    lunar =
      case Map.get(@lunar_table, year) do
        {{cny_m, cny_d}, {db_m, db_d}, {ma_m, ma_d}} ->
          [
            {"Lunar New Year", "春节", Date.new!(year, cny_m, cny_d)},
            {"Dragon Boat Festival", "端午节", Date.new!(year, db_m, db_d)},
            {"Mid-Autumn Festival", "中秋节", Date.new!(year, ma_m, ma_d)}
          ]

        nil ->
          []
      end

    fixed ++ lunar
  end

  defp calendar("SG", year) do
    fixed = [
      {"New Year's Day", "元旦", Date.new!(year, 1, 1)},
      {"Labour Day", "劳动节", Date.new!(year, 5, 1)},
      {"National Day", "国庆节", Date.new!(year, 8, 9)},
      {"Christmas Day", "圣诞节", Date.new!(year, 12, 25)}
    ]

    lunar =
      case Map.get(@lunar_table, year) do
        {{cny_m, cny_d}, _, _} -> [{"Chinese New Year", "春节", Date.new!(year, cny_m, cny_d)}]
        nil -> []
      end

    fixed ++ lunar
  end

  defp calendar("US", year) do
    [
      {"New Year's Day", "元旦", Date.new!(year, 1, 1)},
      {"Martin Luther King Jr. Day", "马丁·路德·金纪念日", nth_weekday(year, 1, 1, 3)},
      {"Memorial Day", "阵亡将士纪念日", last_weekday(year, 5, 1)},
      {"Juneteenth", "六月节", Date.new!(year, 6, 19)},
      {"Independence Day", "独立日", Date.new!(year, 7, 4)},
      {"Labor Day", "美国劳工节", nth_weekday(year, 9, 1, 1)},
      {"Thanksgiving", "感恩节", nth_weekday(year, 11, 4, 4)},
      {"Christmas Day", "圣诞节", Date.new!(year, 12, 25)}
    ]
  end

  defp calendar("JP", year) do
    [
      {"New Year's Day", "元旦", Date.new!(year, 1, 1)},
      {"Coming of Age Day", "成人节", nth_weekday(year, 1, 1, 2)},
      {"National Foundation Day", "建国纪念日", Date.new!(year, 2, 11)},
      {"Emperor's Birthday", "天皇诞生日", Date.new!(year, 2, 23)},
      {"Showa Day", "昭和日", Date.new!(year, 4, 29)},
      {"Constitution Memorial Day", "宪法纪念日", Date.new!(year, 5, 3)},
      {"Greenery Day", "绿之日", Date.new!(year, 5, 4)},
      {"Children's Day", "儿童节", Date.new!(year, 5, 5)},
      {"Marine Day", "海之日", nth_weekday(year, 7, 1, 3)},
      {"Mountain Day", "山之日", Date.new!(year, 8, 11)},
      {"Respect for the Aged Day", "敬老日", nth_weekday(year, 9, 1, 3)},
      {"Sports Day", "体育日", nth_weekday(year, 10, 1, 2)},
      {"Culture Day", "文化日", Date.new!(year, 11, 3)},
      {"Labor Thanksgiving Day", "勤劳感谢日", Date.new!(year, 11, 23)}
    ]
  end

  defp calendar("GB", year) do
    [
      {"New Year's Day", "元旦", Date.new!(year, 1, 1)},
      {"Early May Bank Holiday", "五月初银行假日", nth_weekday(year, 5, 1, 1)},
      {"Spring Bank Holiday", "春季银行假日", last_weekday(year, 5, 1)},
      {"Summer Bank Holiday", "夏季银行假日", last_weekday(year, 8, 1)},
      {"Christmas Day", "圣诞节", Date.new!(year, 12, 25)},
      {"Boxing Day", "节礼日", Date.new!(year, 12, 26)}
    ]
  end

  defp calendar("DE", year) do
    [
      {"New Year's Day", "元旦", Date.new!(year, 1, 1)},
      {"Labour Day", "劳动节", Date.new!(year, 5, 1)},
      {"German Unity Day", "德国统一日", Date.new!(year, 10, 3)},
      {"Christmas Day", "圣诞节", Date.new!(year, 12, 25)}
    ]
  end

  defp calendar("FR", year) do
    [
      {"New Year's Day", "元旦", Date.new!(year, 1, 1)},
      {"Labour Day", "劳动节", Date.new!(year, 5, 1)},
      {"Bastille Day", "法国国庆日", Date.new!(year, 7, 14)},
      {"Christmas Day", "圣诞节", Date.new!(year, 12, 25)}
    ]
  end

  defp calendar(_other, year) do
    [
      {"New Year's Day", "元旦", Date.new!(year, 1, 1)},
      {"Labour Day", "劳动节", Date.new!(year, 5, 1)},
      {"Christmas Day", "圣诞节", Date.new!(year, 12, 25)}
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

  defp format_countdown(0, true), do: "今天"
  defp format_countdown(days, true), do: "#{days} 天"
  defp format_countdown(0, _), do: "Today"
  defp format_countdown(1, _), do: "1 day"
  defp format_countdown(days, _), do: "#{days} days"

  defp format_subtitle(0, date_iso, true), do: "#{date_iso} · 节日快乐"
  defp format_subtitle(_days, date_iso, true), do: "#{date_iso} · 下一个节日"
  defp format_subtitle(0, date_iso, _), do: "#{date_iso} · Today"
  defp format_subtitle(_days, date_iso, _), do: "#{date_iso} · Next holiday"

  defp normalize_country(code) when is_binary(code) do
    up = code |> String.trim() |> String.upcase()
    if Regex.match?(~r/^[A-Z]{2}$/, up), do: up, else: "US"
  end

  defp normalize_country(_), do: "US"
end
