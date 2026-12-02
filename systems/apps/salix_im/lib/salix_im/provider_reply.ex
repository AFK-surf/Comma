defmodule SalixIM.ProviderReply do
  @moduledoc """
  Authoritative external IM provider reply builder shared by
  `SalixIM.ControlCommand` (literal `:control_command` mode) and
  `CommaWeb.ChannelBridge` (Markdown `:agent_markdown` mode).
  """

  alias SalixIM.ConversationDelivery

  @doc """
  Builds an authoritative `{:ok, provider, api, params}` tuple for replying to
  an external IM provider target.

  Options:
  - `:mode` - `:agent_markdown` (default, Markdown preserved, Slack uses
    `slack.reply_message`) or `:control_command` (literal text mode for
    `SalixIM.ControlCommand`, Slack escapes `<>&` and uses `slack.post_message`,
    Lark and QQ force `format: "text"`).
  - `:operation_ref` - optional idempotency reference; attached as Slack
    `metadata` (`SalixIM.ConversationDelivery.slack_metadata/1`) in
    `:agent_markdown` mode.
  """
  @spec build_call(map(), String.t(), keyword()) ::
          {:ok, String.t(), String.t(), map()} | {:error, atom()}
  def build_call(metadata, text, opts \\ [])

  def build_call(metadata, text, opts) when is_map(metadata) and is_binary(text) do
    mode = Keyword.get(opts, :mode, :agent_markdown)

    case trim(metadata["provider"]) do
      "slack" -> slack_reply(metadata, text, mode, opts)
      "feishu" -> feishu_reply(metadata, text)
      "lark" -> lark_reply(metadata, text, mode)
      "qq" -> qq_reply(metadata, text, mode)
      "telegram" -> telegram_reply(metadata, text)
      _ -> {:error, :unsupported_external_provider}
    end
  end

  def build_call(_metadata, _text, _opts), do: {:error, :unsupported_external_provider}

  defp slack_reply(metadata, text, :control_command, _opts) do
    channel = trim(metadata["channel_id"])

    if channel == "" do
      {:error, :invalid_slack_reply_target}
    else
      params =
        %{"channel" => channel, "text" => slack_escape(text)}
        |> put_present("thread_ts", metadata["thread_ts"])

      {:ok, "slack", "slack.post_message", params}
    end
  end

  defp slack_reply(metadata, text, :agent_markdown, opts) do
    channel = trim(metadata["channel_id"])
    thread_ts = trim(metadata["thread_ts"])

    if channel != "" and thread_ts != "" do
      params =
        %{"channel" => channel, "thread_ts" => thread_ts, "text" => text}
        |> maybe_put_slack_metadata(Keyword.get(opts, :operation_ref))

      {:ok, "slack", "slack.reply_message", params}
    else
      {:error, :invalid_slack_reply_target}
    end
  end

  # `cat` puts file bytes Salix did not compose into a Slack message, and every
  # Slack ping primitive (`<!channel>`, `<!here>`, `<@U…>`) is `<`-delimited —
  # so a file containing one would make the bot mass-notify the channel. Slack
  # escapes exactly these three entities and renders them back. `&` MUST go first.
  defp slack_escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  defp maybe_put_slack_metadata(params, operation_ref) when is_binary(operation_ref) do
    case trim(operation_ref) do
      "" -> params
      ref -> Map.put(params, "metadata", ConversationDelivery.slack_metadata(ref))
    end
  end

  defp maybe_put_slack_metadata(params, _), do: params

  # Replying to the source message keeps the answer attached to the request in
  # Feishu's UI. `reply_in_thread` keys off chat_type (`"group"` vs `"p2p"`).
  # A tap on the bot's menu in a private chat (`feishu.bot_menu`) names no chat
  # or message: the answer goes to the person's `open_id`.
  defp feishu_reply(metadata, text) do
    message_id = first_present([metadata["message_id"], metadata["reply_message_id"]])
    chat_id = trim(metadata["chat_id"])
    chat_type = trim(metadata["chat_type"])
    group? = chat_type == "group"
    open_id = direct_open_id(metadata)

    cond do
      message_id != "" ->
        params =
          %{"message_id" => message_id, "text" => text, "reply_in_thread" => group?}
          |> put_present("chat_id", chat_id)
          |> put_present("chat_type", chat_type)

        params =
          if group?,
            do:
              put_present(
                params,
                "thread_id",
                first_present([metadata["message_thread_id"], metadata["thread_id"]])
              ),
            else: params

        {:ok, "feishu", "feishu.reply_text", params}

      chat_id != "" ->
        {:ok, "feishu", "feishu.send_text",
         %{"receive_id" => chat_id, "receive_id_type" => "chat_id", "text" => text}}

      open_id != "" ->
        {:ok, "feishu", "feishu.send_text",
         %{"receive_id" => open_id, "receive_id_type" => "open_id", "text" => text}}

      true ->
        {:error, :invalid_feishu_reply_target}
    end
  end

  # `SalixIM.Provider.Lark` accepts `reply_to` (NOT `reply_to_message_id`) plus
  # `reply_in_thread`, and `user_id` + `user_id_type: "open_id"` when no chat_id
  # is present (e.g. `lark.bot_menu` in private chat).
  defp lark_reply(metadata, text, mode) do
    chat_id = trim(metadata["chat_id"])
    message_id = first_present([metadata["message_id"], metadata["reply_message_id"]])
    open_id = direct_open_id(metadata)

    base =
      %{"text" => text}
      |> then(fn params ->
        if mode == :control_command, do: Map.put(params, "format", "text"), else: params
      end)

    cond do
      chat_id != "" ->
        params = Map.put(base, "chat_id", chat_id)

        if message_id == "" do
          {:ok, "lark", "lark.send_message", params}
        else
          {:ok, "lark", "lark.send_message",
           Map.merge(params, %{
             "reply_to" => message_id,
             "reply_in_thread" => provider_chat_type(metadata) == "group"
           })}
        end

      open_id != "" ->
        {:ok, "lark", "lark.send_message",
         Map.merge(base, %{"user_id" => open_id, "user_id_type" => "open_id"})}

      true ->
        {:error, :invalid_lark_reply_target}
    end
  end

  # `SalixIM.Provider.QQ` takes `chat_id`, `text`, and `format` ("text" for
  # literal control commands, "markdown" for agent replies); QQ manages reply
  # message references internally via `ProviderObservations.reserve_qq_reply/4`.
  defp qq_reply(metadata, text, mode) do
    case trim(metadata["chat_id"]) do
      "" ->
        {:error, :invalid_qq_reply_target}

      chat_id ->
        format = if mode == :control_command, do: "text", else: "markdown"

        {:ok, "qq", "qq.send_message",
         %{"chat_id" => chat_id, "text" => text, "format" => format}}
    end
  end

  defp telegram_reply(metadata, text) do
    case trim(metadata["chat_id"]) do
      "" ->
        {:error, :invalid_telegram_reply_target}

      chat_id ->
        params =
          %{"chat_id" => chat_id, "text" => text}
          |> put_present("message_thread_id", metadata["message_thread_id"])

        {:ok, "telegram", "telegram.send_message", params}
    end
  end

  defp provider_chat_type(metadata) do
    if trim(metadata["chat_type"]) == "p2p", do: "p2p", else: "group"
  end

  defp direct_open_id(metadata) do
    case trim(metadata["receive_open_id"]) do
      "" ->
        if trim(metadata["chat_type"]) == "p2p", do: trim(metadata["sender_open_id"]), else: ""

      open_id ->
        open_id
    end
  end

  defp first_present(values) do
    Enum.find_value(values, "", fn val ->
      case trim(val) do
        "" -> nil
        present -> present
      end
    end)
  end

  defp put_present(map, key, value) do
    case trim(value) do
      "" -> map
      present -> Map.put(map, key, present)
    end
  end

  defp trim(nil), do: ""
  defp trim(value), do: value |> to_string() |> String.trim()
end
