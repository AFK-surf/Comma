defmodule SalixIM.Provider.LarkSuite.Message do
  @moduledoc "Normalizes Feishu and Lark messages."

  @downloadable_types ~w(file audio media image post)

  # A compact message holds metadata of bounded size only, so a compact page
  # of at most this many messages always fits a Loop's 16 KiB reply.
  @compact_page_size 30
  @compact_page_keys ~w(messages has_more next_page_token source incomplete)
  # Room for the page inside a Loop's 16 KiB reply, its encoding again as a
  # string included.
  @max_compact_page_bytes 14_000

  @doc "The `compact` parameter of the Feishu and Lark history, thread and message reads."
  def compact_parameter,
    do:
      "Optional boolean, default false. true returns each message as metadata only: message_id, thread_id, chat_id, create_time, update_time, updated, deleted, message_type, sender {id, sender_type} and has_attachments, without text, links, mentions or resource_ref, and a page of at most #{@compact_page_size} messages. A message is changed when its (message_id, update_time, deleted) is new; read it without compact for its content. A page with source local_index has no update_time, updated or deleted: the index does not record edits or deletions."

  @doc """
  The `compact` choice of one read and its parameters: with `compact: true`
  the page size is at most #{@compact_page_size}. `compact` must be a boolean
  when present.
  """
  @spec compact_request(map()) :: {:ok, boolean(), map()} | {:error, String.t()}
  def compact_request(params) do
    case Map.pop(params, "compact") do
      {true, params} ->
        size =
          case params["page_size"] do
            size when is_integer(size) and size > 0 -> min(size, @compact_page_size)
            size when is_binary(size) -> parsed_page_size(size)
            _ -> @compact_page_size
          end

        {:ok, true, Map.put(params, "page_size", size)}

      {compact, params} when compact in [false, nil] ->
        {:ok, false, params}

      _other ->
        {:error, "compact must be a boolean"}
    end
  end

  defp parsed_page_size(size) do
    case Integer.parse(String.trim(size)) do
      {n, ""} when n > 0 -> min(n, @compact_page_size)
      _ -> @compact_page_size
    end
  end

  @doc """
  The compact form of a read's result: a page keeps its paging facts and each
  message's metadata; a single message read keeps that message's metadata.
  A page from the local index (`source: local_index`) leaves out the edit and
  deletion fields, which the index does not record, rather than claim them.
  """
  @spec compact_result({:ok, map()} | term()) :: {:ok, map()} | term()
  def compact_result({:ok, %{"messages" => messages} = page}) when is_list(messages) do
    compact =
      page
      |> Map.take(@compact_page_keys)
      |> Map.put("messages", Enum.map(messages, &compact(&1, page["source"])))

    # A page always reaches a Loop whole or not at all: a cut page would
    # lose its next_page_token. Only an unusually long token or ID gets here.
    if byte_size(Jason.encode!(compact)) > @max_compact_page_bytes,
      do: {:error, "compact page too large; retry with a smaller page_size"},
      else: {:ok, compact}
  end

  def compact_result({:ok, %{"message" => message}}) when is_map(message),
    do: {:ok, %{"message" => compact(message, nil)}}

  def compact_result(result), do: result

  defp compact(message, source) do
    fields = %{
      "message_id" => message["message_id"],
      "thread_id" => message["thread_id"],
      "chat_id" => message["chat_id"],
      "create_time" => message["create_time"],
      "message_type" => message["message_type"],
      "sender" => Map.take(message["sender"] || %{}, ["id", "sender_type"]),
      "has_attachments" => List.wrap(message["attachments"]) != []
    }

    if source == "local_index",
      do: fields,
      else: Map.merge(fields, Map.take(message, ["update_time", "updated", "deleted"]))
  end

  def normalize(message) when is_map(message) do
    content = decoded_content(message)
    mentions = normalize_mentions(message["mentions"])

    %{
      "message_id" => str(message["message_id"]),
      "root_id" => str(message["root_id"]),
      "parent_id" => str(message["parent_id"]),
      "thread_id" => str(message["thread_id"]),
      "chat_id" => str(message["chat_id"]),
      "message_type" => str(message["msg_type"] || message["message_type"]),
      "create_time" => str(message["create_time"]),
      "update_time" => if(message["updated"] == true, do: str(message["update_time"]), else: ""),
      "message_position" => message["message_position"],
      "thread_message_position" => message["thread_message_position"],
      "message_app_link" => str(message["message_app_link"]),
      "deleted" => message["deleted"] == true,
      "updated" => message["updated"] == true,
      "sender" => normalize_sender(message["sender"] || %{}),
      "mentions" => mentions,
      "text" => content |> content_text() |> resolve_mentions(mentions),
      "links" => content_links(content),
      "attachments" => content_attachments(message, content)
    }
  end

  def normalize(_message), do: %{}

  def text(message) when is_map(message), do: message |> decoded_content() |> content_text()
  def text(_message), do: ""

  @doc """
  A message's text without the mentions of the bot of `connect` (rich-text
  `at` nodes and mention keys), for a query only; every other mention key
  reads as `@name`. `""` when no visible text is left.
  """
  def mention_query(connect, message) when is_map(connect) and is_map(message) do
    bot = str(connect["bot_open_id"])

    names =
      for %{"key" => key} = mention <- List.wrap(message["mentions"]),
          is_binary(key) and key != "",
          into: %{} do
        cond do
          SalixIM.Provider.LarkSuite.Addressee.self_mention?(connect, mention) -> {key, ""}
          str(mention["name"]) == "" -> {key, key}
          true -> {key, "@" <> str(mention["name"])}
        end
      end

    own = [bot | for({key, ""} <- names, do: key)] -- [""]
    text = message |> decoded_content() |> drop_at_nodes(own) |> content_text()
    # A key is `@_user_<n>`: the whole number names it, so `@_user_1` never
    # reads into `@_user_10`.
    query = ~r/@_user_\d+/ |> Regex.replace(text, &Map.get(names, &1, &1)) |> String.trim()
    if SalixIM.Provider.Feishu.Message.visible_text?(query), do: query, else: ""
  end

  defp drop_at_nodes(%{"tag" => "at"} = node, own),
    do: if(str(node["user_id"]) in own, do: nil, else: node)

  defp drop_at_nodes(map, own) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, drop_at_nodes(value, own)} end)

  defp drop_at_nodes(list, own) when is_list(list),
    do: list |> Enum.map(&drop_at_nodes(&1, own)) |> Enum.reject(&is_nil/1)

  defp drop_at_nodes(value, _own), do: value

  def attachments(message) when is_map(message),
    do: content_attachments(message, decoded_content(message))

  def attachments(_message), do: []

  defp decoded_content(message) do
    body = if is_map(message["body"]), do: message["body"], else: %{}
    raw = body["content"] || message["content"]

    case raw do
      value when is_map(value) or is_list(value) ->
        value

      value when is_binary(value) ->
        case Jason.decode(value) do
          {:ok, decoded} -> decoded
          _ -> %{"text" => value}
        end

      _ ->
        %{}
    end
  end

  defp normalize_sender(sender) when is_map(sender) do
    id = sender["id"] || sender["sender_id"] || %{}

    %{
      "id" =>
        if(is_map(id), do: first([id["open_id"], id["user_id"], id["union_id"]]), else: str(id)),
      "id_type" => str(sender["id_type"]),
      "sender_type" => str(sender["sender_type"]),
      "name" => first([sender["sender_name"], sender["name"]]),
      "sender_i18n_names" =>
        if(is_map(sender["sender_i18n_names"]), do: sender["sender_i18n_names"], else: %{}),
      "open_bot_id" => str(sender["open_bot_id"])
    }
  end

  defp normalize_sender(_sender), do: %{}

  defp normalize_mentions(mentions) do
    mentions
    |> List.wrap()
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn mention ->
      id = mention["id"] || %{}

      %{
        "key" => str(mention["key"]),
        "id" =>
          if(is_map(id), do: first([id["open_id"], id["user_id"], id["union_id"]]), else: str(id)),
        "name" => str(mention["name"]),
        "tenant_key" => str(mention["tenant_key"])
      }
    end)
  end

  defp resolve_mentions(text, mentions) do
    Enum.reduce(mentions, text, fn mention, acc ->
      case {mention["key"], mention["name"]} do
        {key, name} when key != "" and name != "" -> String.replace(acc, key, "@" <> name)
        _ -> acc
      end
    end)
  end

  defp content_text(%{"text" => text}) when is_binary(text), do: String.trim(text)

  defp content_text(content) do
    content
    |> collect_values(fn
      %{"tag" => "text", "text" => text} when is_binary(text) -> String.trim(text)
      %{"tag" => "md", "text" => text} when is_binary(text) -> text
      %{"tag" => "code_block", "text" => text} when is_binary(text) -> code_text(text)
      %{"tag" => "at"} = node -> mention_text(node)
      %{"tag" => "a"} = node -> link_text(node)
      _ -> nil
    end)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.join("\n")
  end

  # A longer fence preserves embedded backticks and the code's indentation.
  defp code_text(text) do
    longest =
      ~r/`+/
      |> Regex.scan(text)
      |> Enum.map(fn [run] -> byte_size(run) end)
      |> Enum.max(fn -> 0 end)

    fence = String.duplicate("`", max(3, longest + 1))
    fence <> "\n" <> text <> if(String.ends_with?(text, "\n"), do: "", else: "\n") <> fence
  end

  defp mention_text(node) do
    case first([node["user_name"], node["user_id"]]) do
      "" -> nil
      name -> "@" <> name
    end
  end

  # A rich-text link keeps its target in the text, so a shared document link
  # reaches the agent as a URL it can open, not as its display title alone.
  defp link_text(node) do
    text = str(node["text"])
    href = str(node["href"])

    cond do
      href == "" -> text
      text == "" or text == href -> href
      true -> text <> " (" <> href <> ")"
    end
    |> case do
      "" -> nil
      value -> value
    end
  end

  defp content_links(content) do
    content
    |> collect_values(fn
      %{"href" => href} = node when is_binary(href) ->
        %{"url" => href, "text" => str(node["text"])}

      _ ->
        nil
    end)
    |> Enum.uniq_by(& &1["url"])
  end

  defp content_attachments(message, content) do
    message_type = str(message["msg_type"] || message["message_type"])

    if message_type in @downloadable_types or contains_resource_key?(content) do
      content
      |> collect_values(&attachment_from_node(&1, message_type))
      |> List.flatten()
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(&{&1["resource_type"], &1["file_key"]})
    else
      []
    end
  end

  defp attachment_from_node(node, message_type) when is_map(node) do
    file =
      case str(node["file_key"]) do
        "" ->
          []

        key ->
          [
            %{
              "file_key" => key,
              "resource_type" => "file",
              "file_name" =>
                first([node["file_name"], node["name"], default_file_name(message_type)]),
              "mime_type" => guessed_mime(message_type, node["file_name"])
            }
          ]
      end

    image =
      case str(node["image_key"]) do
        "" ->
          []

        key ->
          [
            %{
              "file_key" => key,
              "resource_type" => "image",
              "file_name" => first([node["file_name"], node["name"], "image.png"]),
              "mime_type" => "image/png"
            }
          ]
      end

    file ++ image
  end

  defp attachment_from_node(_node, _message_type), do: nil

  defp contains_resource_key?(value) when is_map(value) do
    str(value["file_key"]) != "" or str(value["image_key"]) != "" or
      Enum.any?(Map.values(value), &contains_resource_key?/1)
  end

  defp contains_resource_key?(value) when is_list(value),
    do: Enum.any?(value, &contains_resource_key?/1)

  defp contains_resource_key?(_value), do: false

  defp collect_values(value, mapper), do: collect_values(value, mapper, []) |> Enum.reverse()

  defp collect_values(value, mapper, acc) when is_map(value) do
    acc =
      case mapper.(value) do
        nil -> acc
        [] -> acc
        mapped -> [mapped | acc]
      end

    Enum.reduce(Map.values(value), acc, &collect_values(&1, mapper, &2))
  end

  defp collect_values(value, mapper, acc) when is_list(value),
    do: Enum.reduce(value, acc, &collect_values(&1, mapper, &2))

  defp collect_values(_value, _mapper, acc), do: acc

  defp default_file_name("audio"), do: "audio.mp3"
  defp default_file_name(type) when type in ["media", "video"], do: "video.mp4"
  defp default_file_name(_type), do: "attachment.bin"

  defp guessed_mime(type, filename) do
    case Path.extname(str(filename)) |> String.downcase() do
      ".pdf" -> "application/pdf"
      ".png" -> "image/png"
      extension when extension in [".jpg", ".jpeg"] -> "image/jpeg"
      ".gif" -> "image/gif"
      ".mp3" -> "audio/mpeg"
      ".wav" -> "audio/wav"
      ".mp4" -> "video/mp4"
      _ when type == "audio" -> "audio/mpeg"
      _ when type in ["media", "video"] -> "video/mp4"
      _ -> "application/octet-stream"
    end
  end

  defp first(values) do
    values
    |> Enum.map(&str/1)
    |> Enum.find("", &(&1 != ""))
  end

  defp str(nil), do: ""
  defp str(value) when is_binary(value), do: String.trim(value)

  defp str(value) when is_atom(value) or is_number(value),
    do: value |> to_string() |> String.trim()

  defp str(_value), do: ""
end
