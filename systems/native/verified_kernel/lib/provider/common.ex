defmodule SalixVerifiedKernel.Provider.Common do
  @moduledoc false

  def truthy?(v), do: v != nil and v != false

  def get(m, key) when is_map(m) and is_binary(key), do: Map.get(m, key)
  def get(_m, _key), do: nil

  def field(m, key) when is_map(m) and is_binary(key) do
    v =
      try do
        Map.get(m, String.to_existing_atom(key))
      rescue
        ArgumentError -> nil
      end

    if truthy?(v), do: v, else: Map.get(m, key)
  end

  def field(_m, _key), do: nil

  def coalesce(xs), do: Enum.find(xs, nil, &truthy?/1)

  def items(xs) when is_list(xs), do: xs
  def items(_), do: []

  def wrap(nil), do: []
  def wrap(xs) when is_list(xs), do: xs
  def wrap(v), do: [v]

  def bytes(raw) when is_binary(raw), do: raw
  def bytes(_), do: ""

  def nonempty(v), do: is_binary(v) and v != ""

  def whitespace?(codepoint) do
    (codepoint >= 9 and codepoint <= 13) or codepoint == 32 or codepoint == 133 or
      codepoint == 160 or codepoint == 5760 or (codepoint >= 8192 and codepoint <= 8202) or
      codepoint == 8232 or codepoint == 8233 or codepoint == 8239 or codepoint == 8287 or
      codepoint == 12288
  end

  def trim(raw) when is_binary(raw) do
    if String.valid?(raw), do: String.trim(raw), else: raw
  end

  def missing(nil), do: true
  def missing(raw) when is_binary(raw), do: trim(raw) == ""
  def missing(_), do: false

  def str(raw) when is_binary(raw), do: raw
  def str(nil), do: ""
  def str(atom) when is_atom(atom), do: Atom.to_string(atom)
  def str(n) when is_integer(n), do: Integer.to_string(n)
  def str(f) when is_float(f), do: Float.to_string(f)

  def str(list) when is_list(list) do
    case char_data(list) do
      {:ok, raw} -> raw
      :error -> raise ArgumentError, "expected Unicode character data"
    end
  end

  def str(_), do: raise(ArgumentError, "value has no schema-defined string conversion")

  defp char_data(list), do: do_char_data(list, [])

  defp do_char_data([], acc), do: {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

  defp do_char_data([head | tail], acc) when is_binary(head) do
    if String.valid?(head), do: do_char_data(tail, [head | acc]), else: :error
  end

  defp do_char_data([head | tail], acc) when is_integer(head) do
    if head >= 0 and head <= 0x10FFFF and not (head >= 0xD800 and head <= 0xDFFF) do
      do_char_data(tail, [<<head::utf8>> | acc])
    else
      :error
    end
  end

  defp do_char_data([head | tail], acc) when is_list(head) do
    case char_data(head) do
      {:ok, raw} -> do_char_data(tail, [raw | acc])
      :error -> :error
    end
  end

  defp do_char_data(_, _acc), do: :error

  def cat(xs), do: xs |> Enum.map(&str/1) |> IO.iodata_to_binary()

  def join(xs, sep \\ "") do
    xs |> Enum.map(&str/1) |> Enum.join(sep)
  end

  def trimmed(v), do: v |> str() |> trim()

  def member(v, values), do: is_binary(v) and v in values

  def put_optional(m, _k, nil), do: m
  def put_optional(m, k, v), do: Map.put(m, k, v)

  def merge_maps(x, y) when is_map(y), do: Map.merge(x, y)
  def merge_maps(x, _y), do: x

  def remove_key(m, key) when is_map(m), do: Map.delete(m, key)
  def remove_key(m, _key), do: m

  def encode(v) do
    v
    |> encode_value()
    |> IO.iodata_to_binary()
  catch
    :badarg -> raise ArgumentError, "badarg"
  end

  defp encode_value(nil), do: "null"
  defp encode_value(true), do: "true"
  defp encode_value(false), do: "false"
  defp encode_value(atom) when is_atom(atom), do: :json.encode_binary(Atom.to_string(atom))
  defp encode_value(n) when is_integer(n), do: :json.encode_integer(n)
  defp encode_value(f) when is_float(f), do: :json.encode_float(f)

  defp encode_value(raw) when is_binary(raw) do
    if String.valid?(raw), do: :json.encode_binary(raw), else: throw(:badarg)
  end

  defp encode_value(xs) when is_list(xs) do
    [?[, encode_list(xs, []), ?]]
  end

  defp encode_value(m) when is_map(m) do
    if is_struct(m), do: throw(:badarg)
    [?{, encode_pairs(Map.to_list(m), []), ?}]
  end

  defp encode_value(_), do: throw(:badarg)

  defp encode_list([], []), do: []
  defp encode_list([], acc), do: Enum.reverse(acc)
  defp encode_list([item], acc), do: Enum.reverse([encode_value(item) | acc])
  defp encode_list([item | rest], acc), do: encode_list(rest, [[encode_value(item), ?,] | acc])

  defp encode_pairs([], []), do: []
  defp encode_pairs([], acc), do: Enum.reverse(acc)

  defp encode_pairs([{k, v}], acc) do
    Enum.reverse([[encode_key(k), ?:, encode_value(v)] | acc])
  end

  defp encode_pairs([{k, v} | rest], acc) do
    encode_pairs(rest, [[encode_key(k), ?:, encode_value(v), ?,] | acc])
  end

  defp encode_key(k) when is_atom(k), do: encode_value(Atom.to_string(k))

  defp encode_key(k) do
    encode_value(str(k))
  rescue
    ArgumentError -> throw(:badarg)
  end

  def decode(raw) when is_binary(raw) do
    if String.valid?(raw) and check_json_depth(raw, 0, false, false) == :ok do
      decoders = %{
        null: nil,
        integer: &decode_integer/1,
        float: &decode_float/1,
        object_start: fn _ -> %{} end,
        object_push: fn key, val, acc -> Map.put_new(acc, key, val) end,
        object_finish: fn acc, old -> {acc, old} end,
        array_start: fn _ -> [] end,
        array_push: fn elem, acc -> [elem | acc] end,
        array_finish: fn acc, old -> {:lists.reverse(acc), old} end
      }

      {value, :ok, rest} = :json.decode(raw, :ok, decoders)
      if json_ws_only?(rest), do: value, else: nil
    else
      nil
    end
  rescue
    _ -> nil
  catch
    _ -> nil
  end

  def decode(_), do: nil

  defp json_ws_only?(<<>>), do: true

  defp json_ws_only?(<<ws, rest::binary>>) when ws in [?\s, ?\t, ?\r, ?\n],
    do: json_ws_only?(rest)

  defp json_ws_only?(_), do: false

  defp decode_integer(raw) do
    if byte_size(raw) > 1024, do: throw(:invalid_json), else: String.to_integer(raw)
  end

  defp decode_float(raw) do
    negative? = String.starts_with?(raw, "-")
    unsigned = if negative?, do: binary_part(raw, 1, byte_size(raw) - 1), else: raw

    {mantissa, exponent_text} =
      case String.split(unsigned, ["e", "E"], parts: 2) do
        [m] -> {m, "0"}
        [m, e] -> {m, e}
      end

    exponent_text =
      if String.starts_with?(exponent_text, "+") do
        binary_part(exponent_text, 1, byte_size(exponent_text) - 1)
      else
        exponent_text
      end

    exponent = String.to_integer(exponent_text)

    {digits, places} =
      case String.split(mantissa, ".", parts: 2) do
        [whole] -> {whole, 0}
        [whole, frac] -> {whole <> frac, byte_size(frac)}
      end

    magnitude = String.to_integer(digits)
    adjusted = exponent - places + byte_size(Integer.to_string(magnitude)) - 1

    cond do
      magnitude != 0 and adjusted > 309 ->
        throw(:invalid_json)

      magnitude == 0 or adjusted < -400 ->
        if negative?, do: -0.0, else: 0.0

      true ->
        case Float.parse(raw) do
          {value, ""} -> value
          _ -> throw(:invalid_json)
        end
    end
  end

  # Enforce the 64-level `convert 64` JSON nesting budget iteratively before calling `:json.decode/3`.
  defp check_json_depth(<<>>, 0, false, _escaped), do: :ok
  defp check_json_depth(<<>>, _depth, _in_str, _escaped), do: :error

  defp check_json_depth(<<?\\, rest::binary>>, depth, true, false),
    do: check_json_depth(rest, depth, true, true)

  defp check_json_depth(<<?", rest::binary>>, depth, true, false),
    do: check_json_depth(rest, depth, false, false)

  defp check_json_depth(<<_byte, rest::binary>>, depth, true, _escaped),
    do: check_json_depth(rest, depth, true, false)

  defp check_json_depth(<<?", rest::binary>>, depth, false, _escaped) do
    if depth >= 64, do: :error, else: check_json_depth(rest, depth, true, false)
  end

  defp check_json_depth(<<open, rest::binary>>, depth, false, _escaped)
       when open in [?[, ?{] do
    if depth >= 64, do: :error, else: check_json_depth(rest, depth + 1, false, false)
  end

  defp check_json_depth(<<close, rest::binary>>, depth, false, _escaped)
       when close in [?], ?}] do
    if depth == 0, do: :error, else: check_json_depth(rest, depth - 1, false, false)
  end

  defp check_json_depth(<<ws, rest::binary>>, depth, false, _escaped)
       when ws in [?\s, ?\t, ?\r, ?\n],
       do: check_json_depth(rest, depth, false, false)

  defp check_json_depth(<<_byte, rest::binary>>, depth, false, _escaped) do
    if depth >= 64, do: :error, else: check_json_depth(rest, depth, false, false)
  end

  def scrub_bytes(raw) when is_binary(raw) do
    if String.valid?(raw), do: raw, else: do_scrub_bytes(raw, [])
  end

  defp do_scrub_bytes(<<>>, acc), do: IO.iodata_to_binary(Enum.reverse(acc))

  defp do_scrub_bytes(<<c::utf8, rest::binary>>, acc),
    do: do_scrub_bytes(rest, [<<c::utf8>> | acc])

  defp do_scrub_bytes(<<_invalid, rest::binary>>, acc),
    do: do_scrub_bytes(rest, ["\uFFFD" | acc])

  def scrub(raw) when is_binary(raw), do: scrub_bytes(raw)
  def scrub(xs) when is_list(xs), do: Enum.map(xs, &scrub/1)

  def scrub(m) when is_map(m) do
    if is_struct(m), do: m, else: Map.new(m, fn {k, v} -> {scrub(k), scrub(v)} end)
  end

  def scrub(value), do: value

  def tool_name(name) when is_binary(name) do
    size = byte_size(name)
    size > 0 and size <= 64 and ascii_alpha?(:binary.at(name, 0)) and tool_name_bytes?(name)
  end

  def tool_name(_), do: false

  defp ascii_alpha?(c), do: (c >= ?A and c <= ?Z) or (c >= ?a and c <= ?z)

  defp tool_name_bytes?(<<>>), do: true

  defp tool_name_bytes?(<<c, rest::binary>>) do
    (ascii_alpha?(c) or (c >= ?0 and c <= ?9) or c == ?_ or c == ?-) and tool_name_bytes?(rest)
  end

  def tool_spec(protocol, spec) do
    name = get(spec, "name")
    if not tool_name(name), do: raise(ArgumentError, "invalid provider tool name")
    schema = get(spec, "input_schema")
    if not is_map(schema), do: raise(ArgumentError, "tool spec is missing input_schema")
    description = get(spec, "description")

    cond do
      protocol == "anthropic" ->
        %{"name" => name, "description" => description, "input_schema" => schema}

      protocol == "responses" ->
        %{
          "type" => "function",
          "name" => name,
          "description" => description,
          "parameters" => schema
        }

      true ->
        f = %{"name" => name, "parameters" => schema}

        f =
          if is_binary(description) and not missing(description) do
            Map.put(f, "description", description)
          else
            f
          end

        %{"type" => "function", "function" => f}
    end
  end

  def result(text, calls, metadata \\ %{}, assistant \\ false) do
    cond do
      calls != [] or assistant ->
        if metadata == %{} do
          {:assistant, text, calls}
        else
          {:assistant, text, calls, metadata}
        end

      metadata == %{} ->
        {:final, text}

      true ->
        {:final, text, metadata, %{}}
    end
  end

  def attach_trace(result, extra) when is_map(extra) and map_size(extra) > 0 do
    merge = fn m -> merge_maps(if(is_map(m), do: m, else: %{}), extra) end

    case result do
      {:final, text} ->
        {:final, text, extra}

      {:final, text, trace_meta} ->
        {:final, text, merge.(trace_meta)}

      {:final, text, provider_meta, trace_meta} ->
        {:final, text, provider_meta, merge.(trace_meta)}

      {:assistant, text, calls} ->
        {:assistant, text, calls, nil, extra}

      {:assistant, text, calls, provider_meta} ->
        {:assistant, text, calls, provider_meta, extra}

      {:assistant, text, calls, provider_meta, trace_meta} ->
        {:assistant, text, calls, provider_meta, merge.(trace_meta)}

      _ ->
        result
    end
  end

  def attach_trace(result, _extra), do: result

  def sorted_keys(keys) do
    Enum.sort(keys, fn left, right -> compare_key(left, right) != :gt end)
  end

  defp term_rank(x) when is_number(x), do: 0
  defp term_rank(x) when is_atom(x), do: 1
  defp term_rank(x) when is_tuple(x), do: 6
  defp term_rank(x) when is_map(x), do: 7
  defp term_rank([]), do: 8
  defp term_rank(x) when is_list(x), do: 9
  defp term_rank(x) when is_bitstring(x), do: 10

  defp compare_key(left, right) when left === right, do: :eq

  defp compare_key(left, right)
       when is_number(left) and is_number(right) and is_integer(left) != is_integer(right) do
    if is_integer(left), do: :lt, else: :gt
  end

  defp compare_key(left, right) do
    rl = term_rank(left)
    rr = term_rank(right)

    cond do
      rl != rr ->
        if rl < rr, do: :lt, else: :gt

      is_number(left) and is_number(right) ->
        cond do
          left < right -> :lt
          left > right -> :gt
          true -> :eq
        end

      is_atom(left) and is_atom(right) ->
        sl = Atom.to_string(left)
        sr = Atom.to_string(right)

        cond do
          sl < sr -> :lt
          sl > sr -> :gt
          true -> :eq
        end

      is_binary(left) and is_binary(right) ->
        cond do
          left < right -> :lt
          left > right -> :gt
          true -> :eq
        end

      is_tuple(left) and is_tuple(right) ->
        if tuple_size(left) != tuple_size(right) do
          if tuple_size(left) < tuple_size(right), do: :lt, else: :gt
        else
          compare_lists(Tuple.to_list(left), Tuple.to_list(right))
        end

      is_list(left) and is_list(right) ->
        compare_lists(left, right)

      is_map(left) and is_map(right) ->
        if map_size(left) != map_size(right) do
          if map_size(left) < map_size(right), do: :lt, else: :gt
        else
          xk = sorted_keys(Map.keys(left))
          yk = sorted_keys(Map.keys(right))

          case compare_lists(xk, yk) do
            :eq ->
              compare_lists(Enum.map(xk, &Map.get(left, &1)), Enum.map(yk, &Map.get(right, &1)))

            order ->
              order
          end
        end

      true ->
        cond do
          left < right -> :lt
          left > right -> :gt
          true -> :eq
        end
    end
  end

  defp compare_lists([], []), do: :eq
  defp compare_lists([], _), do: :lt
  defp compare_lists(_, []), do: :gt

  defp compare_lists([x | xs], [y | ys]) do
    case compare_key(x, y) do
      :eq -> compare_lists(xs, ys)
      order -> order
    end
  end

  def base64_url_sha256(raw, length) when is_binary(raw) do
    :crypto.hash(:sha256, raw)
    |> Base.url_encode64(padding: false)
    |> binary_part(0, length)
  end

  def select(value, keys, drop_nil \\ false) do
    Enum.reduce(keys, %{}, fn name, acc ->
      if is_map(value) and Map.has_key?(value, name) do
        v = Map.get(value, name)
        if not drop_nil or v != nil, do: Map.put(acc, name, v), else: acc
      else
        acc
      end
    end)
  end
end
