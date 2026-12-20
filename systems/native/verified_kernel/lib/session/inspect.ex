defmodule SalixVerifiedKernel.Session.Inspect do
  @moduledoc false

  @spec render(term(), non_neg_integer(), non_neg_integer()) :: String.t()
  def render(value, limit \\ 50, printable_limit \\ 4096) do
    do_render(value, limit, printable_limit)
  end

  defp do_render(n, _limit, _plimit) when is_integer(n), do: Integer.to_string(n)
  defp do_render(f, _limit, _plimit) when is_float(f), do: Float.to_string(f)
  defp do_render(a, _limit, _plimit) when is_atom(a), do: atom_text(Atom.to_string(a))

  defp do_render(raw, limit, plimit) when is_binary(raw) do
    if String.valid?(raw) and printable_string?(raw) do
      chars = String.to_charlist(raw)
      prefix = chars |> Enum.take(plimit) |> List.to_string()
      suffix = if length(chars) > plimit, do: " <> ...", else: ""
      "\"" <> escaped(prefix) <> "\"" <> suffix
    else
      grouped("<<", ">>", render_items(:binary.bin_to_list(raw), limit, plimit))
    end
  end

  defp do_render(bits, _limit, _plimit) when is_bitstring(bits) do
    full_bytes = div(bit_size(bits), 8)
    rem_bits = rem(bit_size(bits), 8)
    <<prefix::binary-size(^full_bytes), tail::size(^rem_bits)>> = bits
    items = Enum.map(:binary.bin_to_list(prefix), &Integer.to_string/1)
    grouped("<<", ">>", items ++ ["#{tail}::size(#{rem_bits})"])
  end

  defp do_render(tuple, limit, plimit) when is_tuple(tuple) do
    grouped("{", "}", render_items(Tuple.to_list(tuple), limit, plimit))
  end

  defp do_render([], _limit, _plimit), do: "[]"

  defp do_render(list, limit, plimit) when is_list(list) do
    case split_improper(list, []) do
      {:proper, items} ->
        render_proper_list(items, limit, plimit)

      {:improper, heads, tail} ->
        "[" <>
          Enum.join(render_items(heads, limit, plimit), ", ") <>
          " | " <> do_render(tail, limit, plimit) <> "]"
    end
  end

  defp do_render(map, limit, plimit) when is_map(map) do
    case Map.get(map, :__struct__) do
      MapSet ->
        members =
          case Map.get(map, :map) do
            m when is_map(m) -> Map.keys(m)
            _ -> []
          end

        "MapSet.new(" <> grouped("[", "]", render_items(members, limit, plimit)) <> ")"

      mod when is_atom(mod) and not is_nil(mod) ->
        mod_name = Atom.to_string(mod)

        if String.starts_with?(mod_name, "Elixir.") do
          fields =
            Enum.reject(Map.to_list(map), fn {k, v} ->
              k === :__struct__ or (k === :__exception__ and v === true)
            end)

          entries =
            fields
            |> Enum.take(limit)
            |> Enum.map(fn {k, v} ->
              key = if is_atom(k), do: Atom.to_string(k), else: ""
              key_text(key) <> ": " <> do_render(v, limit, plimit)
            end)

          entries = if length(fields) > limit, do: entries ++ ["..."], else: entries
          "%" <> atom_text(mod_name) <> grouped("{", "}", entries)
        else
          render_plain_map(Map.to_list(map), limit, plimit)
        end

      _ ->
        render_plain_map(Map.to_list(map), limit, plimit)
    end
  end

  defp do_render(other, _limit, _plimit), do: Kernel.inspect(other)

  defp render_proper_list(items, limit, plimit) do
    if Enum.all?(items, fn x -> is_integer(x) and x >= 0 and x <= 0x10FFFF and printable?(x) end) do
      prefix = items |> Enum.take(plimit) |> List.to_string()
      "~c\"" <> escaped(prefix) <> "\""
    else
      if Enum.all?(items, fn
           {k, _v} when is_atom(k) -> true
           _ -> false
         end) do
        entries =
          items
          |> Enum.take(limit)
          |> Enum.map(fn {k, v} ->
            key_text(Atom.to_string(k)) <> ": " <> do_render(v, limit, plimit)
          end)

        entries = if length(items) > limit, do: entries ++ ["..."], else: entries
        grouped("[", "]", entries)
      else
        grouped("[", "]", render_items(items, limit, plimit))
      end
    end
  end

  defp render_plain_map(pairs, limit, plimit) do
    keyword? = Enum.all?(pairs, fn {k, _v} -> is_atom(k) end)

    entries =
      pairs
      |> Enum.take(limit)
      |> Enum.map(fn {k, v} ->
        if keyword? do
          key_text(Atom.to_string(k)) <> ": " <> do_render(v, limit, plimit)
        else
          do_render(k, limit, plimit) <> " => " <> do_render(v, limit, plimit)
        end
      end)

    entries = if length(pairs) > limit, do: entries ++ ["..."], else: entries
    grouped("%{", "}", entries)
  end

  defp render_items(items, limit, plimit) do
    rendered = items |> Enum.take(limit) |> Enum.map(&do_render(&1, limit, plimit))
    if length(items) > limit, do: rendered ++ ["..."], else: rendered
  end

  defp split_improper([], acc), do: {:proper, Enum.reverse(acc)}
  defp split_improper([h | t], acc), do: split_improper(t, [h | acc])
  defp split_improper(tail, acc), do: {:improper, Enum.reverse(acc), tail}

  defp grouped(left, right, values), do: left <> Enum.join(values, ", ") <> right

  defp key_text(name), do: if(identifier?(name), do: name, else: "\"" <> escaped(name) <> "\"")

  defp atom_text(name) when name in ["nil", "true", "false"], do: name

  defp atom_text("Elixir." <> rest), do: rest

  defp atom_text(name) do
    if identifier?(name), do: ":" <> name, else: ":\"" <> escaped(name) <> "\""
  end

  defp identifier?(""), do: false

  defp identifier?(<<first::utf8, rest::binary>>) do
    ((first >= ?a and first <= ?z) or first == ?_) and
      Enum.all?(String.to_charlist(rest), fn c ->
        (c >= ?a and c <= ?z) or (c >= ?A and c <= ?Z) or (c >= ?0 and c <= ?9) or
          c in [?_, ?@, ??, ?!]
      end)
  end

  defp identifier?(_), do: false

  defp printable_string?(<<>>), do: true
  defp printable_string?(<<c::utf8, rest::binary>>), do: printable?(c) and printable_string?(rest)

  defp printable?(n) do
    (n >= 32 and n != 127 and not (n >= 128 and n <= 159)) or
      n in [7, 8, 9, 10, 11, 12, 13, 27]
  end

  defp escaped(text) do
    text
    |> String.to_charlist()
    |> Enum.map(fn
      ?" -> "\\\""
      ?\\ -> "\\\\"
      ?\n -> "\\n"
      ?\r -> "\\r"
      ?\t -> "\\t"
      7 -> "\\a"
      8 -> "\\b"
      11 -> "\\v"
      12 -> "\\f"
      27 -> "\\e"
      c -> <<c::utf8>>
    end)
    |> IO.iodata_to_binary()
    |> String.replace("\#{", "\\\#{")
  end
end
