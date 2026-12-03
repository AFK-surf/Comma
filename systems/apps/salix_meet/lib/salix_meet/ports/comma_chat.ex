defmodule SalixMeet.Ports.CommaChat do
  @moduledoc false

  @callback post(
              group_id :: String.t(),
              conversation_id :: String.t(),
              agent_id :: String.t(),
              idempotency_key :: String.t(),
              content :: String.t() | [map()]
            ) :: {:ok, map()} | {:error, term()}

  @callback personal_settings(group_id :: String.t(), user_id :: String.t() | nil) ::
              {:ok, map()} | :none | {:error, term()}

  @callback ensure_meeting_task(group_id :: String.t(), attrs :: map()) ::
              {:ok, String.t() | nil} | {:error, term()}

  @callback sync_live_status(group_id :: String.t(), state :: map(), phase :: String.t()) :: :ok

  @callback publish_artifacts(meeting_id :: String.t(), state :: map(), artifacts :: map()) ::
              {:ok, [map()]} | {:error, term()}

  @callback post_channel_reply(
              group_id :: String.t(),
              channel_origin :: map(),
              agent_id :: String.t(),
              kind :: atom(),
              text :: String.t()
            ) :: {:ok, map()} | {:error, term()}

  @optional_callbacks personal_settings: 2,
                      ensure_meeting_task: 2,
                      sync_live_status: 3,
                      publish_artifacts: 3,
                      post_channel_reply: 5

  def post(group_id, conversation_id, agent_id, idempotency_key, content),
    do: impl().post(group_id, conversation_id, agent_id, idempotency_key, content)

  def personal_settings(group_id, user_id \\ nil) do
    mod = impl()

    if Code.ensure_loaded?(mod) and function_exported?(mod, :personal_settings, 2),
      do: mod.personal_settings(group_id, user_id),
      else: :none
  end

  def ensure_meeting_task(group_id, attrs) do
    mod = impl()

    if Code.ensure_loaded?(mod) and function_exported?(mod, :ensure_meeting_task, 2),
      do: mod.ensure_meeting_task(group_id, attrs),
      else: {:ok, nil}
  end

  def sync_live_status(group_id, state, phase) do
    mod = impl()

    if Code.ensure_loaded?(mod) and function_exported?(mod, :sync_live_status, 3),
      do: mod.sync_live_status(group_id, state, phase),
      else: :ok
  end

  def publish_artifacts(meeting_id, state, artifacts) do
    mod = impl()

    if Code.ensure_loaded?(mod) and function_exported?(mod, :publish_artifacts, 3),
      do: mod.publish_artifacts(meeting_id, state, artifacts),
      else: {:ok, []}
  end

  def post_channel_reply(group_id, channel_origin, agent_id, kind, text) do
    mod = impl()

    if Code.ensure_loaded?(mod) and function_exported?(mod, :post_channel_reply, 5) do
      mod.post_channel_reply(group_id, channel_origin, agent_id, kind, text)
    else
      __MODULE__.Conversation.post_channel_reply(group_id, channel_origin, agent_id, kind, text)
    end
  end

  defp impl, do: SystemsRuntime.get_env(:salix_meet, :comma_chat_mod, __MODULE__.Conversation)

  defmodule Conversation do
    @moduledoc false
    @behaviour SalixMeet.Ports.CommaChat

    @impl true
    def post(group_id, conversation_id, agent_id, idempotency_key, content) do
      SalixIM.ConversationServer.append_group_conversation_agent_message(
        group_id,
        conversation_id,
        agent_id,
        %{
          "content" => content,
          "client_request_id" => idempotency_key,
          "delivery_filter" => %{"participant_ids" => []}
        }
      )
    end

    @impl true
    def post_channel_reply(group_id, channel_origin, agent_id, kind, text)
        when is_binary(group_id) and is_map(channel_origin) and is_binary(text) do
      provider = trim(channel_origin["provider"])
      connect_id = trim(channel_origin["connect_id"])
      chat_id = trim(channel_origin["chat_id"])

      with true <- provider in ["telegram", "signal"] || {:error, :unsupported_channel},
           true <- (connect_id != "" and chat_id != "") || {:error, :invalid_channel_origin},
           {:ok, connect} <-
             SalixIM.ProviderConnects.get_active_connect_by_id(group_id, connect_id, provider) do
        dispatch_channel_reply(provider, agent_id, connect, channel_origin, kind, text)
      end
    end

    def post_channel_reply(_group_id, _channel_origin, _agent_id, _kind, _text),
      do: {:error, :invalid_channel_origin}

    defp dispatch_channel_reply("telegram", agent_id, connect, channel_origin, kind, text) do
      params =
        %{
          "chat_id" => trim(channel_origin["chat_id"]),
          "text" => text,
          "text_format" => "markdown"
        }
        |> maybe_put("message_thread_id", trim(channel_origin["message_thread_id"]))
        |> maybe_put(
          "reply_to_message_id",
          if(kind == :joining, do: trim(channel_origin["message_id"]), else: "")
        )

      SalixIM.Provider.Telegram.call(agent_id, connect, "telegram.send_message", params)
    end

    defp dispatch_channel_reply("signal", agent_id, connect, channel_origin, _kind, text) do
      SalixIM.Provider.Signal.call(agent_id, connect, "signal.send_message", %{
        "chat_id" => trim(channel_origin["chat_id"]),
        "text" => text
      })
    end

    defp maybe_put(map, _key, ""), do: map
    defp maybe_put(map, key, value), do: Map.put(map, key, value)

    defp trim(nil), do: ""
    defp trim(value) when is_binary(value), do: String.trim(value)
    defp trim(value), do: value |> to_string() |> String.trim()
  end
end
