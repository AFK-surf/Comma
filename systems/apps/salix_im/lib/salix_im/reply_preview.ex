defmodule SalixIM.ReplyPreview do
  @moduledoc """
  Attaches bounded read-time `reply_preview` excerpts onto transcript Messages
  whose reply target (`thread_root_message_id`, or `reply_to_message_id`) is not
  present in the returned slice.

  When every reply target is already loaded in the slice, this performs zero
  database queries and adds no wire bytes. Missing targets are hydrated in a
  single batched `ConversationPGStore.messages_by_ids/2` read (covering both hot
  and archived Messages), projected through `SalixIM.PlatformMessage`, and
  filtered to exclude hidden system or context Messages.
  """

  alias SalixIM.{ConversationPGStore, PlatformMessage}
  alias SalixStore.Ids

  @max_missing_targets 32
  @max_text_graphemes 180
  @max_clean_input_graphemes 2_000
  @max_attachment_name_graphemes 120

  @hidden_system_message_types MapSet.new([
                                 "task_status_pending",
                                 "task_worker_nudge",
                                 "task_worker_stopped",
                                 "task_cancelled",
                                 "task_manual_status",
                                 "child_task_report",
                                 "station_task_watch",
                                 "task_worker_watch"
                               ])

  @hidden_app_event_types MapSet.new([
                            "provider.output",
                            "provider.status",
                            "message.redelivery"
                          ])

  @protocol_marker "[[comma-protocol]]"
  @context_marker "[[comma-context]]"
  @attached_only_text "I've attached some files:"
  @quoted_header "Quoted from this conversation:"

  # An open fence hides the text to the end, as the clients do.
  @private_fence_regex ~r/```comma:[\s\S]*?(?:```|\z)/
  @user_reminder_regex ~r/<user-reminder>[\s\S]*?<\/user-reminder>/
  @salix_command_regex ~r/^<salix-command>([\s\S]*?)<\/salix-command>$/
  @screen_md_link_regex ~r/\[[^\]]*\]\(comma:screen\/[^)\s]+\)/
  @screen_bare_link_regex ~r/comma:screen\/[^\s)]+/
  @model_mention_regex ~r/\[([^\]\n]{1,200})\]\(comma:model\/[A-Za-z0-9][A-Za-z0-9._:\/@+-]{0,255}?(?:\?effort=[a-z_]{1,32})?\)/
  @fenced_code_regex ~r/```[^\n]*\n?([\s\S]*?)```/
  @inline_code_regex ~r/`([^`\n]+)`/
  @attached_files_regex ~r/(?:^|\n\n)Attached (?:files in your workspace|local files on the sender's computer):\n([\s\S]*)$/
  @italic_star_regex ~r/(^|[^\w*])\*([^\s*](?:[^*\n]*?[^\s*])?)\*(?=[^\w*]|$)/
  @attached_file_line_regex ~r/^-\s+(.+?)(?:\s+\((?:workspace file|local file):.*\))?$/
  @attached_text_header_regex ~r/^Attached text(?: from .+)?:$/

  @spec attach([map()], map(), keyword()) :: [map()]
  def attach(messages, conversation, opts \\ [])

  def attach([], _conversation, _opts), do: []

  def attach(messages, conversation, opts) when is_list(messages) and is_map(conversation) do
    if Keyword.get(opts, :reply_previews, false) == true do
      do_attach(messages, conversation)
    else
      messages
    end
  end

  def attach(messages, _conversation, _opts), do: messages

  @doc false
  @spec build_preview(map(), String.t() | nil) :: map() | nil
  def build_preview(%{} = target, conversation_kind \\ nil) do
    if hidden_message?(target) do
      nil
    else
      platform = target["platform_message"]

      blocks =
        if is_map(platform) and is_list(platform["content"]) do
          platform["content"]
        else
          List.wrap(target["content"])
        end

      actor_type = target["actor_type"] || "agent"

      role =
        cond do
          is_map(platform) and platform["role"] in ["user", "assistant"] -> platform["role"]
          actor_type == "user" -> "user"
          true -> "assistant"
        end

      actor_role =
        if conversation_kind == "agent_task" and actor_type == "agent" do
          if target["role_label"] == "delegator", do: "router", else: "worker"
        end

      {text, attachment_name, has_attachment?} = extract_excerpt(blocks, role == "user")

      if text == "" and not has_attachment? and is_nil(attachment_name) do
        nil
      else
        %{
          "message_id" => target["message_id"],
          "role" => role,
          "actor_type" => actor_type,
          "text" => text
        }
        |> put_optional("actor_role", actor_role)
        |> put_optional("user_id", non_empty(target["user_id"]))
        |> put_optional("author_name", preview_author_name(target))
        |> put_optional(
          "attachment_name",
          if(text == "", do: truncate(attachment_name, @max_attachment_name_graphemes))
        )
      end
    end
  end

  defp preview_author_name(%{} = target) do
    non_empty(get_in(target, ["metadata", "author_name"])) ||
      non_empty(target["user_name"])
  end

  defp do_attach(messages, conversation) do
    group_id = conversation["agent_group_id"]
    conversation_id = conversation["conversation_id"]
    conversation_kind = conversation["kind"]

    if is_binary(group_id) and is_binary(conversation_id) do
      loaded_ids = MapSet.new(messages, & &1["message_id"])

      missing_ids =
        messages
        |> Enum.reverse()
        |> Enum.map(&target_message_id/1)
        |> Enum.filter(fn id ->
          is_binary(id) and Ids.valid_message_id?(id) and not MapSet.member?(loaded_ids, id)
        end)
        |> Enum.uniq()
        |> Enum.take(@max_missing_targets)

      if missing_ids == [] do
        messages
      else
        scope = ConversationPGStore.new(group_id, conversation_id)

        case ConversationPGStore.messages_by_ids(scope, missing_ids) do
          {:ok, fetched} when is_list(fetched) and fetched != [] ->
            previews_by_id =
              group_id
              |> PlatformMessage.project_all(fetched)
              |> Enum.reduce(%{}, fn target, acc ->
                case build_preview(target, conversation_kind) do
                  %{"message_id" => id} = preview -> Map.put(acc, id, preview)
                  nil -> acc
                end
              end)

            if map_size(previews_by_id) == 0 do
              messages
            else
              Enum.map(messages, &attach_if_matched(&1, previews_by_id))
            end

          _other ->
            messages
        end
      end
    else
      messages
    end
  end

  defp attach_if_matched(message, previews_by_id) do
    case target_message_id(message) do
      target_id when is_binary(target_id) ->
        case Map.get(previews_by_id, target_id) do
          %{} = preview -> Map.put(message, "reply_preview", preview)
          nil -> message
        end

      nil ->
        message
    end
  end

  defp target_message_id(%{"message_id" => message_id} = message) when is_binary(message_id) do
    if hidden_message?(message) do
      nil
    else
      case non_empty(message["thread_root_message_id"]) do
        id when is_binary(id) and id != message_id ->
          id

        _other ->
          case non_empty(message["reply_to_message_id"]) do
            id when is_binary(id) and id != message_id -> id
            _other -> nil
          end
      end
    end
  end

  defp target_message_id(_message), do: nil

  @doc false
  def bookkeeping_app_event?(
        %{
          "actor_type" => "system",
          "kind" => "app_event",
          "metadata" => %{"event_type" => event_type}
        } = message
      )
      when is_binary(event_type) do
    not is_map(message["platform_message"]) and
      MapSet.member?(@hidden_app_event_types, event_type)
  end

  def bookkeeping_app_event?(_message), do: false

  defp hidden_message?(%{"platform_message" => %{} = _platform}), do: false

  defp hidden_message?(%{} = message) do
    metadata = message["metadata"] || %{}
    actor_type = message["actor_type"]
    message_type = metadata["message_type"]
    event_type = metadata["event_type"]
    blocks = List.wrap(message["content"])

    cond do
      is_map(metadata["station_task_question"]) ->
        true

      actor_type == "system" and is_map(message["agent_input"]) ->
        true

      actor_type == "system" and is_binary(message_type) and
          MapSet.member?(@hidden_system_message_types, message_type) ->
        true

      actor_type == "system" and message["kind"] == "app_event" and
          hidden_app_event?(event_type) ->
        true

      blocks != [] and Enum.all?(blocks, &(is_map(&1) and &1["type"] == "milestone")) ->
        true

      raw_text_starts_with_context?(blocks) ->
        true

      true ->
        false
    end
  end

  defp hidden_app_event?(event_type) when is_binary(event_type) do
    MapSet.member?(@hidden_app_event_types, event_type) or
      String.starts_with?(event_type, "mail.") or
      String.starts_with?(event_type, "collaboration.") or
      String.starts_with?(event_type, "device_setup_offer")
  end

  defp hidden_app_event?(_event_type), do: false

  defp raw_text_starts_with_context?(blocks) do
    blocks
    |> Enum.filter(&(is_map(&1) and is_binary(&1["text"])))
    |> Enum.map_join("\n", & &1["text"])
    |> String.trim_leading()
    |> String.starts_with?(@context_marker)
  end

  defp extract_excerpt(blocks, is_user?) do
    has_question? = Enum.any?(blocks, &(is_map(&1) and &1["type"] == "question"))

    {segments, first_file, has_attachment?} =
      Enum.reduce(blocks, {[], nil, false}, fn block, {segs, file_name, attached?} ->
        case block do
          %{"type" => "text", "fallback_for" => "question"} when has_question? ->
            {segs, file_name, attached?}

          %{"type" => "text", "text" => text} when is_binary(text) ->
            {cleaned, manifest_file} = clean_text_block(text, is_user?)
            next_file = file_name || manifest_file
            next_attached? = attached? or not is_nil(manifest_file)
            next_segs = if cleaned == "", do: segs, else: [cleaned | segs]
            {next_segs, next_file, next_attached?}

          %{"type" => "question", "prompt" => prompt} when is_binary(prompt) ->
            cleaned = clean_prose(prompt)
            next_segs = if cleaned == "", do: segs, else: [cleaned | segs]
            {next_segs, file_name, attached?}

          %{"type" => "dynamic_ui"} ->
            label = non_empty(block["summary"]) || non_empty(block["title"]) || ""
            cleaned = clean_prose(label)
            next_segs = if cleaned == "", do: segs, else: [cleaned | segs]
            {next_segs, file_name, attached?}

          %{"type" => "conversation_ref"} ->
            label = non_empty(block["title"]) || ""
            cleaned = clean_prose(label)
            next_segs = if cleaned == "", do: segs, else: [cleaned | segs]
            {next_segs, file_name, attached?}

          %{"type" => type} when type in ["file", "image"] ->
            candidate = non_empty(block["file_name"]) || non_empty(block["title"])
            {segs, file_name || candidate, true}

          _other ->
            {segs, file_name, attached?}
        end
      end)

    text =
      segments
      |> Enum.reverse()
      |> Enum.join(" ")
      |> collapse_whitespace()
      |> truncate(@max_text_graphemes)

    {text || "", first_file, has_attachment?}
  end

  defp clean_text_block(raw, is_user?) do
    stripped = strip_protocol_markers(raw)

    if is_user? do
      {body_without_files, manifest_file} = strip_attached_files_tail(stripped)
      trimmed = String.trim(body_without_files)

      cleaned =
        cond do
          trimmed == "" ->
            ""

          trimmed == @attached_only_text and not is_nil(manifest_file) ->
            ""

          match = Regex.run(@salix_command_regex, trimmed) ->
            "/" <> String.trim(Enum.at(match, 1, ""))

          true ->
            trimmed
            |> extract_user_display_text()
            |> clean_prose()
        end

      {cleaned, manifest_file}
    else
      {clean_prose(stripped), nil}
    end
  end

  defp strip_protocol_markers(text) do
    prefix =
      case String.split(text, @protocol_marker, parts: 2) do
        [head | _rest] -> head
        [] -> ""
      end

    prefix
    |> then(&Regex.replace(@private_fence_regex, &1, ""))
    |> then(&Regex.replace(@user_reminder_regex, &1, ""))
  end

  defp strip_attached_files_tail(text) do
    case Regex.run(@attached_files_regex, text, return: :index) do
      [{match_start, _match_len}, {list_start, list_len}] ->
        body = binary_part(text, 0, match_start)
        list_block = binary_part(text, list_start, list_len)
        first_file = first_manifest_file(list_block)
        {body, first_file}

      _other ->
        {text, nil}
    end
  end

  defp first_manifest_file(list_block) do
    list_block
    |> String.split(~r/\r?\n/)
    |> Enum.find_value(fn line ->
      case Regex.run(@attached_file_line_regex, String.trim(line)) do
        [_full, name] -> non_empty(name)
        _other -> nil
      end
    end)
  end

  defp extract_user_display_text(text) do
    blocks = String.split(text, ~r/\r?\n\r?\n/)
    {quotes, body_blocks} = split_quoted_prefix_blocks(blocks, [])
    body = body_blocks |> Enum.join("\n\n") |> String.trim()

    if body != "" do
      body
    else
      quotes
      |> Enum.reverse()
      |> Enum.join(" ")
    end
  end

  defp split_quoted_prefix_blocks([block | rest], acc) do
    lines = String.split(String.trim(block), ~r/\r?\n/)

    case lines do
      [@quoted_header | quote_lines] when quote_lines != [] ->
        unquoted = Enum.map_join(quote_lines, " ", &Regex.replace(~r/^>\s?/, &1, ""))
        split_quoted_prefix_blocks(rest, [unquoted | acc])

      [header | attached_lines] when attached_lines != [] ->
        if Regex.match?(@attached_text_header_regex, header) do
          unquoted = Enum.map_join(attached_lines, " ", &Regex.replace(~r/^>\s?/, &1, ""))
          split_quoted_prefix_blocks(rest, [unquoted | acc])
        else
          {acc, [block | rest]}
        end

      _other ->
        {acc, [block | rest]}
    end
  end

  defp split_quoted_prefix_blocks([], acc), do: {acc, []}

  defp clean_prose(text) when is_binary(text) do
    text
    |> String.slice(0, @max_clean_input_graphemes)
    |> then(&Regex.replace(@screen_md_link_regex, &1, ""))
    |> then(&Regex.replace(@screen_bare_link_regex, &1, ""))
    |> then(&Regex.replace(@model_mention_regex, &1, "@\\1"))
    |> strip_markdown_framing()
    |> collapse_whitespace()
  end

  defp strip_markdown_framing(text) do
    text =
      text
      |> then(&Regex.replace(@fenced_code_regex, &1, " \\1 "))
      |> then(&Regex.replace(@inline_code_regex, &1, "\\1"))

    text
    |> String.split(~r/\r?\n/)
    |> Enum.map_join(" ", fn line ->
      if Regex.match?(~r/^\s*([-*_])(?:\s*\1){2,}\s*$/, line) do
        ""
      else
        line
        |> then(&Regex.replace(~r/^\s*(?:>\s*)+/, &1, ""))
        |> then(&Regex.replace(~r/^\s*\#{1,6}\s+/, &1, ""))
        |> then(&Regex.replace(~r/^\s*[-*+]\s+\[[ xX]\]\s+/, &1, ""))
        |> then(&Regex.replace(~r/^\s*[-*+]\s+/, &1, ""))
      end
    end)
    |> then(&Regex.replace(~r/!\[([^\]]*)\]\([^)\n]+\)/, &1, "\\1"))
    |> then(&Regex.replace(~r/\[([^\]]+)\]\([^)\n]+\)/, &1, "\\1"))
    |> then(&Regex.replace(~r/\*\*([^*\n]+?)\*\*/, &1, "\\1"))
    |> then(&Regex.replace(~r/(^|[^\w])__([^_\n]+?)__(?=[^\w]|$)/, &1, "\\1\\2"))
    |> then(&Regex.replace(~r/~~([^~\n]+?)~~/, &1, "\\1"))
    |> then(&Regex.replace(@italic_star_regex, &1, "\\1\\2"))
    |> then(&Regex.replace(~r/(^|[^\w])_([^\s_](?:[^_\n]*?[^\s_])?)_(?=[^\w]|$)/, &1, "\\1\\2"))
    |> then(&Regex.replace(~r/\\([\\`*_{}\[\]()#+\-.!~|>])/, &1, "\\1"))
  end

  defp collapse_whitespace(text) do
    text
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp truncate(nil, _limit), do: nil

  defp truncate(text, limit) when is_binary(text) do
    trimmed = String.trim(text)
    if trimmed == "", do: nil, else: String.slice(trimmed, 0, limit)
  end

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, _key, ""), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  defp non_empty(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty(_value), do: nil
end
