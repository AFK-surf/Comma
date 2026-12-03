defmodule Comma.ProviderDisplay do
  @moduledoc """
  Deterministic display-name helpers for provider text and proactive messages.

  Replaces raw Slack user/channel markup (`<@U...>`, `<#C...>`, `<!here>`) and
  raw Slack/Feishu/Lark channel or user IDs using already-resolved `facts`
  without mutating `http://` or `https://` URLs.
  """

  @user_mention ~r/<@([UW][A-Z0-9]+)(?:\|([^>]*))?>/
  @channel_mention ~r/<#([CG][A-Z0-9]+)(?:\|([^>]*))?>/
  @broadcast_mention ~r/<!(?:here|channel|everyone|subteam\^[A-Z0-9]+)(?:\|[^>]*)?>/i
  @slack_id_re ~r/^[CDGWU][A-Z0-9]{7,}$/
  @slack_permalink_channel ~r</archives/([CG][A-Z0-9]+)/p\d+>
  @lark_permalink_chat ~r/[?&]openChatId=(oc_[A-Za-z0-9_-]+)/
  @url_split ~r/(https?:\/\/[^\s<>\]\)"'）】，。；、|]+)/u

  @doc """
  Extracts unique `{user_id, label_or_nil}` tuples from Slack `<@U...>` mentions in `text`.
  """
  @spec slack_user_mentions(term()) :: [{String.t(), String.t() | nil}]
  def slack_user_mentions(text) when is_binary(text) do
    @user_mention
    |> Regex.scan(text)
    |> Enum.map(fn
      [_, id] ->
        {id, nil}

      [_, id, label] ->
        case String.trim(label) do
          "" -> {id, nil}
          trimmed -> {id, trimmed}
        end
    end)
    |> Enum.uniq_by(&elem(&1, 0))
  end

  def slack_user_mentions(_text), do: []

  @doc """
  Returns whether `text` contains a Slack channel-wide or user-group broadcast
  (`<!here>`, `<!channel>`, `<!everyone>`, or `<!subteam^...>`).
  """
  @spec slack_broadcast?(term()) :: boolean()
  def slack_broadcast?(text) when is_binary(text), do: Regex.match?(@broadcast_mention, text)
  def slack_broadcast?(_text), do: false

  @doc """
  Formats a resolved channel or group name for display (`#name` for Slack,
  plain `name` for Feishu/Lark and other providers).
  """
  @spec channel_label(String.t() | nil, term()) :: String.t() | nil
  def channel_label(toolkit, name) when is_binary(name) do
    case String.trim(name) do
      "" ->
        nil

      trimmed ->
        if toolkit == "slack" do
          if String.starts_with?(trimmed, "#"), do: trimmed, else: "#" <> trimmed
        else
          trimmed
        end
    end
  end

  def channel_label(_toolkit, _name), do: nil

  @doc """
  Replaces Slack user/channel/special mentions in `text` using `facts`
  (`userNames`, `channelNames`) or explicit maps, leaving unresolved mentions
  and URLs intact.
  """
  @spec humanize_text(term(), map() | nil) :: term()
  def humanize_text(text, facts) when is_binary(text) and is_map(facts) do
    user_names = map_or_empty(facts["userNames"])
    channel_names = map_or_empty(facts["channelNames"])
    humanize_text(text, user_names, channel_names)
  end

  def humanize_text(text, _facts), do: text

  @spec humanize_text(term(), map(), map()) :: term()
  def humanize_text(text, user_names, channel_names)
      when is_binary(text) and is_map(user_names) and is_map(channel_names) do
    replace_outside_urls(text, fn segment ->
      segment
      |> then(fn body ->
        Regex.replace(@user_mention, body, fn full, user_id, label ->
          cond do
            usable_label?(user_id, label) ->
              "@" <> String.trim(label)

            is_binary(user_names[user_id]) and user_names[user_id] != "" ->
              "@" <> user_names[user_id]

            true ->
              full
          end
        end)
      end)
      |> then(fn body ->
        Regex.replace(@channel_mention, body, fn full, channel_id, label ->
          cond do
            usable_label?(channel_id, label) ->
              "#" <> String.trim(label)

            is_binary(channel_names[channel_id]) and channel_names[channel_id] != "" ->
              "#" <> channel_names[channel_id]

            true ->
              full
          end
        end)
      end)
      |> String.replace(~r/<!(here|channel|everyone)(?:\|[^>]*)?>/, "@\\1")
      |> String.replace(~r/<!subteam\^[^|>]+\|([^>]+)>/, "\\1")
      |> String.replace(~r/<!date\^[^|>]+\|([^>]+)>/, "\\1")
    end)
  end

  def humanize_text(text, _user_names, _channel_names), do: text

  @doc """
  Deterministically replaces raw Slack channel/user IDs and Feishu/Lark chat
  IDs in an outgoing proactive `message` using resolved names carried on
  `matter` (and its `members`), without altering `http(s)://` URLs.
  """
  @spec replace_raw_ids(term(), map() | nil) :: term()
  def replace_raw_ids(message, matter) when is_binary(message) and is_map(matter) do
    items = [matter | List.wrap(matter["members"])] |> Enum.filter(&is_map/1)
    slack_channels = collect_slack_channels(items)
    lark_chats = collect_lark_chats(items)
    users = collect_users(items)

    if slack_channels == %{} and lark_chats == %{} and users == %{} do
      message
    else
      replace_outside_urls(message, fn segment ->
        segment
        |> replace_slack_channels(slack_channels)
        |> replace_users(users)
        |> replace_lark_chats(lark_chats)
      end)
    end
  end

  def replace_raw_ids(message, _matter), do: message

  defp collect_slack_channels(items) do
    Enum.reduce(items, %{}, fn item, acc ->
      facts = map_or_empty(item["facts"])

      acc =
        Enum.reduce(map_or_empty(facts["channelNames"]), acc, fn {id, name}, inner ->
          if is_binary(id) and usable_label?(id, name),
            do: Map.put(inner, id, String.trim(name)),
            else: inner
        end)

      with url when is_binary(url) <- item["url"],
           [_, channel_id] <- Regex.run(@slack_permalink_channel, url),
           name when is_binary(name) <- facts["channelName"],
           true <- usable_label?(channel_id, name) do
        Map.put(acc, channel_id, String.trim(name))
      else
        _ -> acc
      end
    end)
  end

  defp collect_lark_chats(items) do
    Enum.reduce(items, %{}, fn item, acc ->
      facts = map_or_empty(item["facts"])

      with url when is_binary(url) <- item["url"],
           [_, chat_id] <- Regex.run(@lark_permalink_chat, url),
           name when is_binary(name) <- facts["channelName"],
           trimmed = String.trim(name),
           true <- trimmed != "" and trimmed != chat_id do
        Map.put(acc, chat_id, trimmed)
      else
        _ -> acc
      end
    end)
  end

  defp collect_users(items) do
    Enum.reduce(items, %{}, fn item, acc ->
      facts = map_or_empty(item["facts"])

      Enum.reduce(map_or_empty(facts["userNames"]), acc, fn {id, name}, inner ->
        if is_binary(id) and usable_label?(id, name),
          do: Map.put(inner, id, String.trim(name)),
          else: inner
      end)
    end)
  end

  defp replace_slack_channels(text, channels) do
    Enum.reduce(channels, text, fn {channel_id, channel_name}, acc ->
      escaped = Regex.escape(channel_id)

      acc
      |> String.replace(~r/<##{escaped}(?:\|[^>]*)?>/, "#" <> channel_name)
      |> String.replace(~r/(?<![A-Za-z0-9_\/])##{escaped}(?![A-Za-z0-9])/, "#" <> channel_name)
    end)
  end

  defp replace_users(text, users) do
    Enum.reduce(users, text, fn {user_id, user_name}, acc ->
      escaped = Regex.escape(user_id)

      acc
      |> String.replace(~r/<@#{escaped}(?:\|[^>]*)?>/, "@" <> user_name)
      |> String.replace(~r/(?<![A-Za-z0-9_\/])@#{escaped}(?![A-Za-z0-9])/, "@" <> user_name)
    end)
  end

  defp replace_lark_chats(text, chats) do
    Enum.reduce(chats, text, fn {chat_id, chat_name}, acc ->
      escaped = Regex.escape(chat_id)
      String.replace(acc, ~r/(?<![A-Za-z0-9_\/])#?#{escaped}(?![A-Za-z0-9_-])/, chat_name)
    end)
  end

  defp replace_outside_urls(text, fun) do
    @url_split
    |> Regex.split(text, include_captures: true)
    |> Enum.map_join(fn segment ->
      if String.starts_with?(segment, ["http://", "https://"]), do: segment, else: fun.(segment)
    end)
  end

  defp usable_label?(id, label) when is_binary(label) do
    trimmed = String.trim(label)
    trimmed != "" and trimmed != id and not Regex.match?(@slack_id_re, trimmed)
  end

  defp usable_label?(_id, _label), do: false

  defp map_or_empty(%{} = map), do: map
  defp map_or_empty(_other), do: %{}
end
