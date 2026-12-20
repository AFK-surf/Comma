defmodule SalixVerifiedKernel.Session.Json do
  @moduledoc false

  alias SalixVerifiedKernel.Session.Data

  @max_depth 64
  @max_int_bytes 1024

  @spec decode(binary()) :: {:ok, term()} | :error
  def decode(bytes) when is_binary(bytes) do
    case decode_result(bytes) do
      {:ok, value} -> {:ok, value}
      {:error, _reason} -> :error
    end
  end

  @spec decode_result(binary()) :: {:ok, term()} | {:error, :resource_bound | :syntax}
  def decode_result(bytes) when is_binary(bytes) do
    if not String.valid?(bytes) do
      {:error, :syntax}
    else
      case parse_value(skip_ws(bytes), @max_depth) do
        {:ok, value, rest} ->
          if ws_only?(skip_ws(rest)), do: {:ok, value}, else: {:error, :syntax}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @spec result_refs(binary()) :: {:ok, [binary()]} | {:error, :resource_bound | :syntax}
  def result_refs(bytes) when is_binary(bytes) do
    if not String.valid?(bytes) do
      {:error, :syntax}
    else
      case collect_refs(skip_ws(bytes), @max_depth, []) do
        {:ok, refs, rest} ->
          if ws_only?(skip_ws(rest)), do: {:ok, Enum.reverse(refs)}, else: {:error, :syntax}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @spec encode(term()) :: binary() | nil
  def encode(value) do
    case encode_value(value) do
      {:ok, iodata} -> IO.iodata_to_binary(iodata)
      :error -> nil
    end
  end

  # -- Encoder --

  defp encode_value(nil), do: {:ok, "null"}
  defp encode_value(true), do: {:ok, "true"}
  defp encode_value(false), do: {:ok, "false"}
  defp encode_value(atom) when is_atom(atom), do: quote_string(Atom.to_string(atom))
  defp encode_value(n) when is_integer(n), do: {:ok, Integer.to_string(n)}
  defp encode_value(f) when is_float(f), do: {:ok, Float.to_string(f)}
  defp encode_value(raw) when is_binary(raw), do: quote_string(raw)

  defp encode_value(list) when is_list(list) do
    encode_list(list, [])
  end

  defp encode_value(map) when is_map(map) do
    if Map.has_key?(map, :__struct__) do
      :error
    else
      encode_map(Map.to_list(map), [])
    end
  end

  defp encode_value(_other), do: :error

  defp encode_list([], acc), do: {:ok, [?[, acc |> Enum.reverse() |> Enum.intersperse(?,), ?]]}

  defp encode_list([item | rest], acc) do
    case encode_value(item) do
      {:ok, encoded} -> encode_list(rest, [encoded | acc])
      :error -> :error
    end
  end

  defp encode_list(_improper, _acc), do: :error

  defp encode_map([], acc), do: {:ok, [?{, acc |> Enum.reverse() |> Enum.intersperse(?,), ?}]}

  defp encode_map([{k, v} | rest], acc) do
    key_bin =
      if is_atom(k) do
        Atom.to_string(k)
      else
        Data.string_chars!(k)
      end

    with {:ok, quoted_key} <- quote_string(key_bin),
         {:ok, encoded_val} <- encode_value(v) do
      encode_map(rest, [[quoted_key, ?:, encoded_val] | acc])
    end
  end

  defp quote_string(raw) when is_binary(raw) do
    if String.valid?(raw) do
      {:ok, [?", escape_bytes(raw), ?"]}
    else
      :error
    end
  end

  defp escape_bytes(<<>>), do: []
  defp escape_bytes(<<?", rest::binary>>), do: ["\\\"" | escape_bytes(rest)]
  defp escape_bytes(<<?\\, rest::binary>>), do: ["\\\\" | escape_bytes(rest)]
  defp escape_bytes(<<8, rest::binary>>), do: ["\\b" | escape_bytes(rest)]
  defp escape_bytes(<<9, rest::binary>>), do: ["\\t" | escape_bytes(rest)]
  defp escape_bytes(<<10, rest::binary>>), do: ["\\n" | escape_bytes(rest)]
  defp escape_bytes(<<12, rest::binary>>), do: ["\\f" | escape_bytes(rest)]
  defp escape_bytes(<<13, rest::binary>>), do: ["\\r" | escape_bytes(rest)]

  defp escape_bytes(<<b, rest::binary>>) when b < 32 do
    hex = b |> Integer.to_string(16) |> String.upcase() |> String.pad_leading(4, "0")
    ["\\u", hex | escape_bytes(rest)]
  end

  defp escape_bytes(<<b, rest::binary>>), do: [b | escape_bytes(rest)]

  # -- Parser --

  defp parse_value(_bin, 0), do: {:error, :resource_bound}
  defp parse_value(<<"null", rest::binary>>, _depth), do: {:ok, nil, rest}
  defp parse_value(<<"true", rest::binary>>, _depth), do: {:ok, true, rest}
  defp parse_value(<<"false", rest::binary>>, _depth), do: {:ok, false, rest}
  defp parse_value(<<?", rest::binary>>, _depth), do: parse_string(rest, [])

  defp parse_value(<<?[, rest::binary>>, depth) do
    case skip_ws(rest) do
      <<?], rest2::binary>> -> {:ok, [], rest2}
      after_ws -> parse_array(after_ws, depth - 1, [])
    end
  end

  defp parse_value(<<?{, rest::binary>>, depth) do
    case skip_ws(rest) do
      <<?}, rest2::binary>> -> {:ok, %{}, rest2}
      after_ws -> parse_object(after_ws, depth - 1, %{})
    end
  end

  defp parse_value(<<b, _::binary>> = bin, _depth) when b == ?- or (b >= ?0 and b <= ?9) do
    parse_number(bin)
  end

  defp parse_value(_bin, _depth), do: {:error, :syntax}

  defp parse_array(_bin, 0, _acc), do: {:error, :resource_bound}

  defp parse_array(bin, depth, acc) do
    with {:ok, value, rest} <- parse_value(bin, depth) do
      case skip_ws(rest) do
        <<?], rest2::binary>> ->
          {:ok, Enum.reverse([value | acc]), rest2}

        <<?,, rest2::binary>> ->
          parse_array(skip_ws(rest2), depth, [value | acc])

        _ ->
          {:error, :syntax}
      end
    end
  end

  defp parse_object(_bin, 0, _acc), do: {:error, :resource_bound}

  defp parse_object(<<?", rest::binary>>, depth, acc) do
    with {:ok, key, rest2} <- parse_string(rest, []),
         <<?:, rest3::binary>> <- skip_ws(rest2),
         {:ok, value, rest4} <- parse_value(skip_ws(rest3), depth) do
      # First duplicate key wins.
      next_acc = if Map.has_key?(acc, key), do: acc, else: Map.put(acc, key, value)

      case skip_ws(rest4) do
        <<?}, rest5::binary>> ->
          {:ok, next_acc, rest5}

        <<?,, rest5::binary>> ->
          parse_object(skip_ws(rest5), depth, next_acc)

        _ ->
          {:error, :syntax}
      end
    else
      {:error, _} = err -> err
      _ -> {:error, :syntax}
    end
  end

  defp parse_object(_bin, _depth, _acc), do: {:error, :syntax}

  # -- result_refs scanner (mirrors decode_result failures identically) --

  defp collect_refs(_bin, 0, _refs), do: {:error, :resource_bound}
  defp collect_refs(<<"null", rest::binary>>, _depth, refs), do: {:ok, refs, rest}
  defp collect_refs(<<"true", rest::binary>>, _depth, refs), do: {:ok, refs, rest}
  defp collect_refs(<<"false", rest::binary>>, _depth, refs), do: {:ok, refs, rest}

  defp collect_refs(<<?", rest::binary>>, _depth, refs) do
    with {:ok, _str, rest2} <- parse_string(rest, []) do
      {:ok, refs, rest2}
    end
  end

  defp collect_refs(<<?[, rest::binary>>, depth, refs) do
    case skip_ws(rest) do
      <<?], rest2::binary>> -> {:ok, refs, rest2}
      after_ws -> collect_array_refs(after_ws, depth - 1, refs)
    end
  end

  defp collect_refs(<<?{, rest::binary>>, depth, refs) do
    case skip_ws(rest) do
      <<?}, rest2::binary>> -> {:ok, refs, rest2}
      after_ws -> collect_object_refs(after_ws, depth - 1, MapSet.new(), refs)
    end
  end

  defp collect_refs(<<b, _::binary>> = bin, _depth, refs) when b == ?- or (b >= ?0 and b <= ?9) do
    with {:ok, _num, rest} <- parse_number(bin) do
      {:ok, refs, rest}
    end
  end

  defp collect_refs(_bin, _depth, _refs), do: {:error, :syntax}

  defp collect_array_refs(_bin, 0, _refs), do: {:error, :resource_bound}

  defp collect_array_refs(bin, depth, refs) do
    with {:ok, refs2, rest} <- collect_refs(bin, depth, refs) do
      case skip_ws(rest) do
        <<?], rest2::binary>> ->
          {:ok, refs2, rest2}

        <<?,, rest2::binary>> ->
          collect_array_refs(skip_ws(rest2), depth, refs2)

        _ ->
          {:error, :syntax}
      end
    end
  end

  defp collect_object_refs(_bin, 0, _seen, _refs), do: {:error, :resource_bound}

  defp collect_object_refs(<<?", rest::binary>>, depth, seen, refs) do
    with {:ok, key, rest2} <- parse_string(rest, []),
         <<?:, rest3::binary>> <- skip_ws(rest2) do
      after_colon = skip_ws(rest3)
      shadowed? = MapSet.member?(seen, key)
      seen2 = if shadowed?, do: seen, else: MapSet.put(seen, key)

      with {:ok, refs2, rest4} <- collect_field_refs(key, shadowed?, after_colon, depth, refs) do
        case skip_ws(rest4) do
          <<?}, rest5::binary>> ->
            {:ok, refs2, rest5}

          <<?,, rest5::binary>> ->
            collect_object_refs(skip_ws(rest5), depth, seen2, refs2)

          _ ->
            {:error, :syntax}
        end
      end
    else
      {:error, _} = err -> err
      _ -> {:error, :syntax}
    end
  end

  defp collect_object_refs(_bin, _depth, _seen, _refs), do: {:error, :syntax}

  defp collect_field_refs("result_ref", false, <<?", rest::binary>>, depth, refs) do
    if depth == 0 do
      {:error, :resource_bound}
    else
      with {:ok, value, rest2} <- parse_string(rest, []) do
        refs2 = if value != "", do: [value | refs], else: refs
        {:ok, refs2, rest2}
      end
    end
  end

  defp collect_field_refs(_key, _shadowed?, bin, depth, refs) do
    collect_refs(bin, depth, refs)
  end

  # -- Strings --

  defp parse_string(<<?", rest::binary>>, acc) do
    {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp parse_string(<<?\\, rest::binary>>, acc), do: parse_escape(rest, acc)

  defp parse_string(<<b, _rest::binary>>, _acc) when b < 0x20, do: {:error, :syntax}

  defp parse_string(bin, acc) do
    case scan_plain_string(bin, 0) do
      0 ->
        case bin do
          <<c::utf8, rest::binary>> when c >= 0x20 -> parse_string(rest, [<<c::utf8>> | acc])
          _ -> {:error, :syntax}
        end

      len ->
        <<chunk::binary-size(^len), rest::binary>> = bin
        parse_string(rest, [chunk | acc])
    end
  end

  defp scan_plain_string(<<b, rest::binary>>, count)
       when b >= 0x20 and b != ?" and b != ?\\ and b < 0x80 do
    scan_plain_string(rest, count + 1)
  end

  defp scan_plain_string(_bin, count), do: count

  defp parse_escape(<<?", rest::binary>>, acc), do: parse_string(rest, [?" | acc])
  defp parse_escape(<<?\\, rest::binary>>, acc), do: parse_string(rest, [?\\ | acc])
  defp parse_escape(<<?/, rest::binary>>, acc), do: parse_string(rest, [?/ | acc])
  defp parse_escape(<<?b, rest::binary>>, acc), do: parse_string(rest, [8 | acc])
  defp parse_escape(<<?f, rest::binary>>, acc), do: parse_string(rest, [12 | acc])
  defp parse_escape(<<?n, rest::binary>>, acc), do: parse_string(rest, [10 | acc])
  defp parse_escape(<<?r, rest::binary>>, acc), do: parse_string(rest, [13 | acc])
  defp parse_escape(<<?t, rest::binary>>, acc), do: parse_string(rest, [9 | acc])

  defp parse_escape(<<?u, h1, h2, h3, h4, rest::binary>>, acc) do
    with {:ok, code} <- parse_hex4(h1, h2, h3, h4) do
      cond do
        code >= 0xD800 and code <= 0xDBFF ->
          case rest do
            <<?\\, ?u, l1, l2, l3, l4, rest2::binary>> ->
              with {:ok, low} <- parse_hex4(l1, l2, l3, l4),
                   true <- low >= 0xDC00 and low <= 0xDFFF do
                scalar = 0x10000 + Bitwise.bsl(code - 0xD800, 10) + (low - 0xDC00)
                parse_string(rest2, [<<scalar::utf8>> | acc])
              else
                _ -> {:error, :syntax}
              end

            _ ->
              {:error, :syntax}
          end

        code >= 0xDC00 and code <= 0xDFFF ->
          {:error, :syntax}

        true ->
          parse_string(rest, [<<code::utf8>> | acc])
      end
    end
  end

  defp parse_escape(_bin, _acc), do: {:error, :syntax}

  defp parse_hex4(h1, h2, h3, h4) do
    with {:ok, a} <- hex_val(h1),
         {:ok, b} <- hex_val(h2),
         {:ok, c} <- hex_val(h3),
         {:ok, d} <- hex_val(h4) do
      {:ok, a * 4096 + b * 256 + c * 16 + d}
    end
  end

  defp hex_val(c) when c >= ?0 and c <= ?9, do: {:ok, c - ?0}
  defp hex_val(c) when c >= ?a and c <= ?f, do: {:ok, c - ?a + 10}
  defp hex_val(c) when c >= ?A and c <= ?F, do: {:ok, c - ?A + 10}
  defp hex_val(_), do: {:error, :syntax}

  # -- Numbers --

  defp parse_number(bin) do
    with {:ok, neg?, rest1} <- scan_sign(bin),
         {:ok, int_len, rest2} <- scan_int(rest1),
         {:ok, frac?, frac_len, rest3} <- scan_frac(rest2),
         {:ok, exp?, exp_len, rest4} <- scan_exp(rest3) do
      total_len = if(neg?, do: 1, else: 0) + int_len + frac_len + exp_len
      token = binary_part(bin, 0, total_len)

      if not frac? and not exp? do
        if byte_size(token) > @max_int_bytes do
          {:error, :syntax}
        else
          {:ok, String.to_integer(token), rest4}
        end
      else
        case parse_float_token(token, neg?) do
          {:ok, value} -> {:ok, value, rest4}
          :error -> {:error, :syntax}
        end
      end
    end
  end

  defp scan_sign(<<?-, rest::binary>>), do: {:ok, true, rest}
  defp scan_sign(bin), do: {:ok, false, bin}

  defp scan_int(<<?0, rest::binary>>), do: {:ok, 1, rest}

  defp scan_int(<<d, rest::binary>>) when d >= ?1 and d <= ?9 do
    {more, rest2} = scan_digits(rest, 0)
    {:ok, 1 + more, rest2}
  end

  defp scan_int(_bin), do: {:error, :syntax}

  defp scan_frac(<<?., d, rest::binary>>) when d >= ?0 and d <= ?9 do
    {more, rest2} = scan_digits(rest, 0)
    {:ok, true, 2 + more, rest2}
  end

  defp scan_frac(<<?., _rest::binary>>), do: {:error, :syntax}
  defp scan_frac(bin), do: {:ok, false, 0, bin}

  defp scan_exp(<<e, rest::binary>>) when e == ?e or e == ?E do
    {sign_len, rest1} =
      case rest do
        <<s, r::binary>> when s == ?+ or s == ?- -> {1, r}
        r -> {0, r}
      end

    case rest1 do
      <<d, rest2::binary>> when d >= ?0 and d <= ?9 ->
        {more, rest3} = scan_digits(rest2, 0)
        {:ok, true, 1 + sign_len + 1 + more, rest3}

      _ ->
        {:error, :syntax}
    end
  end

  defp scan_exp(bin), do: {:ok, false, 0, bin}

  defp scan_digits(<<d, rest::binary>>, count) when d >= ?0 and d <= ?9 do
    scan_digits(rest, count + 1)
  end

  defp scan_digits(bin, count), do: {count, bin}

  defp parse_float_token(token, neg?) do
    unsigned = if neg?, do: binary_part(token, 1, byte_size(token) - 1), else: token

    {mantissa, exponent_text} =
      case :binary.split(unsigned, ["e", "E"]) do
        [m, e] -> {m, e}
        [m] -> {m, "0"}
      end

    exponent_text =
      case exponent_text do
        <<?+, r::binary>> -> r
        other -> other
      end

    exponent = String.to_integer(exponent_text)

    {digits, places} =
      case :binary.split(mantissa, ".") do
        [whole, frac] -> {whole <> frac, byte_size(frac)}
        [whole] -> {whole, 0}
      end

    magnitude = String.to_integer(digits)
    adjusted = exponent - places + byte_size(Integer.to_string(magnitude)) - 1

    cond do
      magnitude != 0 and adjusted > 309 ->
        :error

      magnitude == 0 or adjusted < -400 ->
        {:ok, if(neg?, do: -0.0, else: 0.0)}

      true ->
        norm =
          if String.contains?(mantissa, "."), do: token, else: mantissa <> ".0e" <> exponent_text

        norm =
          if neg? and not String.starts_with?(norm, "-"), do: "-" <> norm, else: norm

        try do
          {:ok, :erlang.binary_to_float(norm)}
        rescue
          ArgumentError -> :error
        end
    end
  end

  # -- Whitespace --

  defp skip_ws(<<b, rest::binary>>) when b in [?\s, ?\t, ?\r, ?\n], do: skip_ws(rest)
  defp skip_ws(bin), do: bin

  defp ws_only?(<<>>), do: true
  defp ws_only?(_), do: false
end
