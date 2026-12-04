defmodule Salix.Bindings.AgentMeeting do
  @moduledoc "Trusted-source coordinator for Router-owned manual meeting tools."

  @behaviour SalixAgent.Meetings

  alias SalixIM.{Conversations, ProviderConnects}
  alias SalixMeet.{CommaProvider, ProviderDispatcher}

  @impl true
  def join(group_id, params, tool_context) do
    with :ok <- require_router(group_id, tool_context),
         {:ok, source} <- current_human_source(group_id, tool_context) do
      join_source(group_id, source, params, tool_context)
    end
  end

  @impl true
  def leave(group_id, params, tool_context) do
    with :ok <- require_router(group_id, tool_context),
         {:ok, source} <- current_human_source(group_id, tool_context, allow_task: true) do
      leave_group_meeting(group_id, params, source)
    end
  end

  defp leave_group_meeting(group_id, params, source) do
    requested_id =
      case String.trim(to_string(params["meeting_id"] || "")) do
        "" -> String.trim(to_string(source["task_meeting_id"] || ""))
        id -> id
      end

    case requested_id do
      "" ->
        case active_group_meetings(group_id) do
          {:ok, []} ->
            {:ok, %{"status" => "no_active_meeting"}}

          {:ok, [only]} ->
            SalixMeet.Runtime.leave(group_id, only["meeting_id"])

          {:ok, many} ->
            {:ok,
             %{
               "status" => "ambiguous_active_meetings",
               "meetings" =>
                 Enum.map(many, fn m ->
                   %{
                     "meeting_id" => m["meeting_id"],
                     "title" => m["title"],
                     "meet_url" => m["meet_url"],
                     "status" => m["status"]
                   }
                 end)
             }}

          {:error, _} = error ->
            error
        end

      meeting_id ->
        SalixMeet.Runtime.leave(group_id, meeting_id)
    end
  end

  defp active_group_meetings(group_id) do
    case SalixMeet.list_recent_group_meetings(group_id, limit: 20, deadline_ms: 1_000) do
      {:ok, %{"meetings" => meetings}} ->
        {:ok, Enum.filter(meetings, &SalixMeet.RuntimeEvents.in_call?/1)}

      {:error, _} = error ->
        error
    end
  end

  @impl true
  def personal_bot_enabled?(group_id) when is_binary(group_id) and group_id != "" do
    case SalixMeet.Ports.CommaChat.personal_settings(group_id, nil) do
      {:ok, %{"enabled" => true}} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  def personal_bot_enabled?(_group_id), do: false

  defp join_source(group_id, %{"provider" => "comma"} = source, params, tool_context) do
    with {:ok, group} <- SalixIM.GroupDirectory.get_group(group_id) do
      source
      |> Map.merge(%{
        "tenant_id" => group["tenant_id"],
        "group_id" => group_id,
        "agent_id" => tool_context["agent_id"]
      })
      |> CommaProvider.join_from_router(params)
    end
  end

  defp join_source(group_id, source, params, _tool_context) do
    with {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(
             group_id,
             source["connect_id"],
             source["provider"]
           ) do
      ProviderDispatcher.join_from_router(connect, source, params)
    end
  end

  @impl true
  def get(group_id, params) do
    SalixMeet.get_group_meeting_bounded(group_id, params["meeting_id"], deadline_ms: 1_000)
  end

  @impl true
  def summary_materials(group_id, params, ctx) do
    with :ok <- require_router(group_id, ctx),
         :ok <- Salix.Bindings.RouterMeetingSummary.authorize(group_id, params, ctx),
         {:ok, result, _state} <- SalixMeet.RouterSummary.read(group_id, params) do
      {:ok, result}
    end
  end

  @impl true
  def submit_summary(group_id, params, ctx) do
    with :ok <- require_router(group_id, ctx),
         :ok <- Salix.Bindings.RouterMeetingSummary.authorize(group_id, params, ctx) do
      SalixMeet.RouterSummary.submit(group_id, params)
    end
  end

  defp require_router(group_id, tool_context) do
    if tool_context["role"] == "router" and tool_context["group_id"] == group_id,
      do: :ok,
      else: {:error, :router_current_human_request_required}
  end

  defp current_human_source(group_id, tool_context, opts \\ [])

  defp current_human_source(group_id, tool_context, opts) do
    case SalixStore.ActingPerson.origin(tool_context) do
      %{} = origin -> human_source(group_id, tool_context, origin, opts)
      _nobody -> {:error, :router_current_human_request_required}
    end
  end

  defp human_source(group_id, tool_context, origin, opts) do
    case origin["provider"] do
      provider when provider in ["slack", "feishu", "lark"] ->
        direct_provider_source(group_id, tool_context, origin, provider)

      provider when provider in ["telegram", "signal"] ->
        personal_channel_source(group_id, tool_context, origin, provider)

      "internal" ->
        conversation_source(group_id, origin, opts)

      _ ->
        {:error, :router_current_human_request_required}
    end
  end

  defp personal_channel_source(group_id, tool_context, origin, provider) do
    context = stringify(origin["provider_context"] || %{})

    with true <- origin["agent_group_id"] == group_id,
         true <- origin["source_actor_type"] == "provider_user",
         source_message_id when is_binary(source_message_id) and source_message_id != "" <-
           origin["source_message_id"],
         true <- source_message_id == SalixStore.ActingPerson.source_message_id(tool_context),
         connect_id when is_binary(connect_id) and connect_id != "" <- context["connect_id"],
         true <- human_provider_source?(provider, context),
         :ok <- validate_direct_provider_target(provider, context),
         {:ok, _connect} <-
           ProviderConnects.get_active_connect_by_id(group_id, connect_id, provider) do
      text = to_string(origin["source_text"] || "")

      channel_origin =
        %{
          "provider" => provider,
          "connect_id" => connect_id,
          "chat_id" => context["chat_id"],
          "chat_type" => context["chat_type"],
          "message_id" => context["message_id"],
          "message_thread_id" => context["message_thread_id"]
        }
        |> Enum.filter(fn {_key, value} -> nonblank?(value) end)
        |> Map.new()

      {:ok,
       %{
         "provider" => "comma",
         "message_id" => source_message_id,
         "language" => detect_channel_language(text),
         "text" => text,
         "channel_origin" => channel_origin
       }}
    else
      _ -> {:error, :router_current_human_request_required}
    end
  end

  defp direct_provider_source(group_id, tool_context, origin, provider) do
    context = stringify(origin["provider_context"] || %{})

    with true <- origin["agent_group_id"] == group_id,
         true <- origin["source_actor_type"] == "provider_user",
         source_message_id when is_binary(source_message_id) and source_message_id != "" <-
           origin["source_message_id"],
         true <- source_message_id == SalixStore.ActingPerson.source_message_id(tool_context),
         connect_id when is_binary(connect_id) and connect_id != "" <- context["connect_id"],
         true <- human_provider_source?(provider, context),
         :ok <- validate_direct_provider_target(provider, context) do
      {:ok,
       %{
         "provider" => provider,
         "connect_id" => connect_id,
         "source_message_id" => source_message_id,
         "text" => to_string(origin["source_text"] || ""),
         "metadata" => context
       }}
    else
      _ -> {:error, :router_current_human_request_required}
    end
  end

  defp validate_direct_provider_target("slack", context) do
    if nonblank?(context["channel_id"]) and nonblank?(context["user_id"]),
      do: :ok,
      else: {:error, :invalid_slack_source}
  end

  defp validate_direct_provider_target("feishu", context) do
    if nonblank?(context["chat_id"]) and nonblank?(context["message_id"]),
      do: :ok,
      else: {:error, :invalid_feishu_source}
  end

  defp validate_direct_provider_target("lark", context) do
    if nonblank?(context["chat_id"]) and nonblank?(context["message_id"]),
      do: :ok,
      else: {:error, :invalid_lark_source}
  end

  defp validate_direct_provider_target("telegram", context) do
    if nonblank?(context["chat_id"]) and nonblank?(context["message_id"]),
      do: :ok,
      else: {:error, :invalid_telegram_source}
  end

  defp validate_direct_provider_target("signal", context) do
    if nonblank?(context["chat_id"]) and nonblank?(context["message_id"]),
      do: :ok,
      else: {:error, :invalid_signal_source}
  end

  defp conversation_source(group_id, origin, opts) do
    allowed_kinds =
      if Keyword.get(opts, :allow_task, false),
        do: ["user_chat", "agent_task", "task"],
        else: ["user_chat"]

    with true <- origin["agent_group_id"] == group_id,
         true <- origin["conversation_kind"] in allowed_kinds,
         actor_type when actor_type in ["provider_user", "user"] <- origin["source_actor_type"],
         conversation_id when is_binary(conversation_id) and conversation_id != "" <-
           origin["conversation_id"],
         message_id when is_binary(message_id) and message_id != "" <- origin["message_id"],
         {:ok, message} <-
           Conversations.get_group_conversation_message(group_id, conversation_id, message_id),
         true <- message["actor_type"] == actor_type do
      with {:ok, source} <-
             conversation_message_source(group_id, message, conversation_id, message_id) do
        if origin["conversation_kind"] in ["agent_task", "task"] do
          {:ok, maybe_put_task_meeting_id(source, group_id, conversation_id)}
        else
          {:ok, source}
        end
      end
    else
      _ -> {:error, :router_current_human_request_required}
    end
  end

  defp maybe_put_task_meeting_id(source, group_id, conversation_id) do
    case Conversations.get_group_conversation(group_id, conversation_id) do
      {:ok, %{"metadata" => %{"cloud_meeting" => %{"meeting_id" => id}}}}
      when is_binary(id) and id != "" ->
        Map.put(source, "task_meeting_id", id)

      _ ->
        source
    end
  rescue
    _ -> source
  end

  defp conversation_message_source(
         group_id,
         %{"actor_type" => "user"} = message,
         conversation_id,
         id
       ) do
    metadata = stringify(message["metadata"] || %{})

    if nonblank?(message["user_id"]),
      do:
        {:ok,
         %{
           "provider" => "comma",
           "conversation_id" => conversation_id,
           "message_id" => id,
           "user_id" => message["user_id"],
           "language" => metadata["locale"],
           "text" => content_text(message["content"]),
           "recent_user_texts" =>
             recent_user_texts(group_id, conversation_id, message["user_id"], id)
         }},
      else: {:error, :router_current_human_request_required}
  end

  defp conversation_message_source(_group_id, message, _conversation_id, message_id) do
    with true <- message["actor_type"] == "provider_user",
         metadata = stringify(message["metadata"] || %{}),
         provider when provider in ["slack", "feishu", "lark"] <- metadata["provider"],
         true <- human_provider_source?(provider, metadata),
         connect_id when is_binary(connect_id) and connect_id != "" <- metadata["connect_id"] do
      {:ok,
       %{
         "provider" => provider,
         "connect_id" => connect_id,
         "source_message_id" => message["source_message_id"],
         "message_id" => message_id,
         "text" => content_text(message["content"]),
         "metadata" => metadata
       }}
    else
      _ -> {:error, :router_current_human_request_required}
    end
  end

  @recent_link_window_seconds 900

  defp recent_user_texts(group_id, conversation_id, user_id, current_message_id) do
    cutoff = SystemsClock.system_time(:second) - @recent_link_window_seconds

    case Conversations.list_group_conversation_message_page(group_id, conversation_id, limit: 20) do
      {:ok, %{"messages" => messages}} when is_list(messages) ->
        messages
        |> Enum.filter(fn msg ->
          msg["actor_type"] == "user" and msg["user_id"] == user_id and
            msg["message_id"] != current_message_id and
            within_recent_window?(msg, cutoff)
        end)
        |> Enum.take(-10)
        |> Enum.reverse()
        |> Enum.map(&content_text(&1["content"]))
        |> Enum.reject(&(&1 == ""))

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp within_recent_window?(msg, cutoff) do
    case message_timestamp_seconds(msg) do
      nil -> true
      ts -> ts >= cutoff
    end
  end

  defp message_timestamp_seconds(msg) when is_map(msg) do
    raw = msg["created_at"] || msg["inserted_at"] || msg["timestamp"]

    cond do
      is_integer(raw) and raw > 10_000_000_000 -> div(raw, 1_000)
      is_integer(raw) -> raw
      is_binary(raw) -> parse_iso_timestamp_seconds(raw)
      true -> nil
    end
  end

  defp parse_iso_timestamp_seconds(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt, :second)
      _ -> nil
    end
  end

  defp content_text(content) when is_binary(content), do: content
  defp content_text(%{"text" => text}) when is_binary(text), do: text

  defp content_text(content) when is_list(content),
    do: content |> Enum.map(&content_text/1) |> Enum.reject(&(&1 == "")) |> Enum.join(" ")

  defp content_text(_content), do: ""

  # The general Conversation projection calls provider-originated app messages
  # `provider_user` too. Re-prove the provider's own human-sender fields at the
  # final write-authority gate instead of treating that projection as authority.
  defp human_provider_source?("feishu", metadata),
    do: metadata["sender_type"] == "user" and nonblank?(metadata["sender_open_id"])

  defp human_provider_source?("lark", metadata),
    do: metadata["sender_type"] == "user" and nonblank?(metadata["sender_open_id"])

  defp human_provider_source?("slack", metadata) do
    nonblank?(metadata["user_id"]) and not nonblank?(metadata["bot_id"]) and
      not nonblank?(metadata["app_id"]) and metadata["subtype"] != "bot_message"
  end

  defp human_provider_source?("telegram", metadata) do
    nonblank?(metadata["from_user_id"]) and metadata["from_is_bot"] not in [true, "true"] and
      metadata["app_authored"] not in [true, "true"]
  end

  defp human_provider_source?("signal", metadata) do
    nonblank?(metadata["from_user_id"]) and metadata["app_authored"] not in [true, "true"]
  end

  defp human_provider_source?(_provider, _metadata), do: false

  defp detect_channel_language(text) when is_binary(text) do
    if Regex.match?(~r/\p{Han}/u, text), do: "zh-CN", else: "en"
  end

  defp detect_channel_language(_text), do: "en"

  defp nonblank?(value), do: is_binary(value) and String.trim(value) != ""

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value
end
