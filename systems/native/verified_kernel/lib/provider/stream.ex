defmodule SalixVerifiedKernel.Provider.Stream do
  @moduledoc false
  import SalixVerifiedKernel.Provider.Common
  alias SalixVerifiedKernel.Provider.Usage

  def data_payload(line) when is_binary(line) do
    line = trim(line)

    case line do
      <<"data:", raw::binary>> ->
        if String.valid?(raw), do: trim_leading_ws(raw), else: raw

      _ ->
        nil
    end
  end

  defp trim_leading_ws(<<>>), do: ""

  defp trim_leading_ws(<<c::utf8, rest::binary>> = bin) do
    if whitespace?(c), do: trim_leading_ws(rest), else: bin
  end

  def event(line) do
    with payload when is_binary(payload) <- data_payload(line),
         value when is_map(value) <- decode(payload) do
      value
    else
      _ -> nil
    end
  end

  def split_lines(raw) when is_binary(raw) do
    parts = :binary.split(raw, "\n", [:global])
    {rest, rev_lines} = parts |> Enum.reverse() |> then(fn [tail | head] -> {tail, head} end)
    {Enum.reverse(rev_lines), rest}
  end

  def events(raw) when is_binary(raw) do
    {lines, rest} = split_lines(raw)
    (lines ++ [rest]) |> Enum.map(&event/1) |> Enum.reject(&is_nil/1)
  end

  defp keys(index, item, call) do
    [
      {:output, index},
      {:item, item},
      {:call, call}
    ]
    |> Enum.filter(fn {kind, value} ->
      (kind == :output and is_integer(value) and value >= 0) or nonempty(value)
    end)
  end

  defp event_keys(ev), do: keys(get(ev, "output_index"), get(ev, "item_id"), get(ev, "call_id"))

  defp resolved_key(st, ks) do
    tool_names = st.tool_names
    Enum.find(ks, List.first(ks), &Map.has_key?(tool_names, &1))
  end

  defp emit_tool(st, ev, fragment) do
    ks = event_keys(ev)
    key = resolved_key(st, ks)

    if key == nil or not nonempty(fragment) or key in st.rejected do
      []
    else
      name = ks |> Enum.map(&Map.get(st.tool_names, &1)) |> coalesce()

      [
        {:tool,
         %{
           index: coalesce([get(ev, "output_index"), get(ev, "item_id"), get(ev, "call_id"), 0]),
           id: get(ev, "call_id"),
           name: name,
           fragment: fragment
         }}
      ]
    end
  end

  defp reject(st, key) do
    rejected = if key in st.rejected, do: st.rejected, else: [key | st.rejected]
    %{st | partial: nil, rejected: rejected}
  end

  defp discard(%{partial: nil} = st), do: st
  defp discard(%{partial: p} = st), do: reject(st, p.key)

  defp identity(ev) do
    Enum.map(["output_index", "item_id", "call_id", "sequence_number"], &get(ev, &1))
  end

  defp reconcile(%{partial: nil} = st, ev) do
    {st, emit_tool(st, ev, get(ev, "delta"))}
  end

  defp reconcile(%{partial: p} = st, ev) do
    decoded = p.decoded |> Enum.reverse() |> IO.iodata_to_binary()
    fragment = get(ev, "delta")
    decoded_size = byte_size(decoded)

    if identity(p.event) == identity(ev) and p.pending == "" and is_binary(fragment) and
         byte_size(fragment) >= decoded_size and binary_part(fragment, 0, decoded_size) == decoded do
      next = %{st | partial: nil}
      tail = binary_part(fragment, decoded_size, byte_size(fragment) - decoded_size)
      {next, emit_tool(next, ev, tail)}
    else
      {reject(st, p.key), []}
    end
  end

  defp delta(kind, text), do: if(nonempty(text), do: [{kind, text}], else: [])

  defp line(protocol, st, raw) do
    case event(raw) do
      nil ->
        {discard(st), []}

      ev when protocol == "chat" ->
        d = ev |> get("choices") |> items() |> List.first() |> get("delta")
        text = delta(:text, get(d, "content"))

        calls =
          d
          |> get("tool_calls")
          |> items()
          |> Enum.flat_map(fn c ->
            f = get(c, "function")
            name = get(f, "name")
            fragment = coalesce([get(f, "arguments"), ""])

            if is_map(c) and (name != nil or fragment != "") do
              [
                {:tool,
                 %{
                   index: coalesce([get(c, "index"), 0]),
                   id: get(c, "id"),
                   name: name,
                   fragment: fragment
                 }}
              ]
            else
              []
            end
          end)

        reasoning =
          if nonempty(get(d, "reasoning_content")),
            do: get(d, "reasoning_content"),
            else: get(d, "reasoning")

        {st, text ++ calls ++ delta(:private_reasoning, reasoning)}

      ev when protocol == "anthropic" ->
        type = get(ev, "type")
        d = get(ev, "delta")
        idx = get(ev, "index")

        cond do
          type == "content_block_start" and get(get(ev, "content_block"), "type") == "tool_use" ->
            name = get(get(ev, "content_block"), "name")
            {%{st | tool_names: Map.put(st.tool_names, idx, name)}, []}

          type != "content_block_delta" ->
            {st, []}

          get(d, "type") == "text_delta" ->
            {st, [{:text, get(d, "text")}]}

          get(d, "type") == "thinking_delta" ->
            {st, delta(:private_reasoning, get(d, "thinking"))}

          get(d, "type") == "input_json_delta" ->
            {st,
             [
               {:tool,
                %{
                  index: idx,
                  id: nil,
                  name: Map.get(st.tool_names, idx),
                  fragment: coalesce([get(d, "partial_json"), ""])
                }}
             ]}

          true ->
            {st, []}
        end

      ev ->
        type = get(ev, "type")

        cond do
          type == "response.output_text.delta" and nonempty(get(ev, "delta")) ->
            {st, delta(:text, get(ev, "delta"))}

          type == "response.reasoning_summary_text.delta" and nonempty(get(ev, "delta")) ->
            {st, delta(:public_summary, get(ev, "delta"))}

          type == "response.output_item.added" and get(get(ev, "item"), "type") == "function_call" ->
            item = get(ev, "item")
            name = get(item, "name")

            if nonempty(name) do
              names =
                keys(get(ev, "output_index"), get(item, "id"), get(item, "call_id"))
                |> Enum.reduce(st.tool_names, &Map.put(&2, &1, name))

              {%{st | tool_names: names}, []}
            else
              {st, []}
            end

          type == "response.function_call_arguments.delta" ->
            reconcile(st, ev)

          true ->
            {discard(st), []}
        end
    end
  end

  defp skip_ws(raw, pos) when pos < byte_size(raw) do
    if :binary.at(raw, pos) in [32, 9, 10, 13], do: skip_ws(raw, pos + 1), else: pos
  end

  defp skip_ws(_raw, pos), do: pos

  defp partial_metadata(raw) do
    find_partial_metadata(raw, 0)
  end

  defp find_partial_metadata(raw, start) do
    size = byte_size(raw)

    case :binary.match(raw, "\"delta\"", scope: {start, size - start}) do
      :nomatch ->
        nil

      {pos, 7} ->
        colon = skip_ws(raw, pos + 7)

        if colon < size and :binary.at(raw, colon) == ?: do
          quote = skip_ws(raw, colon + 1)

          if quote < size and :binary.at(raw, quote) == ?" do
            prefix = binary_part(raw, 0, quote) <> "\"\"}"

            case decode(prefix) do
              ev when is_map(ev) ->
                if get(ev, "type") == "response.function_call_arguments.delta" and
                     get(ev, "delta") == "" and event_keys(ev) != [] do
                  {ev, quote + 1}
                else
                  find_partial_metadata(raw, pos + 1)
                end

              _ ->
                find_partial_metadata(raw, pos + 1)
            end
          else
            find_partial_metadata(raw, pos + 1)
          end
        else
          find_partial_metadata(raw, pos + 1)
        end
    end
  end

  defp hex_digit(c) when c >= ?0 and c <= ?9, do: c - ?0
  defp hex_digit(c) when c >= ?a and c <= ?f, do: c - ?a + 10
  defp hex_digit(c) when c >= ?A and c <= ?F, do: c - ?A + 10
  defp hex_digit(_), do: nil

  defp scan_string(raw, start, mode) do
    do_scan_string(raw, start, byte_size(raw), mode, [])
  end

  defp do_scan_string(_raw, pos, _size, :done, out),
    do: {:ok, :done, IO.iodata_to_binary(Enum.reverse(out)), pos, true}

  defp do_scan_string(_raw, pos, size, mode, out) when pos >= size,
    do: {:ok, mode, IO.iodata_to_binary(Enum.reverse(out)), pos, false}

  defp do_scan_string(raw, pos, size, mode, out) do
    byte = :binary.at(raw, pos)
    next_pos = pos + 1

    case mode do
      :plain ->
        cond do
          byte == ?" -> {:ok, :done, IO.iodata_to_binary(Enum.reverse(out)), next_pos, true}
          byte == ?\\ -> do_scan_string(raw, next_pos, size, :escape, out)
          byte < 32 -> :error
          true -> do_scan_string(raw, next_pos, size, :plain, [byte | out])
        end

      :escape ->
        if byte == ?u do
          do_scan_string(raw, next_pos, size, {:unicode, 0, 0, 0}, out)
        else
          decoded =
            case byte do
              ?" -> ?"
              ?\\ -> ?\\
              ?/ -> ?/
              ?b -> 8
              ?f -> 12
              ?n -> 10
              ?r -> 13
              ?t -> 9
              _ -> nil
            end

          if decoded == nil do
            :error
          else
            do_scan_string(raw, next_pos, size, :plain, [decoded | out])
          end
        end

      {:unicode, high, count, value} ->
        case hex_digit(byte) do
          nil ->
            :error

          digit ->
            value = value * 16 + digit

            cond do
              count != 3 ->
                do_scan_string(raw, next_pos, size, {:unicode, high, count + 1, value}, out)

              high != 0 ->
                if value < 0xDC00 or value > 0xDFFF do
                  :error
                else
                  codepoint = 0x10000 + (high - 0xD800) * 0x400 + value - 0xDC00
                  do_scan_string(raw, next_pos, size, :plain, [<<codepoint::utf8>> | out])
                end

              value >= 0xD800 and value <= 0xDBFF ->
                do_scan_string(raw, next_pos, size, {:surrogate_backslash, value}, out)

              value >= 0xDC00 and value <= 0xDFFF ->
                :error

              true ->
                do_scan_string(raw, next_pos, size, :plain, [<<value::utf8>> | out])
            end
        end

      {:surrogate_backslash, high} ->
        if byte != ?\\,
          do: :error,
          else: do_scan_string(raw, next_pos, size, {:surrogate_u, high}, out)

      {:surrogate_u, high} ->
        if byte != ?u,
          do: :error,
          else: do_scan_string(raw, next_pos, size, {:unicode, high, 0, 0}, out)

      _ ->
        :error
    end
  end

  defp partial_line(%{tool_callback: callback} = st, _line) when callback != true, do: {st, []}

  defp partial_line(st, line) do
    old = st.partial
    bad = if old == nil, do: st, else: discard(st)

    case line do
      <<"data:", tail::binary>> ->
        raw_start = skip_ws(tail, 0)
        raw = binary_part(tail, raw_start, byte_size(tail) - raw_start)

        if byte_size(raw) > 320 * 1024 do
          {bad, []}
        else
          p =
            if old == nil do
              case partial_metadata(raw) do
                {ev, start} ->
                  key = resolved_key(st, event_keys(ev))

                  if key == nil or key in st.rejected do
                    nil
                  else
                    %{event: ev, key: key, offset: start, mode: :plain, pending: "", decoded: []}
                  end

                nil ->
                  nil
              end
            else
              old
            end

          if p == nil do
            {st, []}
          else
            start = max(Usage.to_int(p.offset), 0)

            with true <- byte_size(raw) >= start,
                 {:ok, mode, decoded, offset, complete} <- scan_string(raw, start, p.mode) do
              candidate = p.pending <> decoded
              valid = String.valid?(candidate)

              if complete and not valid do
                {bad, []}
              else
                output = if valid, do: candidate, else: ""
                pending = if valid, do: "", else: candidate
                decoded_chunks = if output != "", do: [output | p.decoded], else: p.decoded

                next_p = %{
                  p
                  | mode: mode,
                    offset: offset,
                    pending: pending,
                    decoded: decoded_chunks
                }

                {%{st | partial: next_p}, emit_tool(st, next_p.event, output)}
              end
            else
              _ -> {bad, []}
            end
          end
        end

      _ ->
        {bad, []}
    end
  end

  def new(protocol, model, callback) do
    %{
      protocol: protocol,
      model: model,
      tool_callback: callback,
      raw: [],
      buffer: "",
      tool_names: %{},
      partial: nil,
      rejected: []
    }
  end

  def feed(st, chunk, false) do
    {%{st | raw: [chunk | st.raw]}, []}
  end

  def feed(st, chunk, true) do
    raw = [chunk | st.raw]
    protocol = st.protocol
    {lines, rest} = split_lines(st.buffer <> chunk)

    {state, output} =
      Enum.reduce(lines, {st, []}, fn item, {s, acc} ->
        {next, actions} = line(protocol, s, item)
        {next, Enum.reverse(actions) ++ acc}
      end)

    {state, output} =
      if protocol == "responses" do
        {next, actions} = partial_line(state, rest)
        {next, Enum.reverse(actions) ++ output}
      else
        {state, output}
      end

    {%{state | raw: raw, buffer: rest}, Enum.reverse(output)}
  end

  def raw_body(st), do: st.raw |> Enum.reverse() |> IO.iodata_to_binary()

  def final_actions(%{protocol: "anthropic"} = st) do
    {_next, actions} = line("anthropic", st, st.buffer)
    actions
  end

  def final_actions(_st), do: []
end
