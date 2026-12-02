defmodule CommaWeb.ProviderLinkDelivery do
  @moduledoc """
  Sends one chat user a message only they see, from their connect's bot: the
  link that confirms their Comma account (`Comma.ProviderUserLinks`) and the
  notice that it was confirmed (`CommaWeb.PrivateProviderLinks`). Each way
  is a `delivery_mode`:

    * `ephemeral`: Slack, asked in a channel: a message only they see there,
      kept out of its history (`chat.postEphemeral`), in the thread asked in
      if it is a reply.
    * `direct_message`: Slack (asked in a direct message, when an ephemeral
      message fails, for a link sent again (`"redeliver"`), and for the
      notice), Feishu and Lark (a
      message to the person; `receive_id_type` from the sealed
      `subject_type`, else from the id's prefix).
    * `verified_direct_chat`: Telegram, WeChat, iMessage and LINE, only when
      the chat the request came from is itself the person's private chat with
      the bot, as the server sealed it: the message goes back to that chat.

  In a group chat of those, and on any other chat app, there is no private
  way: `plan/2` is empty and nothing is sent. What is sent never goes to the
  model, the Router's history, the chat the request came from (unless that
  chat is the private one), or a log.

  A target is a link's facts (`Comma.ProviderUserLinks.facts/1`), with
  `"context"`, the sealed provider context of the request, when one is being
  asked for. `:comma_web, :provider_link_deliverer` replaces the sender with a
  module of `send_private/2`, for tests.
  """

  alias SalixIM.Provider.Feishu.API, as: FeishuAPI
  alias SalixIM.Provider.Lark.API, as: LarkAPI
  alias SalixIM.Provider.{IMessage, Line, Slack, Telegram, WeChat}
  alias SalixIM.ProviderConnects

  @direct_chat_providers ~w(telegram wechat imessage line)
  @subject_types ~w(open_id union_id user_id)

  @type message :: %{required(:text) => String.t(), optional(:url) => String.t()}

  @doc """
  Whether a link could be sent to the chat user of `target` privately, from
  what the request says alone (the connect is read when sending).
  """
  @spec deliverable?(map()) :: boolean()
  def deliverable?(target), do: plan(target, :unread) != []

  @doc """
  The ways to reach the chat user of `target` privately, in the order to
  try: `{mode, how}`. `connect` is the live connect, or `:unread` before it
  is read. Empty when there is none.
  """
  @spec plan(map(), map() | :unread) :: [{String.t(), term()}]
  def plan(%{"provider" => "slack"} = target, _connect) do
    context = target["context"] || %{}
    channel = text(context["channel_id"])

    if channel != "" and context["channel_type"] != "im" and target["redeliver"] != true,
      do: [{"ephemeral", {channel, reply_thread(context)}}, {"direct_message", :dm}],
      else: [{"direct_message", :dm}]
  end

  def plan(%{"provider" => provider}, _connect) when provider in ["feishu", "lark"],
    do: [{"direct_message", :dm}]

  def plan(%{"provider" => provider} = target, connect)
      when provider in @direct_chat_providers do
    case direct_chat(provider, target, connect) do
      {:ok, chat} -> [{"verified_direct_chat", chat}]
      :error -> []
    end
  end

  def plan(_target, _connect), do: []

  # Slack shows an ephemeral message with `thread_ts` only inside a thread
  # that exists: a message at the channel's top level (its own `thread_ts`)
  # gets one in the channel.
  defp reply_thread(context) do
    thread = text(context["thread_ts"])
    if thread != "" and thread != text(context["message_ts"]), do: thread
  end

  # The person's own private chat with the bot. Asked from a chat, it is that
  # chat, as sealed; for a notice, the private chat the link was sent to.
  defp direct_chat(provider, %{"context" => %{} = context} = target, connect) do
    subject = text(target["subject_id"])
    chat = text(context["chat_id"])
    private? = context["chat_type"] == "private"
    line_chat = "user:" <> subject

    case provider do
      "telegram" when private? and chat != "" and chat == subject -> {:ok, chat}
      "line" when private? and subject != "" and chat == line_chat -> {:ok, chat}
      "imessage" when private? and chat != "" -> own_chat(connect, chat, subject)
      "wechat" -> own_wechat(connect, subject)
      _other -> :error
    end
  end

  defp direct_chat(provider, %{"delivery_mode" => "verified_direct_chat"} = target, connect) do
    subject = text(target["subject_id"])

    case provider do
      "telegram" when subject != "" -> {:ok, subject}
      "line" when subject != "" -> {:ok, "user:" <> subject}
      "imessage" when is_map(connect) -> own_chat(connect, connect["managed_chat_id"], subject)
      "wechat" -> own_wechat(connect, subject)
      _other -> :error
    end
  end

  defp direct_chat(_provider, _target, _connect), do: :error

  # iMessage: the connect's one bound chat with that person.
  defp own_chat(:unread, _chat, _subject), do: {:ok, :bound_chat}

  defp own_chat(connect, chat, subject) do
    if is_binary(chat) and chat != "" and chat == connect["managed_chat_id"] and
         subject == connect["managed_peer_id"],
       do: {:ok, chat},
       else: :error
  end

  # WeChat: a product-managed connect is one person's private session.
  defp own_wechat(:unread, _subject), do: {:ok, :session}

  defp own_wechat(connect, subject) do
    if connect["managed_by"] == "comma_product" and connect["wechat_id"] == subject,
      do: {:ok, :session},
      else: :error
  end

  @doc """
  Sends `message` (`text`, and `url` shown as its button or line) to the chat
  user privately: `{:ok, delivery_mode}` or an error, with nothing sent
  elsewhere.
  """
  @spec send_private(map(), message()) :: {:ok, String.t()} | {:error, term()}
  def send_private(target, message) do
    case SystemsRuntime.get_env(:comma_web, :provider_link_deliverer) do
      module when is_atom(module) and not is_nil(module) -> module.send_private(target, message)
      _default -> deliver(target, message)
    end
  end

  defp deliver(
         %{
           "provider" => provider,
           "group_id" => group_id,
           "connect_id" => connect_id,
           "subject_id" => subject
         } = target,
         %{text: text} = message
       )
       when is_binary(group_id) and group_id != "" and is_binary(connect_id) and
              is_binary(subject) and subject != "" and is_binary(text) do
    with {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(group_id, connect_id, provider) do
      target
      |> plan(connect)
      |> Enum.reduce_while({:error, :unsupported}, fn {mode, how}, _failed ->
        case send_one(provider, connect, target, how, message) do
          :ok -> {:halt, {:ok, mode}}
          {:error, _reason} = error -> {:cont, error}
        end
      end)
    end
  rescue
    _error -> {:error, :not_sent}
  catch
    :exit, _reason -> {:error, :not_sent}
  end

  defp deliver(_target, _message), do: {:error, :unsupported}

  defp send_one(provider, connect, target, how, message) do
    case send_via(provider, connect, target, how, message) do
      {:ok, _sent} -> :ok
      :ok -> :ok
      {:error, _reason} = error -> error
      _other -> {:error, :not_sent}
    end
  rescue
    _error -> {:error, :not_sent}
  end

  defp send_via("slack", connect, target, {channel, thread}, message) do
    Slack.post_ephemeral(
      connect["tenant_id"],
      connect,
      channel,
      target["subject_id"],
      thread,
      slack_text(message)
    )
  end

  defp send_via("slack", connect, target, :dm, message) do
    text = slack_escape(message.text)

    blocks =
      [%{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => text}}] ++
        case message[:url] do
          url when is_binary(url) ->
            [
              %{
                "type" => "actions",
                "elements" => [
                  %{
                    "type" => "button",
                    "text" => %{"type" => "plain_text", "text" => "Link Comma account"},
                    "url" => url,
                    "style" => "primary"
                  }
                ]
              }
            ]

          _none ->
            []
        end

    Slack.post_direct_surface(connect["tenant_id"], connect, target["subject_id"], text, blocks)
  end

  defp send_via(provider, connect, target, :dm, message) when provider in ["feishu", "lark"] do
    api = if provider == "feishu", do: FeishuAPI, else: LarkAPI
    subject = target["subject_id"]

    api.post(connect, "/im/v1/messages?receive_id_type=" <> id_type(target), %{
      "receive_id" => subject,
      "msg_type" => "text",
      "content" => Jason.encode!(%{"text" => plain(message)})
    })
  end

  defp send_via("telegram", connect, target, chat, message) do
    Telegram.call(router(target), connect, "telegram.send_message", %{
      "chat_id" => chat,
      "text" => plain(message),
      "text_format" => "plain"
    })
  end

  defp send_via("line", connect, target, chat, message),
    do:
      Line.call(router(target), connect, "line.send_message", %{
        "chat_id" => chat,
        "text" => plain(message)
      })

  defp send_via("imessage", connect, target, chat, message),
    do:
      IMessage.call(router(target), connect, "imessage.send_message", %{
        "chat_id" => chat,
        "text" => plain(message)
      })

  defp send_via("wechat", connect, target, :session, message),
    do: WeChat.call(router(target), connect, "wechat.reply_text", %{"text" => plain(message)})

  defp send_via(_provider, _connect, _target, _how, _message), do: {:error, :unsupported}

  # The Group's Router speaks for the bot, as in its own replies.
  defp router(%{"group_id" => group_id}) do
    case SalixIM.GroupDirectory.get_group(group_id) do
      {:ok, %{"router_agent_id" => agent_id}} when is_binary(agent_id) -> agent_id
      _other -> nil
    end
  end

  defp id_type(%{"subject_type" => type}) when type in @subject_types, do: type
  defp id_type(%{"subject_id" => "ou_" <> _rest}), do: "open_id"
  defp id_type(%{"subject_id" => "on_" <> _rest}), do: "union_id"
  defp id_type(_target), do: "user_id"

  defp plain(%{text: text, url: url}) when is_binary(url), do: text <> "\n" <> url
  defp plain(%{text: text}), do: text

  defp slack_text(%{text: text, url: url}) when is_binary(url),
    do: slack_escape(text) <> "\n<" <> slack_escape(url) <> "|Link Comma account>"

  defp slack_text(%{text: text}), do: slack_escape(text)

  # Slack mrkdwn: `&` first.
  defp slack_escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
