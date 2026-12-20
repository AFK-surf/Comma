defmodule SalixVerifiedKernel.Session.Data do
  @moduledoc false

  alias SalixVerifiedKernel.Session.Effect

  @spec get_in_map(term(), term(), term()) :: term()
  def get_in_map(map, key, fallback \\ nil)
  def get_in_map(map, key, fallback) when is_map(map), do: Map.get(map, key, fallback)
  def get_in_map(_value, _key, fallback), do: fallback

  @spec get_in_map!(term(), term(), term()) :: term()
  def get_in_map!(map, key, fallback \\ nil)
  def get_in_map!(map, key, fallback) when is_map(map), do: Map.get(map, key, fallback)
  def get_in_map!(value, _key, _fallback), do: Effect.fail(:badmap, [value])

  @spec fetch(term(), term()) :: term()
  def fetch(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Effect.fail(:badkey, [key, map])
    end
  end

  def fetch(value, _key), do: Effect.fail(:badmap, [value])

  @spec field(term(), atom()) :: term()
  def field(value, name) when is_atom(name), do: fetch(value, name)

  @spec put(term(), term(), term()) :: map()
  def put(map, key, item) when is_map(map), do: Map.put(map, key, item)
  def put(value, _key, _item), do: Effect.fail(:badmap, [value])

  @spec write!(term(), [{atom(), term()}]) :: map()
  def write!(value, entries) do
    Enum.reduce(entries, value, fn {k, v}, state ->
      _ = field(state, k)
      put(state, k, v)
    end)
  end

  @spec remove(term(), term()) :: map()
  def remove(map, key) when is_map(map), do: Map.delete(map, key)
  def remove(value, _key), do: Effect.fail(:badmap, [value])

  @spec entries(term()) :: [{term(), term()}]
  def entries(map) when is_map(map), do: Map.to_list(map)
  def entries(value), do: Effect.fail(:badmap, [value])

  @spec merge(term(), term()) :: map()
  def merge(left, right) when is_map(left) and is_map(right), do: Map.merge(left, right)
  def merge(left, _right) when not is_map(left), do: Effect.fail(:badmap, [left])
  def merge(_left, right), do: Effect.fail(:badmap, [right])

  @spec select(term(), [binary()], boolean()) :: map()
  def select(value, keys, drop_nil? \\ false) do
    if is_map(value) do
      Enum.reduce(keys, %{}, fn name, acc ->
        if Map.has_key?(value, name) do
          item = Map.get(value, name)
          if not drop_nil? or item !== nil, do: Map.put(acc, name, item), else: acc
        else
          acc
        end
      end)
    else
      %{}
    end
  end

  @spec present(term()) :: term()
  def present(map) when is_map(map) do
    :maps.filter(fn _k, v -> v !== nil end, map)
  end

  def present(value), do: value

  @spec wrap(term()) :: list()
  def wrap(xs) when is_list(xs), do: xs
  def wrap(nil), do: []
  def wrap(other), do: [other]

  @spec as_list(term()) :: list()
  def as_list(xs) when is_list(xs), do: xs
  def as_list(other), do: Effect.fail(:badarg, [other])

  @spec append(term(), term()) :: list()
  def append(left, right), do: as_list(left) ++ as_list(right)

  @spec add(term(), term()) :: number()
  def add(left, right) when is_number(left) and is_number(right), do: left + right
  def add(_left, _right), do: Effect.fail(:badarith, [])

  @spec sub(term(), term()) :: number()
  def sub(left, right) when is_number(left) and is_number(right), do: left - right
  def sub(_left, _right), do: Effect.fail(:badarith, [])

  @spec access!(term(), term()) :: term()
  def access!(nil, _key), do: nil

  def access!(map, key) when is_map(map) do
    if Map.has_key?(map, :__struct__) do
      Effect.fail(:schema, ["expected plain map for field access"])
    else
      Map.get(map, key)
    end
  end

  def access!(_other, _key), do: Effect.fail(:schema, ["expected plain map for field access"])

  @spec event(term(), binary()) :: term()
  def event(value, name), do: access!(value, name)

  @spec fetch_existing_atom(binary()) :: {:ok, atom()} | :error
  def fetch_existing_atom(name) when is_binary(name) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError -> :error
  end

  @spec to_existing_atom!(binary()) :: atom()
  def to_existing_atom!(name) when is_binary(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError ->
      SalixVerifiedKernel.ensure_atoms_loaded()
      String.to_existing_atom(name)
  end

  @spec get_atom_key(term(), binary(), term()) :: term()
  def get_atom_key(map, key, fallback \\ nil)

  def get_atom_key(map, key, fallback) when is_map(map) and is_binary(key) do
    case fetch_existing_atom(key) do
      {:ok, atom} -> Map.get(map, atom, fallback)
      :error -> fallback
    end
  end

  def get_atom_key(_value, _key, fallback), do: fallback

  @spec has_atom_key?(term(), binary()) :: boolean()
  def has_atom_key?(map, key) when is_map(map) and is_binary(key) do
    case fetch_existing_atom(key) do
      {:ok, atom} -> Map.has_key?(map, atom)
      :error -> false
    end
  end

  def has_atom_key?(_value, _key), do: false

  @spec delete_atom_key(term(), binary()) :: term()
  def delete_atom_key(map, key) when is_map(map) and is_binary(key) do
    case fetch_existing_atom(key) do
      {:ok, atom} -> Map.delete(map, atom)
      :error -> map
    end
  end

  def delete_atom_key(value, _key), do: value

  @spec remove_atom_key(term(), binary()) :: map()
  def remove_atom_key(map, key) when is_map(map) and is_binary(key) do
    case fetch_existing_atom(key) do
      {:ok, atom} -> Map.delete(map, atom)
      :error -> map
    end
  end

  def remove_atom_key(value, _key), do: Effect.fail(:badmap, [value])

  @spec alias_atom_first(term(), binary()) :: term()
  def alias_atom_first(value, key) when is_binary(key) do
    case fetch_existing_atom(key) do
      {:ok, atom} -> alias_val(value, atom, key)
      :error -> access!(value, key)
    end
  end

  @spec alias_string_first(term(), binary()) :: term()
  def alias_string_first(value, key) when is_binary(key) do
    case fetch_existing_atom(key) do
      {:ok, atom} -> alias_val(value, key, atom)
      :error -> access!(value, key)
    end
  end

  @spec alias_val(term(), term(), term()) :: term()
  def alias_val(value, first, second) do
    found = access!(value, first)
    if truthy?(found), do: found, else: access!(value, second)
  end

  @spec aliases(term(), [term()]) :: term()
  def aliases(_value, []), do: nil
  def aliases(value, [key]), do: access!(value, key)

  def aliases(value, [key | rest]) do
    found = access!(value, key)
    if truthy?(found), do: found, else: aliases(value, rest)
  end

  @spec truthy?(term()) :: boolean()
  def truthy?(nil), do: false
  def truthy?(false), do: false
  def truthy?(_), do: true

  @spec default(term(), term()) :: term()
  def default(nil, fallback), do: fallback
  def default(false, fallback), do: fallback
  def default(value, _fallback), do: value

  @spec truthy_put(term(), term(), term()) :: map()
  def truthy_put(value, key, item), do: if(truthy?(item), do: put(value, key, item), else: value)

  @spec nonnil_put(term(), term(), term()) :: map()
  def nonnil_put(value, key, item), do: if(item !== nil, do: put(value, key, item), else: value)

  @spec uniq(list()) :: list()
  def uniq(xs) when is_list(xs) do
    if Enum.all?(xs, &is_binary/1) do
      {rev, _seen} =
        Enum.reduce(xs, {[], MapSet.new()}, fn v, {acc, seen} ->
          if MapSet.member?(seen, v), do: {acc, seen}, else: {[v | acc], MapSet.put(seen, v)}
        end)

      Enum.reverse(rev)
    else
      Enum.reduce(xs, [], fn x, seen ->
        if Enum.any?(seen, &(&1 === x)), do: seen, else: seen ++ [x]
      end)
    end
  end

  @spec trim(binary()) :: binary()
  def trim(raw) when is_binary(raw) do
    size = byte_size(raw)
    start_pos = trim_front(raw, 0, size)
    stop_pos = trim_back(raw, start_pos, size)

    cond do
      start_pos == 0 and stop_pos == size -> raw
      String.valid?(raw) -> binary_part(raw, start_pos, stop_pos - start_pos)
      true -> raw
    end
  end

  defp trim_front(_raw, pos, size) when pos >= size, do: pos

  defp trim_front(raw, pos, size) do
    {code, len} = utf8_char_at(raw, pos, size)
    if whitespace?(code), do: trim_front(raw, pos + len, size), else: pos
  end

  defp trim_back(_raw, start_pos, stop_pos) when stop_pos <= start_pos, do: stop_pos

  defp trim_back(raw, start_pos, stop_pos) do
    lead = lead_index(raw, stop_pos - 1, 3)
    {code, _len} = utf8_char_at(raw, lead, byte_size(raw))
    if whitespace?(code), do: trim_back(raw, start_pos, lead), else: stop_pos
  end

  defp lead_index(_raw, k, 0), do: k

  defp lead_index(raw, k, fuel) do
    byte = :binary.at(raw, k)
    if k > 0 and byte >= 0x80 and byte < 0xC0, do: lead_index(raw, k - 1, fuel - 1), else: k
  end

  defp utf8_char_at(raw, pos, size) do
    b0 = :binary.at(raw, pos)

    len =
      cond do
        b0 < 0x80 -> 1
        b0 < 0xE0 -> 2
        b0 < 0xF0 -> 3
        true -> 4
      end

    if pos + len > size do
      {0xFFFD, 1}
    else
      case len do
        1 ->
          {b0, 1}

        2 ->
          b1 = :binary.at(raw, pos + 1)
          {Bitwise.bor(Bitwise.bsl(rem(b0, 0x20), 6), rem(b1, 0x40)), 2}

        3 ->
          b1 = :binary.at(raw, pos + 1)
          b2 = :binary.at(raw, pos + 2)

          {Bitwise.bor(
             Bitwise.bsl(rem(b0, 0x10), 12),
             Bitwise.bor(Bitwise.bsl(rem(b1, 0x40), 6), rem(b2, 0x40))
           ), 3}

        4 ->
          b1 = :binary.at(raw, pos + 1)
          b2 = :binary.at(raw, pos + 2)
          b3 = :binary.at(raw, pos + 3)

          {Bitwise.bor(
             Bitwise.bsl(rem(b0, 0x08), 18),
             Bitwise.bor(
               Bitwise.bsl(rem(b1, 0x40), 12),
               Bitwise.bor(Bitwise.bsl(rem(b2, 0x40), 6), rem(b3, 0x40))
             )
           ), 4}
      end
    end
  end

  defp whitespace?(n) do
    (n >= 9 and n <= 13) or n == 32 or n == 133 or n == 160 or n == 5760 or
      (n >= 8192 and n <= 8202) or n == 8232 or n == 8233 or n == 8239 or n == 8287 or n == 12288
  end

  @spec missing?(term()) :: boolean()
  def missing?(raw) when is_binary(raw), do: trim(raw) == ""
  def missing?(nil), do: true
  def missing?(_), do: false

  @spec char_data(term()) :: {:ok, binary()} | :error
  def char_data(raw) when is_binary(raw) do
    if String.valid?(raw), do: {:ok, raw}, else: :error
  end

  def char_data(n) when is_integer(n) do
    if n >= 0 and n <= 0x10FFFF and not (n >= 0xD800 and n <= 0xDFFF) do
      {:ok, <<n::utf8>>}
    else
      :error
    end
  end

  def char_data(list) when is_list(list) do
    case char_data_list(list, []) do
      {:ok, parts} -> {:ok, IO.iodata_to_binary(parts)}
      :error -> :error
    end
  end

  def char_data(_other), do: :error

  defp char_data_list([], acc), do: {:ok, Enum.reverse(acc)}

  defp char_data_list([item | rest], acc) do
    case char_data(item) do
      {:ok, part} -> char_data_list(rest, [part | acc])
      :error -> :error
    end
  end

  defp char_data_list(_improper, _acc), do: :error

  @spec string_chars!(term()) :: binary()
  def string_chars!(value) when is_binary(value), do: value
  def string_chars!(nil), do: ""
  def string_chars!(value) when is_atom(value), do: Atom.to_string(value)
  def string_chars!(value) when is_integer(value), do: Integer.to_string(value)
  def string_chars!(value) when is_float(value), do: Float.to_string(value)

  def string_chars!(value) when is_list(value) do
    case char_data(value) do
      {:ok, bin} -> bin
      :error -> Effect.fail(:schema, ["expected Unicode character data"])
    end
  end

  def string_chars!(_other),
    do: Effect.fail(:schema, ["value has no schema-defined string conversion"])

  @spec enum_until(term(), acc, (acc, term() -> {boolean(), acc})) :: acc when acc: term()
  def enum_until(value, initial, step) when is_list(value) do
    enum_list_loop(value, initial, step)
  end

  def enum_until(value, initial, step) when is_map(value) do
    case Map.get(value, :__struct__) do
      nil ->
        if Map.has_key?(value, :__struct__) do
          Effect.fail(:schema, ["expected an enumerable data container"])
        else
          enum_list_loop(Map.to_list(value), initial, step)
        end

      MapSet ->
        case Map.get(value, :map) do
          members when is_map(members) ->
            enum_list_loop(Map.keys(members), initial, step)

          _ ->
            Effect.fail(:schema, ["invalid MapSet data"])
        end

      _ ->
        Effect.fail(:schema, ["expected an enumerable data container"])
    end
  end

  def enum_until(_value, _initial, _step),
    do: Effect.fail(:schema, ["expected an enumerable data container"])

  defp enum_list_loop([], acc, _step), do: acc

  defp enum_list_loop([item | rest], acc, step) do
    {more?, next} = step.(acc, item)
    if more?, do: enum_list_loop(rest, next, step), else: next
  end

  defp enum_list_loop(_improper, _acc, _step), do: Effect.fail(:enum_reduce_tail, [])

  @spec enum_fold(term(), acc, (acc, term() -> acc)) :: acc when acc: term()
  def enum_fold(value, initial, step) when is_list(value) do
    enum_fold_list(value, initial, step)
  end

  def enum_fold(value, initial, step) do
    enum_until(value, initial, fn acc, item -> {true, step.(acc, item)} end)
  end

  defp enum_fold_list([], acc, _step), do: acc
  defp enum_fold_list([item | rest], acc, step), do: enum_fold_list(rest, step.(acc, item), step)
  defp enum_fold_list(_improper, _acc, _step), do: Effect.fail(:enum_reduce_tail, [])

  @spec enum_map(term(), (term() -> term())) :: list()
  def enum_map(value, fun) do
    value
    |> enum_fold([], fn acc, item -> [fun.(item) | acc] end)
    |> Enum.reverse()
  end

  @spec enum_find(term(), (term() -> boolean())) :: term()
  def enum_find(value, fun) do
    enum_until(value, nil, fn _acc, item ->
      if fun.(item), do: {false, item}, else: {true, nil}
    end)
  end

  @spec shallow_stringify(term()) :: map()
  def shallow_stringify(value) do
    xs = entries(value)

    if Enum.all?(xs, fn {k, _v} -> is_binary(k) end) do
      value
    else
      enum_fold(value, %{}, fn acc, {k, v} ->
        put(acc, string_chars!(k), v)
      end)
    end
  end

  @spec stringify(term()) :: term()
  def stringify(value) when is_map(value) do
    enum_fold(value, %{}, fn acc, {k, v} ->
      key = string_chars!(k)
      put(acc, key, stringify(v))
    end)
  end

  def stringify(value) when is_list(value), do: stringify_list(value, [])
  def stringify(value), do: value

  defp stringify_list([], acc), do: Enum.reverse(acc)
  defp stringify_list([h | t], acc), do: stringify_list(t, [stringify(h) | acc])
  defp stringify_list(_improper, _acc), do: Effect.fail(:enum_map_tail, [])

  @spec integer_value(term()) :: integer()
  def integer_value(n) when is_integer(n), do: n
  def integer_value(f) when is_float(f), do: trunc(f)

  def integer_value(raw) when is_binary(raw) do
    if String.valid?(raw) do
      {neg?, digits} =
        case raw do
          <<?-, rest::binary>> -> {true, rest}
          <<?+, rest::binary>> -> {false, rest}
          other -> {false, other}
        end

      if digits != "" and ascii_digits?(digits) do
        mag = String.to_integer(digits)
        if neg?, do: -mag, else: mag
      else
        0
      end
    else
      0
    end
  end

  def integer_value(_other), do: 0

  defp ascii_digits?(<<>>), do: true
  defp ascii_digits?(<<d, rest::binary>>) when d >= ?0 and d <= ?9, do: ascii_digits?(rest)
  defp ascii_digits?(_), do: false

  @spec numeric_eq?(term(), term()) :: boolean()
  def numeric_eq?(a, b) when is_number(a) and is_number(b), do: a == b
  def numeric_eq?(a, b), do: a === b

  @spec greater?(term(), term()) :: boolean()
  def greater?(a, b) do
    check_orderable!(a)
    check_orderable!(b)
    a > b
  end

  @spec at_most?(term(), term()) :: boolean()
  def at_most?(a, b) do
    check_orderable!(a)
    check_orderable!(b)
    a <= b
  end

  @spec maximum(term(), term()) :: term()
  def maximum(a, b) do
    check_orderable!(a)
    check_orderable!(b)
    if a >= b, do: a, else: b
  end

  @spec minimum(term(), term()) :: term()
  def minimum(a, b) do
    check_orderable!(a)
    check_orderable!(b)
    if a <= b, do: a, else: b
  end

  @spec sorted(list()) :: list()
  def sorted(xs) when is_list(xs) do
    Enum.each(xs, &check_orderable!/1)
    Enum.sort(xs, &(&1 <= &2))
  end

  @spec sorted_keys(list()) :: list()
  def sorted_keys(xs) when is_list(xs) do
    Enum.each(xs, &check_orderable!/1)
    Enum.sort(xs, &compare_strict/2)
  end

  @spec sorted_by(list(), (term() -> term()), boolean()) :: list()
  def sorted_by(xs, fun, descending? \\ false) when is_list(xs) do
    keyed = Enum.map(xs, fn x -> {fun.(x), x} end)
    Enum.each(keyed, fn {k, _} -> check_orderable!(k) end)

    keyed
    |> Enum.sort(fn {kx, _}, {ky, _} ->
      if descending?, do: ky <= kx, else: kx <= ky
    end)
    |> Enum.map(fn {_, v} -> v end)
  end

  defp compare_strict(a, b) do
    cond do
      a < b -> true
      a > b -> false
      is_integer(a) and is_float(b) -> true
      is_float(a) and is_integer(b) -> false
      true -> a <= b
    end
  end

  defp check_orderable!(value)
       when is_pid(value) or is_reference(value) or is_function(value) or is_port(value),
       do: Effect.fail(:schema, ["unsupported term order"])

  defp check_orderable!(value) when is_tuple(value) do
    Enum.each(Tuple.to_list(value), &check_orderable!/1)
  end

  defp check_orderable!(value) when is_list(value), do: check_orderable_list!(value)

  defp check_orderable!(value) when is_map(value) do
    Enum.each(:maps.to_list(value), fn {k, v} ->
      check_orderable!(k)
      check_orderable!(v)
    end)
  end

  defp check_orderable!(_value), do: :ok

  defp check_orderable_list!([]), do: :ok

  defp check_orderable_list!([h | t]) do
    check_orderable!(h)
    check_orderable_list!(t)
  end

  defp check_orderable_list!(tail), do: check_orderable!(tail)

  @spec deterministic(term()) :: binary()
  def deterministic(term), do: :erlang.term_to_binary(term, [:deterministic, {:minor_version, 2}])

  @spec sha256(binary()) :: binary()
  def sha256(bytes) when is_binary(bytes), do: :crypto.hash(:sha256, bytes)

  @spec hex(binary()) :: binary()
  def hex(bytes) when is_binary(bytes), do: Base.encode16(bytes, case: :lower)

  @spec fingerprint(term()) :: binary()
  def fingerprint(term), do: term |> deterministic() |> sha256() |> hex()

  @spec set_member?(term(), term()) :: boolean()
  def set_member?(set, key) do
    if not truthy?(set) do
      false
    else
      if is_map(set) and Map.get(set, :__struct__) === MapSet and is_map(Map.get(set, :map)) do
        Map.has_key?(Map.get(set, :map), key)
      else
        Effect.fail(:schema, ["expected MapSet data"])
      end
    end
  end

  @spec set_put(term(), term()) :: MapSet.t()
  def set_put(set, key) do
    if not truthy?(set) do
      %{__struct__: MapSet, map: %{key => []}}
    else
      if is_map(set) and Map.get(set, :__struct__) === MapSet and is_map(Map.get(set, :map)) do
        Map.put(set, :map, Map.put(Map.get(set, :map), key, []))
      else
        Effect.fail(:schema, ["expected MapSet data"])
      end
    end
  end

  @spec dedupe_hit?(term(), [term()]) :: boolean()
  def dedupe_hit?(_set, []), do: false

  def dedupe_hit?(set, [key | rest]) do
    if set_member?(set, key), do: true, else: dedupe_hit?(set, rest)
  end

  @spec add_dedupe(term(), [term()]) :: MapSet.t()
  def add_dedupe(set, keys), do: Enum.reduce(keys, set, &set_put(&2, &1))

  @spec valid_id?(term(), binary()) :: boolean()
  def valid_id?(value, prefix) when is_binary(value) do
    size = byte_size(prefix)
    body_size = byte_size(value) - size - 1

    byte_size(value) >= size + 20 and
      binary_part(value, 0, size) == prefix and
      :binary.at(value, size) == ?_ and
      (body_size == 19 or (body_size == 20 and :binary.at(value, size + 20) == ?\n)) and
      ascii_digits?(binary_part(value, size + 1, 19))
  end

  def valid_id?(_value, _prefix), do: false

  @spec contains_bytes?(binary(), binary()) :: boolean()
  def contains_bytes?(_haystack, <<>>), do: true

  def contains_bytes?(haystack, needle) when is_binary(haystack) and is_binary(needle) do
    :binary.match(haystack, needle) != :nomatch
  end
end
