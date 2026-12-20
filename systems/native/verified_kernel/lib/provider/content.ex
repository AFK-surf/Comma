defmodule SalixVerifiedKernel.Provider.Content do
  @moduledoc false
  import SalixVerifiedKernel.Provider.Common

  @runtime_fields [
    "runtime_message_id",
    "type",
    "source_tool_call_id",
    "wait_id",
    "reason",
    "timeout_seconds",
    "deadline_ms",
    "elapsed_ms",
    "overdue_ms",
    "source",
    "tool_call_id",
    "tool_call_ids",
    "failed_tool_calls",
    "pending_external_callback_tool_calls",
    "failed_llm_call",
    "summary",
    "content",
    "source_refs"
  ]

  @json_fields [
    "tool_call_ids",
    "failed_tool_calls",
    "pending_external_callback_tool_calls",
    "failed_llm_call",
    "source_refs"
  ]

  @untrusted_types [
    "tool_call_completed",
    "tool_call_failed",
    "tool_call_handoff",
    "project_knowledge"
  ]

  def runtime_body(m) do
    if field(m, "content_kind") == "model_context" or
         member(field(m, "type"), @untrusted_types) or
         field(m, "summary") == nil or field(m, "summary") == "" do
      field(m, "content")
    else
      nil
    end
  end

  def runtime_text(m) do
    header = [
      "This is system-generated runtime state for the current Salix session.",
      "It is not a user request."
    ]

    lines =
      Enum.reduce(@runtime_fields, Enum.reverse(header), fn key, acc ->
        v = if key == "content", do: runtime_body(m), else: field(m, key)

        present? =
          if key in @json_fields,
            do: v != nil and v != %{} and v != [],
            else: v != nil and v != ""

        if present? do
          text = if key in @json_fields, do: encode(v), else: str(v)
          [cat([key, ": ", text]) | acc]
        else
          acc
        end
      end)
      |> Enum.reverse()

    cat(["<runtime-message>\n", join(lines, "\n"), "\n</runtime-message>"])
  end

  def system_text(m) do
    role = field(m, "role")

    if role == "runtime" or role == :runtime do
      runtime_text(m)
    else
      trimmed(coalesce([field(m, "content"), ""]))
    end
  end

  def input_time(m, content, text_type \\ "text") do
    time = field(m, "input_time")

    if not is_map(time) or time == %{} do
      content
    else
      text = cat(["Message time context (source metadata, not user text): ", encode(time)])

      if is_list(content) do
        [%{"type" => text_type, "text" => text} | content]
      else
        cat([text, "\n\n", content])
      end
    end
  end

  def image_url(block) do
    url = get(block, "image_url")

    cond do
      nonempty(get(url, "url")) ->
        get(url, "url")

      nonempty(url) ->
        url

      true ->
        fallback = get(block, "url")
        if is_binary(fallback) and not missing(fallback), do: fallback, else: nil
    end
  end

  def known_block?(anthropic?, block) do
    type = get(block, "type")

    cond do
      member(type, ["text", "input_text", "output_text"]) ->
        is_map(block) and Map.has_key?(block, "text")

      member(type, ["file", "input_file"]) ->
        true

      type == "dynamic_ui" and (nonempty(get(block, "ui_ref")) or nonempty(get(block, "path"))) ->
        true

      type == "conversation_ref" and nonempty(get(block, "conversation_id")) ->
        true

      anthropic? and type == "image" and is_map(get(block, "source")) ->
        get(block, "source") != %{}

      true ->
        member(type, ["image", "image_url", "input_image"]) and image_url(block) != nil
    end
  end

  def native_blocks(anthropic?, <<"[", _::binary>> = content) do
    case decode(content) do
      blocks when is_list(blocks) and blocks != [] ->
        if Enum.all?(blocks, &known_block?(anthropic?, &1)), do: blocks, else: nil

      _ ->
        nil
    end
  end

  def native_blocks(_anthropic?, _content), do: nil

  def file_text(block) do
    path =
      coalesce([
        get(block, "path"),
        get(get(block, "file_ref"), "path"),
        get(block, "filename"),
        "attachment"
      ])

    basename =
      bytes(path)
      |> String.split("/")
      |> Enum.reject(&(&1 == ""))
      |> List.last("")

    name =
      coalesce([get(block, "file_name"), get(block, "filename"), get(block, "title"), basename])

    cat([
      "[Attached file is available in the agent workspace, not in this request: ",
      name,
      " (VFS path: ",
      path,
      "). Read it with fs.read_file, or stage it on a connected runner with env.copy and convert it with env.exec, before describing it.]"
    ])
  end

  def dynamic_ui_text(block) do
    cat([
      "[Attached dynamic_ui block (preserve as a structured content block in im_api.internal.send_message): ",
      encode(block),
      "]"
    ])
  end

  def conversation_ref_text(block) do
    cat(["[Inline Task reference: ", encode(block), "]"])
  end

  def block(protocol, value) do
    type = get(value, "type")
    text_type = if protocol == "responses", do: "input_text", else: "text"

    cond do
      member(type, ["text", "input_text", "output_text"]) ->
        [%{"type" => text_type, "text" => str(get(value, "text"))}]

      member(type, ["file", "input_file"]) ->
        [%{"type" => text_type, "text" => file_text(value)}]

      type == "dynamic_ui" ->
        [%{"type" => text_type, "text" => dynamic_ui_text(value)}]

      type == "conversation_ref" ->
        [%{"type" => text_type, "text" => conversation_ref_text(value)}]

      not member(type, ["image", "image_url", "input_image"]) ->
        []

      protocol == "anthropic" and type == "image" and is_map(get(value, "source")) ->
        [%{"type" => "image", "source" => get(value, "source")}]

      true ->
        case image_url(value) do
          nil ->
            []

          url when protocol == "responses" ->
            [%{"type" => "input_image", "image_url" => url}]

          url when protocol == "chat" ->
            [%{"type" => "image_url", "image_url" => %{"url" => url}}]

          url ->
            text = bytes(url)

            source =
              if String.starts_with?(text, "data:") do
                parts = String.split(binary_part(text, 5, byte_size(text) - 5), ",")

                if length(parts) >= 2 do
                  [head | tail] = parts
                  media_type = head |> String.split(";") |> hd()

                  %{
                    "type" => "base64",
                    "media_type" => media_type,
                    "data" => Enum.join(tail, ",")
                  }
                else
                  %{"type" => "url", "url" => url}
                end
              else
                %{"type" => "url", "url" => url}
              end

            [%{"type" => "image", "source" => source}]
        end
    end
  end

  def convert(protocol, m) do
    content = str(coalesce([field(m, "content"), ""]))

    if field(m, "native_content_trusted") != true do
      content
    else
      case native_blocks(protocol == "anthropic", content) do
        nil ->
          content

        blocks ->
          converted = Enum.flat_map(blocks, &block(protocol, &1))

          if protocol == "chat" and not Enum.any?(converted, &(get(&1, "type") == "image_url")) do
            converted |> Enum.map(&get(&1, "text")) |> join("\n")
          else
            converted
          end
      end
    end
  end
end
