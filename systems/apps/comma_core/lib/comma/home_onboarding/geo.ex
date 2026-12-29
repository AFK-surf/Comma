defmodule Comma.HomeOnboarding.Geo do
  @moduledoc """
  Coarse IP-derived geolocation extracted from edge headers (`cf-ipcountry`,
  `cf-ipcity`, `cf-iplatitude`, `cf-iplongitude`, `cf-timezone`) with
  `Accept-Language` and regional capital fallbacks. Zero permission prompts,
  zero external IP-lookup network calls, never raises on missing/malformed headers.
  """

  @type t :: %{
          country: String.t(),
          city: String.t(),
          latitude: float(),
          longitude: float(),
          timezone: String.t(),
          locale: String.t()
        }

  @country_defaults %{
    "CN" => %{
      city: "Shanghai",
      latitude: 31.2304,
      longitude: 121.4737,
      timezone: "Asia/Shanghai",
      locale: "zh"
    },
    "US" => %{
      city: "San Francisco",
      latitude: 37.7749,
      longitude: -122.4194,
      timezone: "America/Los_Angeles",
      locale: "en"
    },
    "JP" => %{
      city: "Tokyo",
      latitude: 35.6762,
      longitude: 139.6503,
      timezone: "Asia/Tokyo",
      locale: "ja"
    },
    "GB" => %{
      city: "London",
      latitude: 51.5074,
      longitude: -0.1278,
      timezone: "Europe/London",
      locale: "en"
    },
    "SG" => %{
      city: "Singapore",
      latitude: 1.3521,
      longitude: 103.8198,
      timezone: "Asia/Singapore",
      locale: "en"
    },
    "HK" => %{
      city: "Hong Kong",
      latitude: 22.3193,
      longitude: 114.1694,
      timezone: "Asia/Hong_Kong",
      locale: "zh"
    },
    "TW" => %{
      city: "Taipei",
      latitude: 25.0330,
      longitude: 121.5654,
      timezone: "Asia/Taipei",
      locale: "zh"
    },
    "DE" => %{
      city: "Berlin",
      latitude: 52.5200,
      longitude: 13.4050,
      timezone: "Europe/Berlin",
      locale: "de"
    },
    "FR" => %{
      city: "Paris",
      latitude: 48.8566,
      longitude: 2.3522,
      timezone: "Europe/Paris",
      locale: "fr"
    }
  }

  @default_country "US"

  @doc "Extracts coarse geolocation from a `Plug.Conn` or header map."
  @spec from_conn(Plug.Conn.t() | map() | nil) :: t()
  def from_conn(%Plug.Conn{req_headers: headers}) when is_list(headers) do
    headers
    |> Enum.reduce(%{}, fn {k, v}, acc ->
      Map.put_new(acc, String.downcase(to_string(k)), v)
    end)
    |> from_headers()
  end

  def from_conn(headers) when is_map(headers), do: from_headers(headers)
  def from_conn(_), do: default(@default_country)

  @doc "Extracts coarse geolocation from a map of lowercased HTTP header names to values."
  @spec from_headers(map()) :: t()
  def from_headers(headers) when is_map(headers) do
    accept_lang = header(headers, "accept-language")

    country =
      parse_country(header(headers, "cf-ipcountry")) || country_from_accept_language(accept_lang) ||
        @default_country

    base = Map.get(@country_defaults, country, Map.fetch!(@country_defaults, @default_country))

    city = parse_city(header(headers, "cf-ipcity")) || base.city
    lat = parse_coord(header(headers, "cf-iplatitude"), -90.0, 90.0)
    lon = parse_coord(header(headers, "cf-iplongitude"), -180.0, 180.0)

    {latitude, longitude} =
      if is_float(lat) and is_float(lon), do: {lat, lon}, else: {base.latitude, base.longitude}

    timezone = parse_timezone(header(headers, "cf-timezone")) || base.timezone
    locale = locale_from_accept_language(accept_lang) || base.locale

    %{
      country: country,
      city: city,
      latitude: latitude,
      longitude: longitude,
      timezone: timezone,
      locale: locale
    }
  end

  @doc "Returns default coarse geo coordinates for a 2-letter ISO country code."
  @spec default(String.t()) :: t()
  def default(country_code \\ @default_country) do
    code = parse_country(country_code) || @default_country
    base = Map.get(@country_defaults, code, Map.fetch!(@country_defaults, @default_country))

    Map.put(base, :country, code)
  end

  defp header(headers, key) do
    case Map.get(headers, key) do
      val when is_binary(val) -> String.trim(val)
      _ -> nil
    end
  end

  defp parse_country(val) when is_binary(val) do
    code = val |> String.trim() |> String.upcase()

    if Regex.match?(~r/^[A-Z]{2}$/, code) and code not in ["XX", "T1"] do
      code
    else
      nil
    end
  end

  defp parse_country(_), do: nil

  @city_allowlist_re ~r/^[\p{L}\p{M} .'-]{1,64}$/u

  defp parse_city(val) when is_binary(val) do
    cleaned =
      val
      |> URI.decode()
      |> String.trim()

    if Regex.match?(@city_allowlist_re, cleaned), do: cleaned, else: nil
  rescue
    ArgumentError -> nil
  end

  defp parse_city(_), do: nil

  defp parse_coord(val, min_v, max_v) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {num, ""} when num >= min_v and num <= max_v -> num
      _ -> nil
    end
  end

  defp parse_coord(val, min_v, max_v) when is_number(val) and val >= min_v and val <= max_v,
    do: val * 1.0

  defp parse_coord(_, _, _), do: nil

  defp parse_timezone(val) when is_binary(val) do
    trimmed = String.trim(val)

    if trimmed != "" and String.length(trimmed) <= 64 and
         Regex.match?(~r/^[A-Za-z0-9_\/+\-]+$/, trimmed) do
      trimmed
    else
      nil
    end
  end

  defp parse_timezone(_), do: nil

  defp country_from_accept_language(val) when is_binary(val) and val != "" do
    primary =
      val
      |> String.split(",")
      |> List.first()
      |> to_string()
      |> String.split(";")
      |> List.first()
      |> to_string()
      |> String.trim()

    cond do
      Regex.match?(~r/^[a-z]{2,3}[-_]([A-Za-z]{2})\b/, primary) ->
        [_, region] = Regex.run(~r/^[a-z]{2,3}[-_]([A-Za-z]{2})\b/, primary)
        String.upcase(region)

      String.starts_with?(String.downcase(primary), "zh") ->
        "CN"

      String.starts_with?(String.downcase(primary), "ja") ->
        "JP"

      String.starts_with?(String.downcase(primary), "de") ->
        "DE"

      String.starts_with?(String.downcase(primary), "fr") ->
        "FR"

      true ->
        nil
    end
  end

  defp country_from_accept_language(_), do: nil

  defp locale_from_accept_language(val) when is_binary(val) and val != "" do
    primary =
      val
      |> String.split(",")
      |> List.first()
      |> to_string()
      |> String.downcase()
      |> String.trim()

    cond do
      String.starts_with?(primary, "zh") -> "zh"
      String.starts_with?(primary, "ja") -> "ja"
      String.starts_with?(primary, "de") -> "de"
      String.starts_with?(primary, "fr") -> "fr"
      String.starts_with?(primary, "en") -> "en"
      true -> nil
    end
  end

  defp locale_from_accept_language(_), do: nil
end
