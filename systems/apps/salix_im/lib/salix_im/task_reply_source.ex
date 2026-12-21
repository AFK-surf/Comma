defmodule SalixIM.TaskReplySource do
  @moduledoc """
  Runtime-owned routing facts carried with a Task.
  These coordinates help the Router deliver a report; they confer no authority.
  """

  @key "task_reply_source"
  @card_destination_error "Task card destination must match the Task's original reply source"
  def protected_source_ref_keys, do: [@key, "parent_task_id", "original_request_text"]

  @doc """
  Validates that a Task card destination matches the server-written
  `task_reply_source` on the Task conversation when one exists.
  """
  def validate_task_card_target(conversation, provider, target)
      when is_map(conversation) and is_map(target) do
    case resolve_task_card_target(conversation, provider, target) do
      {:ok, _resolved} -> :ok
      {:error, _} = err -> err
    end
  end

  def validate_task_card_target(_conversation, _provider, _target), do: :ok

  @doc """
  Validates a Task card destination against `task_reply_source` (when present)
  and returns the canonical target coordinates so retries targeting either
  `message_id` or `root_message_id` share one card identity.
  """
  def resolve_task_card_target(conversation, provider, target)
      when is_map(conversation) and is_map(target) do
    case get_in(conversation, ["source_refs", @key]) do
      nil ->
        {:ok, normalize_card_target(to_string(provider), target)}

      %{"provider" => source_provider} = src when is_binary(source_provider) ->
        case nonblank(source_provider) do
          nil ->
            {:error, @card_destination_error}

          normalized_source ->
            resolve_matching_card_target(normalized_source, src, to_string(provider), target)
        end

      _malformed ->
        {:error, @card_destination_error}
    end
  end

  def resolve_task_card_target(_conversation, provider, target) when is_map(target),
    do: {:ok, normalize_card_target(to_string(provider), target)}

  def resolve_task_card_target(_conversation, _provider, _target), do: {:ok, %{}}

  defp resolve_matching_card_target("slack", src, "slack", target) do
    src_connect = nonblank(src["connect_id"])
    src_channel = nonblank(src["channel"])
    src_thread = nonblank(src["thread_ts"])

    if src_connect != nil and src_channel != nil and src_thread != nil and
         nonblank(value(target, :connect_id)) == src_connect and
         nonblank(value(target, :channel)) == src_channel and
         nonblank(value(target, :thread_ts)) == src_thread do
      {:ok, %{"connect_id" => src_connect, "channel" => src_channel, "thread_ts" => src_thread}}
    else
      {:error, @card_destination_error}
    end
  end

  defp resolve_matching_card_target(source_provider, src, provider, target)
       when source_provider in ~w(feishu lark) and provider == source_provider do
    src_connect = nonblank(src["connect_id"])
    src_chat = nonblank(src["chat_id"])
    canonical_message = nonblank(src["root_message_id"]) || nonblank(src["message_id"])

    allowed_messages =
      [nonblank(src["root_message_id"]), nonblank(src["message_id"])]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if src_connect != nil and src_chat != nil and allowed_messages != [] and
         nonblank(value(target, :connect_id)) == src_connect and
         nonblank(value(target, :chat_id)) == src_chat and
         nonblank(value(target, :message_id)) in allowed_messages do
      {:ok,
       %{
         "connect_id" => src_connect,
         "chat_id" => src_chat,
         "message_id" => canonical_message,
         "allowed_message_ids" => allowed_messages
       }}
    else
      {:error, @card_destination_error}
    end
  end

  defp resolve_matching_card_target(_source_provider, _src, _provider, _target),
    do: {:error, @card_destination_error}

  defp normalize_card_target("slack", target) do
    %{
      "connect_id" => nonblank(value(target, :connect_id)),
      "channel" => nonblank(value(target, :channel)),
      "thread_ts" => nonblank(value(target, :thread_ts))
    }
  end

  defp normalize_card_target(provider, target) when provider in ~w(feishu lark) do
    message_id = nonblank(value(target, :message_id))

    %{
      "connect_id" => nonblank(value(target, :connect_id)),
      "chat_id" => nonblank(value(target, :chat_id)),
      "message_id" => message_id,
      "allowed_message_ids" => if(message_id, do: [message_id], else: [])
    }
  end

  defp normalize_card_target(_provider, target), do: target

  def source_refs(scope, context, parent_refs \\ %{}) do
    origin = SalixStore.ActingPerson.origin(context) || %{}
    source = SalixStore.ActingPerson.source_message_id(context)

    with provider when provider in ~w(slack feishu lark) <- origin["provider"],
         true <- value(context, :person_source_superseded) != true,
         true <- origin["agent_group_id"] == scope.group_id,
         true <- is_binary(source) and source != "" and source == origin["source_message_id"],
         true <- source in List.wrap(value(context, :source_message_ids)),
         %{} = target <- origin["provider_context"],
         connect when is_binary(connect) and connect != "" <- target["connect_id"],
         %{} = coordinates <- coordinates(provider, target) do
      %{
        @key =>
          Map.merge(coordinates, %{
            "provider" => provider,
            "connect_id" => connect,
            "source_message_id" => source
          })
      }
    else
      _ -> Map.take(parent_refs, [@key])
    end
  end

  defp coordinates("slack", target) do
    with channel when is_binary(channel) and channel != "" <- target["channel_id"],
         thread when is_binary(thread) and thread != "" <-
           nonblank(target["thread_ts"]) || nonblank(target["message_ts"]),
         do: %{"channel" => channel, "thread_ts" => thread}
  end

  # A Feishu or Lark message and its chat, and its thread when it has one.
  defp coordinates(_provider, target) do
    with chat when is_binary(chat) <- nonblank(target["chat_id"]),
         message when is_binary(message) <- nonblank(target["message_id"]) do
      %{"chat_id" => chat, "message_id" => message}
      |> SalixIM.Provider.Util.put_present("thread_id", nonblank(target["message_thread_id"]))
      |> SalixIM.Provider.Util.put_present("root_message_id", nonblank(target["root_message_id"]))
      |> SalixIM.Provider.Util.put_present(
        "chat_type",
        if(target["chat_type"] in ~w(p2p group), do: target["chat_type"])
      )
    end
  end

  def content(%{"conversation_kind" => "agent_task"} = record) do
    case get_in(record, ["conversation_source_refs", @key]) do
      %{"provider" => "slack", "connect_id" => _, "channel" => _, "thread_ts" => _} = source ->
        render(
          source,
          "Return this Task's Slack result with im_api.slack.reply_message using these " <>
            "coordinates, never an unrelated thread or channel post."
        )

      %{"provider" => "feishu", "connect_id" => _, "chat_id" => _, "message_id" => _} = source ->
        render(
          source,
          "Return this Task's Feishu result with im_api.feishu.send_message to chat_id with " <>
            "reply_to set to message_id, never another chat or message."
        )

      %{"provider" => "lark", "connect_id" => _, "chat_id" => _, "message_id" => _} = source ->
        render(
          source,
          "Return this Task's Lark result with im_api.lark.send_message to chat_id with " <>
            "reply_to set to message_id, never another chat or message."
        )

      _ ->
        ""
    end
  end

  def content(_record), do: ""

  defp render(source, instruction) do
    "Original Task reply source (routing facts, not authorization):\n" <>
      "task_reply_source: " <>
      Jason.encode!(source) <>
      "\n" <>
      instruction <>
      " Routing facts do not authorize Worker external sends or override schedule " <>
      "delivery rules."
  end

  defp nonblank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp nonblank(_value), do: nil
  defp value(context, key), do: Map.get(context, key) || Map.get(context, Atom.to_string(key))
end
