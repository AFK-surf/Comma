defmodule SalixIM.Provider.IMessage do
  @moduledoc """
  Private iMessage operations scoped to the immutable Comma-managed DM.
  The connect's `runtime_mode` selects the transport: the Willow relay
  (`product_relay`) or Photon lines (`photon`).
  """

  alias SalixIM.{
    IMessageRelay,
    PhotonDeliveryGuard,
    PhotonIMessage,
    ProviderConnects,
    ProviderRecipientIdentity
  }

  alias SalixIM.Provider.Util

  @doc "Whether the connect belongs to the currently configured transport identity."
  def current_transport?(
        %{"managed_by" => "comma_product", "runtime_mode" => "photon"} = connect
      ),
      do: PhotonIMessage.configured?() and connect["relay_id"] == PhotonIMessage.relay_id()

  def current_transport?(connect) do
    IMessageRelay.configured?() and connect["managed_by"] == "comma_product" and
      connect["relay_id"] == IMessageRelay.relay_id() and
      connect["bot_user_id"] == IMessageRelay.shared_handle()
  end

  @doc "The transport name of a connect or an event: `photon` or `relay`."
  def transport(%{"runtime_mode" => "photon"}), do: "photon"
  def transport(%{"transport" => "photon"}), do: "photon"
  def transport(_connect_or_event), do: "relay"

  def call(agent_id, connect, api, params) do
    with :ok <- Util.ensure_connected(connect),
         true <- current_transport?(connect),
         true <- params["chat_id"] == connect["managed_chat_id"] do
      with {:ok, parent_id} <- reply_target(connect, api, params) do
        result = send_message(agent_id, connect, api, params, parent_id)
        if api == "imessage.react", do: result, else: put_reply_target_result(result, parent_id)
      end
    else
      false -> {:error, "This iMessage connection can only address its bound private chat"}
      other -> other
    end
  end

  # Tapbacks Photon maps to native iMessage reactions; other emoji are sent as emoji reactions.
  @tapbacks ["❤️", "👍", "👎", "😂", "‼️", "❓"]

  # A reply or reaction target must be a Photon Message in the bound Space.
  # `imessage.react` defaults to the current source message. Photon sends
  # default to the current source message when that inbound message itself
  # replied to a parent message, keeping replies inside the iMessage thread
  # unless the caller names a target or retries a prior send with `resend_token`.
  defp reply_target(connect, api, params) do
    explicit =
      if api == "imessage.react", do: params["message_id"], else: params["reply_to_message_id"]

    cond do
      is_binary(explicit) and explicit != "" ->
        validate_reply_target(connect, api, explicit)

      api == "imessage.react" ->
        case origin_message_id(connect) do
          nil ->
            if transport(connect) != "photon",
              do: {:error, "This iMessage connection cannot send reactions"},
              else: {:error, "message_id is required: name the message to react to"}

          target ->
            validate_reply_target(connect, api, target)
        end

      transport(connect) == "photon" and not has_resend_token?(params) ->
        {:ok, threaded_origin_message_id(connect)}

      true ->
        {:ok, nil}
    end
  end

  defp validate_reply_target(connect, api, target) do
    cond do
      api == "imessage.react" and transport(connect) != "photon" ->
        {:error, "This iMessage connection cannot send reactions"}

      transport(connect) != "photon" ->
        {:error, "This iMessage connection cannot reply to or react to a specific message"}

      true ->
        chat = connect["managed_chat_id"]

        case PhotonIMessage.get_message(target) do
          {:ok, %{"space" => %{"id" => ^chat}} = target_message} ->
            if api != "imessage.react" and
                 (non_imessage_transport?(target_message) or
                    non_imessage_transport_value?(origin_message_transport(connect))),
               do: {:ok, nil},
               else: {:ok, target}

          {:ok, _other_space} ->
            {:error, "The message to reply to or react to must be in this chat"}

          {:error, {:photon, 404, _}} ->
            {:error, "The message to reply to or react to was not found in this chat"}

          _ ->
            {:error, "iMessage is unavailable. Nothing was sent."}
        end
    end
  end

  defp has_resend_token?(%{"resend_token" => token}) when is_binary(token) and token != "",
    do: true

  defp has_resend_token?(_params), do: false

  defp threaded_origin_message_id(connect) do
    case SalixIM.Provider.reply_origin() do
      %{
        "provider" => "imessage",
        "provider_context" =>
          %{
            "connect_id" => connect_id,
            "message_id" => message_id,
            "reply_to_message_id" => parent_id
          } = context
      }
      when is_binary(message_id) and message_id != "" and
             is_binary(parent_id) and parent_id != "" ->
        chat_id = context["chat_id"]

        if connect_id == connect["connect_id"] and
             (is_nil(chat_id) or chat_id == connect["managed_chat_id"]) and
             not non_imessage_transport_value?(context["message_transport"]) do
          message_id
        end

      _ ->
        nil
    end
  end

  defp origin_message_transport(connect) do
    case SalixIM.Provider.reply_origin() do
      %{"provider" => "imessage", "provider_context" => %{} = context} ->
        if context["connect_id"] == connect["connect_id"], do: context["message_transport"]

      _ ->
        nil
    end
  end

  defp non_imessage_transport?(message),
    do: non_imessage_transport_value?(get_in(message, ["metadata", "transport"]))

  defp non_imessage_transport_value?(transport) when is_binary(transport) do
    case transport |> String.trim() |> String.downcase() do
      "" -> false
      "imessage" -> false
      _other -> true
    end
  end

  defp non_imessage_transport_value?(_transport), do: false

  defp put_reply_target_result({:ok, %{} = sent}, parent_id)
       when is_binary(parent_id) and parent_id != "" do
    if Map.has_key?(sent, "reply_fallback"),
      do: {:ok, sent},
      else: {:ok, Map.put_new(sent, "reply_to_message_id", parent_id)}
  end

  defp put_reply_target_result(result, _parent_id), do: result

  defp origin_message_id(connect) do
    case SalixIM.Provider.reply_origin() do
      %{"provider" => "imessage", "provider_context" => %{} = context} ->
        if context["connect_id"] == connect["connect_id"], do: context["message_id"]

      _ ->
        nil
    end
  end

  defp send_message(_agent_id, connect, "imessage.react", params, parent_id) do
    emoji = if is_binary(params["emoji"]), do: String.trim(params["emoji"]), else: ""
    action = if params["remove"] == true, do: "remove", else: "add"

    if emoji == "" or String.length(emoji) > 8 do
      {:error, "emoji must be one emoji, for example one of #{Enum.join(@tapbacks, " ")}"}
    else
      PhotonIMessage.send_reaction(
        connect["bot_user_id"],
        connect["managed_chat_id"],
        parent_id,
        emoji,
        action
      )
    end
  end

  defp send_message(
         _agent_id,
         connect,
         "imessage.send_message",
         %{"text" => text} = params,
         parent_id
       )
       when is_binary(text) and byte_size(text) > 0 and byte_size(text) <= 65_536 do
    case transport(connect) do
      "photon" ->
        PhotonIMessage.send_text(
          connect["bot_user_id"],
          connect["managed_chat_id"],
          text,
          parent_id,
          params["resend_token"]
        )

      "relay" ->
        IMessageRelay.send_text(connect["managed_peer_id"], connect["managed_chat_id"], text)
    end
  end

  defp send_message(agent_id, connect, "imessage.send_image", params, parent_id) do
    with {:ok, upload} <- Util.read_agent_upload(agent_id, params["path"]) do
      case transport(connect) do
        "photon" ->
          PhotonIMessage.send_image(
            connect["bot_user_id"],
            connect["managed_chat_id"],
            upload,
            parent_id
          )

        "relay" ->
          IMessageRelay.send_image(
            connect["managed_peer_id"],
            connect["managed_chat_id"],
            upload
          )
      end
    end
  end

  defp send_message(agent_id, connect, "imessage.send_file", params, parent_id) do
    case transport(connect) do
      "photon" ->
        with {:ok, file} <- read_file(agent_id, params["path"]) do
          PhotonIMessage.send_file(
            connect["bot_user_id"],
            connect["managed_chat_id"],
            file,
            parent_id
          )
        end

      "relay" ->
        {:error,
         "This iMessage connection can send only text and images. Nothing was sent. " <>
           "Send an image with imessage.send_image, or send a link to the file."}
    end
  end

  defp send_message(_agent_id, _connect, _api, _params, _parent_id),
    do: {:error, "Unsupported iMessage operation or invalid message"}

  # The size comes from the workspace before any byte is read, so an oversized
  # file is refused without an upload.
  defp read_file(agent_id, path) do
    path = Util.str(path)

    if path == "" do
      {:error, "path is required"}
    else
      case SalixIM.Ports.AgentWorkspace.read_stream(agent_id, path) do
        {:ok, stream, size, filename} when is_integer(size) and filename not in ["", ".", "/"] ->
          {:ok, %{stream: stream, size: size, filename: filename}}

        {:ok, _stream, _size, _filename} ->
          {:error, "path must point to a file"}

        {:error, reason} when is_binary(reason) ->
          {:error, reason}

        _other ->
          {:error, "file not found in agent-visible files: #{path}"}
      end
    end
  end

  def inbound(connect, %{"message" => message} = event, opts \\ []) do
    with {:ok, current} <-
           ProviderConnects.get_active_connect_by_id(
             connect["group_id"],
             connect["connect_id"],
             "imessage"
           ),
         true <- current_transport?(current),
         true <- transport(current) == transport(event),
         true <- Map.get(message, "is_group", false) == false,
         true <- message["is_from_me"] != true,
         true <- message["sender_handle"] == current["managed_peer_id"],
         true <- message["chat_guid"] == current["managed_chat_id"] do
      if transport(current) == "photon" and
           Keyword.get(opts, :skip_delivery_guard_reset, false) != true do
        PhotonDeliveryGuard.record_inbound(
          message["chat_guid"],
          inbound_ids: inbound_guard_ids(event, message),
          created_at_ms: parse_created_at_ms(message),
          unanswered_only: message["message_transport"] == "sms"
        )
      end

      metadata =
        ProviderRecipientIdentity.put(
          %{
            "provider" => "imessage",
            "connect_id" => current["connect_id"],
            "chat_id" => message["chat_guid"],
            "chat_type" => "private",
            "message_id" => message["message_id"],
            "from_user_id" => message["sender_handle"],
            "from_username" => message["sender_display_name"],
            "event_id" => event["event_id"]
          }
          |> put_reply_to(message["reply_to_message_id"])
          |> put_message_transport(message["message_transport"])
          |> put_guest_signup_url(Keyword.get(opts, :guest_signup_url)),
          current
        )

      files = attachments(current, message)

      # The Session actor owns permanent input dedupe. A relay replay carries
      # exactly the same stable source id, including after receiver restart.
      ProviderConnects.enqueue_group_router_im_provider_message(
        current["group_id"],
        content(current, message, files),
        metadata,
        "im_provider:imessage:#{current["connect_id"]}:#{message["receipt_id"] || message["message_id"]}",
        trusted_source_text: message["text"] || "",
        attachments: files
      )
    else
      false -> {:error, :imessage_link_inconsistent}
      other -> other
    end
  end

  defp put_reply_to(metadata, id) when is_binary(id) and id != "",
    do: Map.put(metadata, "reply_to_message_id", id)

  defp put_reply_to(metadata, _id), do: metadata

  defp put_message_transport(metadata, transport)
       when is_binary(transport) and transport != "",
       do: Map.put(metadata, "message_transport", transport)

  defp put_message_transport(metadata, _transport), do: metadata

  defp put_guest_signup_url(metadata, url) when is_binary(url) and url != "",
    do: Map.put(metadata, "guest_signup_url", url)

  defp put_guest_signup_url(metadata, _url), do: metadata

  defp parse_created_at_ms(message) do
    case message["latest_created_at"] || message["created_at"] do
      value when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, dt, _offset} -> DateTime.to_unix(dt, :millisecond)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp inbound_guard_ids(event, message) do
    case message["latest_source_message_ids"] do
      ids when is_list(ids) and ids != [] ->
        ids

      _ ->
        case message["source_message_ids"] do
          ids when is_list(ids) and ids != [] ->
            ids

          _ ->
            [message["message_id"] || message["receipt_id"] || event["event_id"]]
        end
    end
  end

  @quote_chars 500

  # Resolve a supplied parent only within the bound Space. Photon can omit
  # the parent of a native reply. Do not replace it with a recent Message.
  defp content(connect, message, files) do
    body = message["text"] || placeholder(files)

    case quote_line(connect, message["reply_to_message_id"]) do
      nil ->
        if transport(connect) == "photon",
          do: "[iMessage reply target: not supplied by Photon]\n" <> body,
          else: body

      line ->
        line <> "\n" <> body
    end
  end

  # A Message without text names the kind of its attachments.
  defp placeholder(files) do
    case files |> Enum.map(&kind(&1["mime"])) |> Enum.uniq() do
      [kind] -> "[iMessage #{kind}]"
      [] -> "[iMessage attachment]"
      _kinds -> "[iMessage attachments]"
    end
  end

  defp kind("image/" <> _), do: "image"
  defp kind("video/" <> _), do: "video"
  defp kind("audio/" <> _), do: "audio"
  defp kind(_mime), do: "attachment"

  defp quote_line(%{"runtime_mode" => "photon"} = connect, id) when is_binary(id) and id != "" do
    chat = connect["managed_chat_id"]

    case PhotonIMessage.get_message(id) do
      {:ok, %{"space" => %{"id" => ^chat}} = parent} ->
        author =
          if get_in(parent, ["sentBy", "id"]) == connect["bot_user_id"],
            do: "Comma",
            else: "the user"

        quoted =
          case parent["content"] do
            %{"type" => "text", "text" => text} when is_binary(text) ->
              String.slice(text, 0, @quote_chars)

            %{"type" => type} when is_binary(type) ->
              "[#{type}]"

            _ ->
              "[content unavailable]"
          end

        "[Replying to message #{id} by #{author}: #{quoted}]"

      _ ->
        "[Replying to message #{id}: the original is unavailable]"
    end
  end

  defp quote_line(_connect, _id), do: nil

  # Photon delivers images, videos, audio (voice memos too) and documents.
  # The relay delivers only images.
  defp attachments(connect, message) do
    message
    |> Map.get("attachments", [])
    |> List.wrap()
    |> Enum.take(10)
    |> Enum.flat_map(&attachment_metadata(connect, &1))
    |> Enum.filter(fn
      %{"attachment_id" => id, "content_type" => type} when is_binary(id) and id != "" ->
        accepted_type?(connect, type)

      _ ->
        false
    end)
    |> Enum.map(fn file ->
      name = file["name"] || default_name(file["content_type"])

      safe_name =
        name
        |> Path.basename()
        |> String.replace(~r/[^a-zA-Z0-9._-]/, "_")
        |> truncate_preserving_ext(160)

      locator = [connect["connect_id"], message["message_id"], file["attachment_id"]]
      # This digest is only a collision-resistant file locator, not authorization.
      id = :crypto.hash(:sha256, Jason.encode!(locator)) |> Base.url_encode64(padding: false)

      %{
        "path" => "/imessage/attachments/#{id}-#{safe_name}",
        "file_name" => safe_name,
        "mime" => file["content_type"],
        "size" => file["size"],
        "to_blob" => fn agent_id -> download(connect, agent_id, file) end
      }
    end)
  end

  defp accepted_type?(connect, type) when is_binary(type) do
    transport(connect) == "photon" or String.starts_with?(type, "image/")
  end

  defp accepted_type?(_connect, _type), do: false

  defp truncate_preserving_ext(name, max_chars) do
    if String.length(name) <= max_chars do
      name
    else
      ext = Path.extname(name)

      if ext != "" and String.length(ext) <= 16 and String.length(ext) < max_chars do
        String.slice(name, 0, max_chars - String.length(ext)) <> ext
      else
        String.slice(name, 0, max_chars)
      end
    end
  end

  defp default_name(type) do
    case PhotonIMessage.extension(type) do
      nil -> kind(type)
      ext -> kind(type) <> "." <> ext
    end
  end

  # A Photon event names only the attachment ID. Its type and name come from
  # Photon. An attachment whose metadata is unavailable is left out.
  defp attachment_metadata(connect, %{"attachment_id" => id} = file)
       when not is_map_key(file, "content_type") do
    with "photon" <- transport(connect),
         {:ok, metadata} <- PhotonIMessage.get_attachment(id) do
      [metadata]
    else
      _ -> []
    end
  end

  defp attachment_metadata(_connect, file) when is_map(file), do: [file]
  defp attachment_metadata(_connect, _file), do: []

  # A file whose known size exceeds the cap is not downloaded. The stage
  # failure tells the Agent that the attachment was too large.
  defp download(connect, agent_id, %{"attachment_id" => attachment_id} = file) do
    case transport(connect) do
      "photon" ->
        max = PhotonIMessage.max_file_bytes()

        if is_integer(file["size"]) and file["size"] > max,
          do: {:error, {:size_limit, file["size"], max}},
          else: PhotonIMessage.download_attachment(agent_id, attachment_id, max)

      "relay" ->
        IMessageRelay.download_image(agent_id, attachment_id)
    end
  end
end
