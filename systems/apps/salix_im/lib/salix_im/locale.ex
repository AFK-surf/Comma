defmodule SalixIM.Locale do
  @moduledoc """
  Shared display-language helpers for SalixIM Home notices and fast-path replies.

  Matches `Comma.Locale` BCP-47 tag semantics (`zh` / `zh-*` -> `"zh-CN"`,
  `en` / `en-*` -> `"en"`) with zero-allocation fast paths for canonical tags.
  """

  @doc """
  Normalizes a BCP-47 language tag to `"zh-CN"`, `"en"`, or `nil`.
  """
  @spec normalize(String.t() | atom() | nil) :: String.t() | nil
  def normalize("zh-CN"), do: "zh-CN"
  def normalize("zh"), do: "zh-CN"
  def normalize("en"), do: "en"
  def normalize("en-US"), do: "en"
  def normalize(nil), do: nil
  def normalize(""), do: nil
  def normalize(value) when is_atom(value), do: value |> Atom.to_string() |> normalize()

  def normalize(<<z, h, rest::binary>>) when z in [?z, ?Z] and h in [?h, ?H] do
    if valid_subtag_or_end?(rest), do: "zh-CN", else: nil
  end

  def normalize(<<e, n, rest::binary>>) when e in [?e, ?E] and n in [?n, ?N] do
    if valid_subtag_or_end?(rest), do: "en", else: nil
  end

  def normalize(<<ws, rest::binary>>) when ws in [?\s, ?\t, ?\n, ?\r],
    do: normalize(rest)

  def normalize(_), do: nil

  @doc """
  Returns `true` when `value` denotes a Chinese BCP-47 locale tag.
  """
  @spec zh?(String.t() | atom() | nil) :: boolean()
  def zh?("zh-CN"), do: true
  def zh?("zh"), do: true
  def zh?("en"), do: false
  def zh?("en-US"), do: false
  def zh?(nil), do: false
  def zh?(""), do: false
  def zh?(value) when is_atom(value), do: value |> Atom.to_string() |> zh?()

  def zh?(<<z, h, rest::binary>>) when z in [?z, ?Z] and h in [?h, ?H],
    do: valid_subtag_or_end?(rest)

  def zh?(<<ws, rest::binary>>) when ws in [?\s, ?\t, ?\n, ?\r],
    do: zh?(rest)

  def zh?(_), do: false

  @doc """
  Extracts the caller's locale hint from normalized Router message `attrs`.

  Checks `metadata["locale"]` (where `Comma.Conversations` writes the resolved
  locale), then legacy `client_metadata["locale"]`, then top-level `attrs["locale"]`.
  """
  @spec from_attrs(map() | term()) :: String.t() | nil
  def from_attrs(attrs) when is_map(attrs) do
    nested_locale(attrs["metadata"]) ||
      nested_locale(attrs["client_metadata"]) ||
      non_blank(attrs["locale"])
  end

  def from_attrs(_attrs), do: nil

  defp nested_locale(%{"locale" => locale}), do: non_blank(locale)
  defp nested_locale(_), do: nil

  @doc """
  Joins display names (strings or maps with a `:name` key) for a user-facing
  sentence in Chinese (`"A、B、C"`) or English (`"A, B and C"`).
  """
  @spec join_names([String.t() | %{required(:name) => String.t()}], boolean()) :: String.t()
  def join_names([], _zh?), do: ""
  def join_names([single], _zh?), do: item_name(single)

  def join_names(items, true) when is_list(items) do
    Enum.map_join(items, "、", &item_name/1)
  end

  def join_names(items, false) when is_list(items) do
    {init, [last]} = items |> Enum.map(&item_name/1) |> Enum.split(-1)
    Enum.join(init, ", ") <> " and " <> last
  end

  defp valid_subtag_or_end?(<<>>), do: true
  defp valid_subtag_or_end?(<<sep, rest::binary>>) when sep in [?-, ?_], do: has_non_ws?(rest)
  defp valid_subtag_or_end?(rest), do: all_ws?(rest)

  defp has_non_ws?(<<>>), do: false
  defp has_non_ws?(<<ws, rest::binary>>) when ws in [?\s, ?\t, ?\n, ?\r], do: has_non_ws?(rest)
  defp has_non_ws?(_), do: true

  defp all_ws?(<<>>), do: true
  defp all_ws?(<<ws, rest::binary>>) when ws in [?\s, ?\t, ?\n, ?\r], do: all_ws?(rest)
  defp all_ws?(_), do: false

  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_), do: nil

  defp item_name(%{name: name}) when is_binary(name), do: name
  defp item_name(%{"name" => name}) when is_binary(name), do: name
  defp item_name(name) when is_binary(name), do: name
end
