defmodule SalixAgent.OriginChat do
  @moduledoc """
  The chat a person asked from, recorded on what an agent makes for them
  (a Schedule, a Loop) so the CFT dashboard can say where it came from and
  keep a private one private.

  `from_ctx/1` reads the round's acting person (`SalixStore.ActingPerson`)
  and answers `%{"provider", "connect_id", "chat_id", "chat_name",
  "private"}` (absent keys left out; `chat_name` only where the provider
  sends the chat's title with the message), or `nil` when nobody asked. `private` is `true` for a
  chat with the bot alone or a closed group of people (Slack `D…` and `G…`,
  Feishu/Lark `p2p`, Telegram/Signal/iMessage/LINE `private`, WeCom `user:`,
  QQ `c2c`, a WeChat peer, the Comma App), `false` for a shared chat, and
  left out when the source does not say.
  """

  @doc "The origin chat of the round `ctx` acts for, or `nil`."
  @spec from_ctx(map()) :: map() | nil
  def from_ctx(ctx) do
    case SalixStore.ActingPerson.origin(ctx) do
      %{} = origin -> from_origin(origin)
      _none -> nil
    end
  end

  @doc "The origin chat a trusted origin names, or `nil`."
  @spec from_origin(map()) :: map() | nil
  def from_origin(%{"source_actor_type" => "comma_user"}),
    do: %{"provider" => "comma", "private" => true}

  def from_origin(%{"provider" => provider} = origin)
      when is_binary(provider) and provider != "" do
    context = if is_map(origin["provider_context"]), do: origin["provider_context"], else: %{}
    chat = text(context["chat_id"]) || text(context["channel_id"]) || text(context["wechat_id"])

    %{
      "provider" => provider,
      "connect_id" => text(context["connect_id"]),
      "chat_id" => chat,
      "chat_name" => text(context["chat_title"]),
      "private" => private?(provider, context, chat)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  def from_origin(_origin), do: nil

  # Slack DMs (`D…`) and multi-person DMs or legacy private groups (`G…`).
  defp private?("slack", context, chat) do
    cond do
      context["channel_type"] in ["im", "mpim"] -> true
      is_binary(chat) -> String.starts_with?(chat, ["D", "G"])
      true -> nil
    end
  end

  defp private?(provider, %{"chat_type" => type}, _chat)
       when provider in ["feishu", "lark"] and is_binary(type),
       do: type in ["p2p", "private"]

  defp private?(provider, %{"chat_type" => type}, _chat)
       when provider in ["telegram", "signal", "imessage", "line"] and is_binary(type),
       do: type == "private"

  defp private?("wechat", %{"wechat_id" => peer}, _chat) when is_binary(peer) and peer != "",
    do: true

  defp private?("wecom", _context, "user:" <> _), do: true
  defp private?("wecom", _context, "group:" <> _), do: false

  defp private?("qq", %{"chat_type" => "group"}, _chat), do: false
  defp private?("qq", %{"chat_type" => type}, _chat) when type in ["c2c", "private"], do: true
  defp private?("qq", _context, "c2c:" <> _), do: true
  defp private?("qq", _context, "group:" <> _), do: false

  defp private?(_provider, _context, _chat), do: nil

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil
end
