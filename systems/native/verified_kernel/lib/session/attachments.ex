defmodule SalixVerifiedKernel.Session.Attachments do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect, Json}

  def get(m, key) when is_map(m), do: Map.get(m, key)
  def get(_m, _key), do: nil

  def field(m, key) when is_map(m) do
    v = Data.get_atom_key(m, key)
    if Data.truthy?(v), do: v, else: get(m, key)
  end

  def field(_m, _key), do: nil

  def items(xs) when is_list(xs), do: xs
  def items(_), do: []

  def bytes(raw) when is_binary(raw), do: raw
  def bytes(_), do: <<>>

  def nonempty?(v) when is_binary(v), do: v != ""
  def nonempty?(_), do: false

  def encode(v) do
    case Json.encode(v) do
      raw when is_binary(raw) -> raw
      nil -> Effect.fail(:badarg)
    end
  end

  def decode(raw) when is_binary(raw) do
    case Json.decode(raw) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  def decode(_), do: nil

  def put_field(m, key, v) when is_map(m) do
    atom_key = Data.to_existing_atom!(key)
    target = if Map.has_key?(m, atom_key) or not Map.has_key?(m, key), do: atom_key, else: key
    Map.put(m, target, v)
  end

  def put_field(m, _key, _v), do: m

  def drop_field(m, key) when is_map(m) do
    m |> Data.delete_atom_key(key) |> Map.delete(key)
  end

  def drop_field(m, _key), do: m

  def device_image?(block) do
    ref = get(block, "file_ref")

    get(block, "type") == "image" and
      nonempty?(get(ref, "device_id")) and
      nonempty?(get(ref, "environment_id")) and
      get(ref, "environment_id") != "vfs" and
      nonempty?(get(ref, "path"))
  end

  def path(block) do
    direct_path = get(block, "path")
    ref = get(block, "file_ref")

    cond do
      is_binary(direct_path) ->
        direct_path

      get(ref, "environment_id") == "vfs" or device_image?(block) ->
        get(ref, "path")

      true ->
        nil
    end
  end

  def ref_key(block) do
    type = get(block, "type")
    p = path(block)

    if type in ["image", "file"] and nonempty?(p) do
      if device_image?(block) do
        ref = get(block, "file_ref")
        {type, p, get(ref, "device_id"), get(ref, "environment_id")}
      else
        {type, p}
      end
    else
      nil
    end
  end

  def native_ref?(block) do
    if get(block, "type") == "image" do
      get(get(block, "file_ref"), "environment_id") == "vfs" or device_image?(block)
    else
      get(block, "type") == "file" and is_binary(path(block))
    end
  end

  def direct(content) do
    raw = bytes(content)

    case raw do
      <<?[, _::binary>> ->
        case decode(raw) do
          blocks when is_list(blocks) -> blocks
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def canonical(content) do
    with record when is_map(record) <- decode(content),
         result <- get(record, "result"),
         id <- get(record, "tool_call_id"),
         name <- get(record, "tool_name"),
         true <- nonempty?(id) and nonempty?(name),
         true <- get(record, "status") == "completed",
         true <- is_map(result) and get(result, "id") == id and get(result, "name") == name,
         true <- get(result, "status") == "completed",
         false <- Map.has_key?(record, "result_page"),
         true <- get(record, "error") in [nil, false],
         true <- get(result, "error") in [nil, false],
         blocks when is_list(blocks) <- direct(get(result, "content")) do
      {blocks, name}
    else
      _ -> nil
    end
  end

  def mcp_image?(block) do
    ref = get(block, "file_ref")
    raw_path = get(ref, "path")
    p = if is_binary(raw_path) and String.valid?(raw_path), do: raw_path, else: ""

    get(block, "type") == "image" and
      get(ref, "environment_id") == "vfs" and
      String.starts_with?(p, "/artifacts/mcp-") and
      not String.contains?(binary_part(p, 15, byte_size(p) - 15), "/")
  end

  def tool_source(name, blocks) do
    name_str = if is_binary(name) and String.valid?(name), do: name, else: ""

    cond do
      name in ["im_api.feishu.fetch_message_resource", "im_api.slack.fetch_file"] ->
        :provider_attachment

      name == "env.computer_use" and blocks != [] and Enum.all?(blocks, &device_image?/1) ->
        :image_read

      name in ["fs.read_file", "device.lan_request"] and
          Enum.all?(blocks, &(get(&1, "type") == "image")) ->
        :image_read

      String.starts_with?(name_str, "mcp.") and blocks != [] and
          Enum.all?(blocks, &mcp_image?/1) ->
        :image_read

      true ->
        nil
    end
  end

  def completion_notice(id, name) do
    notice =
      encode(%{
        "type" => "tool_call_completed",
        "tool_call_id" => id,
        "tool_name" => name,
        "status" => "completed",
        "note" => "tool call completed after returning early; its result is attached below"
      })

    %{"type" => "text", "text" => notice}
  end

  def runtime_source(m) do
    id = field(m, "source_tool_call_id")
    seq = field(m, "result_seq")

    if field(m, "role") != "runtime" or field(m, "type") != "tool_call_completed" or
         not nonempty?(id) or not is_integer(seq) or seq <= 0 do
      nil
    else
      case Effect.observe({:request_result, seq}) do
        {:ok, record} ->
          result = get(record, "result")
          name = get(record, "tool_name")

          if not is_map(record) or get(record, "seq") != seq or
               get(record, "tool_call_id") != id or get(record, "status") != "completed" or
               get(record, "error") === true or not is_map(result) or get(result, "id") != id or
               not nonempty?(name) or get(result, "name") != name or
               get(result, "status") != "completed" or get(result, "error") === true do
            nil
          else
            resolved =
              if name == "tool_call.get_result" do
                canonical(get(result, "content"))
              else
                case direct(get(result, "content")) do
                  nil -> nil
                  blocks -> {blocks, name}
                end
              end

            case resolved do
              nil -> nil
              {blocks, inner_name} -> {[completion_notice(id, name) | blocks], inner_name}
            end
          end

        _ ->
          nil
      end
    end
  end

  def structured_block?(block) do
    type = get(block, "type")

    (type == "dynamic_ui" and (nonempty?(get(block, "ui_ref")) or nonempty?(get(block, "path")))) or
      (type == "conversation_ref" and nonempty?(get(block, "conversation_id")))
  end

  def conversation_prefix(raw) when byte_size(raw) < 16, do: <<>>

  def conversation_prefix(<<"[conversation ", rest::binary>> = raw) do
    scan_conversation_prefix(rest, 14, raw)
  end

  def conversation_prefix(_raw), do: <<>>

  defp scan_conversation_prefix(<<?], ?\s, _::binary>>, index, raw),
    do: binary_part(raw, 0, index + 2)

  defp scan_conversation_prefix(<<?], _::binary>>, _index, _raw), do: <<>>
  defp scan_conversation_prefix(<<?\n, _::binary>>, _index, _raw), do: <<>>

  defp scan_conversation_prefix(<<_, rest::binary>>, index, raw),
    do: scan_conversation_prefix(rest, index + 1, raw)

  defp scan_conversation_prefix(<<>>, _index, _raw), do: <<>>

  def user_prefix(raw) do
    conv = conversation_prefix(raw)
    size = byte_size(conv)
    {conv, binary_part(raw, size, byte_size(raw) - size)}
  end

  def prepend_prefix(<<>>, blocks), do: blocks
  def prepend_prefix(_prefix_bytes, []), do: []

  def prepend_prefix(prefix_bytes, [first | rest] = blocks) do
    if get(first, "type") in ["text", "input_text", "output_text"] and
         is_binary(get(first, "text")) do
      [Map.put(first, "text", prefix_bytes <> bytes(get(first, "text"))) | rest]
    else
      size = byte_size(prefix_bytes)

      trimmed =
        if :binary.at(prefix_bytes, size - 1) == ?\n do
          binary_part(prefix_bytes, 0, size - 1)
        else
          prefix_bytes
        end

      [%{"type" => "text", "text" => trimmed} | blocks]
    end
  end

  def trusted_internal_agent_origin?(m) do
    origin = field(m, "trusted_origin")

    is_map(origin) and
      field(origin, "provider") == "internal" and
      field(origin, "source_actor_type") == "agent"
  end

  def source(m) do
    content = field(m, "content")

    if not is_map(m) or not is_binary(content) do
      :error
    else
      role = field(m, "role")
      name = if role == "tool", do: Data.string_chars!(field(m, "tool_name")), else: nil

      {user_pfx, user_body} =
        if role == "user", do: user_prefix(bytes(content)), else: {<<>>, bytes(content)}

      direct_input = if role == "user", do: user_body, else: content

      {src, blocks, prefix_bytes} =
        case direct(direct_input) do
          direct_blocks when is_list(direct_blocks) ->
            cond do
              role == "user" ->
                refs = items(field(m, "trusted_attachment_refs"))
                native = Enum.filter(direct_blocks, &native_ref?/1)

                user_src =
                  cond do
                    refs != [] and
                        Enum.all?(native, fn v ->
                          rk = ref_key(v)
                          rk != nil and Enum.any?(refs, &(ref_key(&1) == rk))
                        end) ->
                      :user_attachment

                    native == [] and trusted_internal_agent_origin?(m) and
                        Enum.any?(direct_blocks, &structured_block?/1) ->
                      :user_attachment

                    true ->
                      nil
                  end

                {user_src, direct_blocks, user_pfx}

              role == "tool" ->
                {tool_source(name, Enum.filter(direct_blocks, &native_ref?/1)), direct_blocks,
                 <<>>}

              role == "runtime" and field(m, "native_content_trusted") === true ->
                {:provider_attachment, direct_blocks, <<>>}

              true ->
                {nil, direct_blocks, <<>>}
            end

          nil ->
            cond do
              role == "tool" and name == "tool_call.get_result" ->
                case canonical(content) do
                  {resolved, inner_name} ->
                    {tool_source(inner_name, Enum.filter(resolved, &native_ref?/1)), resolved,
                     <<>>}

                  nil ->
                    {nil, [], <<>>}
                end

              true ->
                case runtime_source(m) do
                  {resolved, inner_name} ->
                    {tool_source(inner_name, Enum.filter(resolved, &native_ref?/1)), resolved,
                     <<>>}

                  nil ->
                    {nil, [], <<>>}
                end
            end
        end

      user_structured = src === :user_attachment and Enum.any?(blocks, &structured_block?/1)

      safe =
        Enum.all?(blocks, fn block ->
          (get(block, "type") in ["text", "input_text", "output_text"] and
             is_map(block) and Map.has_key?(block, "text")) or
            ref_key(block) != nil or
            (src === :user_attachment and structured_block?(block))
        end)

      if src === nil or (not Enum.any?(blocks, &native_ref?/1) and not user_structured) or
           not safe do
        :error
      else
        final_blocks =
          if byte_size(prefix_bytes) > 0, do: prepend_prefix(prefix_bytes, blocks), else: blocks

        {:ok, final_blocks, src}
      end
    end
  end

  def announced(block) do
    if get(block, "type") == "image", do: put_field(block, "type", "file"), else: block
  end

  def read_batch([]), do: []

  def read_batch(requests) do
    values = Data.as_list(Effect.observe({:request_batch, requests}))

    if length(values) != length(requests) do
      Effect.fail(:schema, ["attachment batch result count mismatch"])
    else
      values
    end
  end

  def sources(messages, prefetched) do
    lookup = fn request ->
      case Enum.find(prefetched, fn {req, _ans} -> req == request end) do
        {_req, ans} -> {:ok, ans}
        nil -> :none
      end
    end

    pending = Enum.map(messages, fn message -> Effect.run_raw([], fn -> source(message) end) end)

    requests =
      Enum.flat_map(pending, fn
        {:observe, request, _rem} ->
          case lookup.(request) do
            {:ok, _} -> []
            :none -> [request]
          end

        _ ->
          []
      end)

    answers = read_batch(requests)

    {values, _rest} =
      Enum.reduce(Enum.zip(messages, pending), {[], answers}, fn {message, result},
                                                                 {acc, ans_list} ->
        case result do
          {:ok, value, _rem} ->
            {[value | acc], ans_list}

          {:raised, reason} ->
            throw({:raised, reason})

          {:observe, request, _rem} ->
            {answer, next_ans} =
              case lookup.(request) do
                {:ok, found} -> {found, ans_list}
                :none -> {hd(ans_list), tl(ans_list)}
              end

            case Effect.run_raw([{:ok, answer}], fn -> source(message) end) do
              {:ok, value, _rem} -> {[value | acc], next_ans}
              {:raised, reason} -> throw({:raised, reason})
              {:observe, req, rem} -> throw({:observe, req, rem})
            end
        end
      end)

    Enum.reverse(values)
  end

  def candidate?(enabled, watermark, message) do
    id = field(message, "id")

    enabled and field(message, "role") in ["user", "tool", "runtime"] and
      (not is_integer(watermark) or (is_integer(id) and id > watermark))
  end

  def acknowledged?(enabled, watermark, message) do
    id = field(message, "id")

    enabled and field(message, "role") == "assistant" and is_integer(watermark) and
      is_integer(id) and id <= watermark
  end

  def prefetch(messages, watermark) do
    requests =
      messages
      |> Enum.flat_map(fn message ->
        if not candidate?(true, watermark, message) do
          []
        else
          case Effect.run_raw([], fn -> source(message) end) do
            {:observe, request, _rem} -> [request]
            _ -> []
          end
        end
      end)
      |> Enum.uniq()

    Enum.zip(requests, read_batch(requests))
  end

  def inline(messages, watermark, enabled \\ true, prefetched \\ []) do
    candidates =
      Enum.map(messages, fn message ->
        if candidate?(enabled, watermark, message), do: message, else: nil
      end)

    srcs = sources(candidates, prefetched)

    block_lists =
      Enum.map(srcs, fn
        {:ok, blocks, :user_attachment} -> Enum.map(blocks, &announced/1)
        {:ok, blocks, _} -> blocks
        _ -> []
      end)

    requests =
      block_lists
      |> List.flatten()
      |> Enum.flat_map(fn block ->
        if native_ref?(block), do: [{:request_image, block}], else: []
      end)

    answers = read_batch(requests)

    {projected_messages, _rest} =
      messages
      |> Enum.zip(srcs)
      |> Enum.zip(block_lists)
      |> Enum.reduce({[], answers}, fn {{message, src}, blocks}, {acc, ans_list} ->
        {projected, next_ans} =
          case src do
            {:ok, _, _} ->
              {resolved, rest_ans} =
                Enum.reduce(blocks, {[], ans_list}, fn block, {res_acc, cur_ans} ->
                  if native_ref?(block) do
                    values = Data.as_list(hd(cur_ans))
                    {Enum.reverse(values) ++ res_acc, tl(cur_ans)}
                  else
                    {[block | res_acc], cur_ans}
                  end
                end)

              proj = put_field(message, "content", encode(Enum.reverse(resolved)))

              trusted_key =
                if is_map(message) and Map.has_key?(message, :role),
                  do: :native_content_trusted,
                  else: "native_content_trusted"

              proj = Map.put(proj, trusted_key, true)

              proj =
                if field(message, "role") == "runtime",
                  do: put_field(proj, "role", "user"),
                  else: proj

              {proj, rest_ans}

            _ ->
              {message, ans_list}
          end

        projected =
          if field(message, "role") in ["user", "tool", "runtime"],
            do: drop_field(projected, "result_seq"),
            else: projected

        projected =
          if acknowledged?(enabled, watermark, message),
            do: put_field(projected, "acknowledged", true),
            else: projected

        {[projected | acc], next_ans}
      end)

    Enum.reverse(projected_messages)
  end
end
