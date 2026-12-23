defmodule SalixStore.JSON do
  @moduledoc "JSON-compatible term normalization shared by storage boundaries."
  def stringify(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  def stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  def stringify(value), do: value

  @doc "Removes NUL (0x00) bytes from binaries inside JSON-shaped terms for PostgreSQL."
  def strip_nul(bin) when is_binary(bin) do
    case :binary.match(bin, <<0>>) do
      :nomatch -> bin
      _ -> :binary.replace(bin, <<0>>, "", [:global])
    end
  end

  def strip_nul(%_{} = struct), do: struct

  def strip_nul(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {strip_nul(key), strip_nul(value)} end)

  def strip_nul(list) when is_list(list), do: Enum.map(list, &strip_nul/1)
  def strip_nul(value), do: value
end
