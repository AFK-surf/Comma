defmodule CommaWeb.AgentTelegramInteraction do
  @moduledoc false
  @behaviour SalixAgent.TelegramInteraction
  alias SalixIM.{GroupDirectory, TelegramInteractions}
  alias CommaWeb.TelegramBot

  @impl true
  def capabilities(ctx) do
    # A Telegram person of the activation a prompt could bind to.
    origin =
      Enum.find(
        List.wrap(ctx[:trusted_origins]) ++ List.wrap(SalixStore.ActingPerson.origin(ctx)),
        %{},
        fn origin ->
          is_map(origin) and origin["provider"] == "telegram" and
            origin["source_actor_type"] == "provider_user"
        end
      )

    destination = origin["provider_context"] || %{}

    with "router" <- ctx[:role],
         "provider_user" <- origin["source_actor_type"],
         {:ok, facts} <- GroupDirectory.scope_for_agent(ctx[:agent_id]),
         true <- facts.agent["router_session_id"] == ctx[:session_id],
         scope <-
           Map.merge(destination, %{"group_id" => facts.group_id, "agent_id" => ctx[:agent_id]}),
         {:ok, _} <- TelegramInteractions.active_connect(scope),
         {:ok, info} <- TelegramBot.get_webhook_info(),
         true <- info["url"] == TelegramBot.webhook_url(),
         true <-
           Enum.all?(["message", "callback_query"], &(&1 in (info["allowed_updates"] || []))) do
      %{"question" => true, "permission" => true, "oauth" => true}
    else
      _ -> %{}
    end
  end

  @impl true
  def request(_scope, "location", _args, _call_id),
    do: {:error, :location_request_unavailable}

  def request(scope, type, args, call_id) do
    with {:ok, facts} <- GroupDirectory.scope_for_agent(scope["agent_id"]),
         true <- facts.agent["router_session_id"] == scope["session_id"] do
      TelegramInteractions.request(
        Map.put(scope, "group_id", facts.group_id),
        type,
        args,
        call_id
      )
    else
      _ -> {:error, :unauthorized_source}
    end
  end
end
