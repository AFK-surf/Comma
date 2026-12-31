defmodule Comma.Locale do
  @moduledoc "Display language for the current viewer, independent of location."

  @spec normalize(String.t() | atom() | nil) :: String.t() | nil
  def normalize("zh-CN"), do: "zh-CN"
  def normalize("zh"), do: "zh-CN"
  def normalize("en"), do: "en"
  def normalize("en-US"), do: "en"
  def normalize(nil), do: nil
  def normalize(""), do: nil
  def normalize(value) when is_atom(value), do: normalize(Atom.to_string(value))

  def normalize(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() |> String.replace("_", "-") do
      "zh" ->
        "zh-CN"

      "zh-" <> region when region != "" ->
        "zh-CN"

      "en" ->
        "en"

      "en-" <> region when region != "" ->
        "en"

      _ ->
        nil
    end
  end

  def normalize(_), do: nil

  @spec zh?(String.t() | atom() | nil) :: boolean()
  def zh?(value), do: normalize(value) == "zh-CN"

  @spec resolve(map() | nil, Plug.Conn.t() | map() | nil) :: String.t()
  def resolve(user, conn) do
    normalize(field(user, "locale") || field(user, :locale)) || primary_language(conn) || "en"
  end

  defp field(nil, _key), do: nil
  defp field(map, key), do: Map.get(map, key)

  defp primary_language(conn) do
    headers = field(conn, :req_headers) || field(conn, "req_headers") || conn || %{}

    # Retain the first supported tag at the highest quality, including across
    # repeated header fields. A quality of zero explicitly excludes a language.
    {_, locale} =
      Enum.reduce(headers, {0.0, nil}, fn {key, value}, best ->
        if is_binary(key) and String.downcase(key) == "accept-language" and is_binary(value) do
          value |> String.split(",") |> Enum.reduce(best, &prefer_language/2)
        else
          best
        end
      end)

    locale
  end

  defp prefer_language(entry, {weight, _} = best) do
    [tag | params] = String.split(entry, ";")
    quality = Enum.find_value(params, 1.0, &quality/1)

    case normalize(tag) do
      nil -> best
      locale when quality > weight -> {quality, locale}
      _ -> best
    end
  end

  defp quality(param) do
    case param |> String.trim() |> String.downcase() do
      "q=" <> value ->
        case Float.parse(value) do
          {weight, ""} when weight >= 0 and weight <= 1 -> weight
          _ -> 0.0
        end

      _ ->
        nil
    end
  end
end
