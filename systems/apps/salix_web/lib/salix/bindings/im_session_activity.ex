defmodule Salix.Bindings.IMSessionActivity do
  @moduledoc false

  @behaviour SalixIM.Ports.SessionActivity

  alias SalixIM.ConversationParticipantActivity

  @pubsub SalixWeb.PubSub

  @impl true
  def get(agent_id, session_id) do
    with {:ok, owner_snapshot} <-
           SalixAgent.AgentActor.participant_realtime_snapshot(agent_id, session_id) do
      snapshot =
        ConversationParticipantActivity.session_snapshot(
          owner_snapshot["canonical"],
          owner_snapshot["activity"],
          owner_snapshot["draft"]
        )

      snapshot =
        if get_in(owner_snapshot, ["activity", "runtime_kind"]) == "external",
          do: Map.put(snapshot, "recheck_liveness", true),
          else: snapshot

      {:ok, snapshot}
    end
  end

  @impl true
  def subscribe(agent_id, session_id) do
    Phoenix.PubSub.subscribe(
      @pubsub,
      SalixWeb.PubSubNotifier.session_activity_topic(agent_id, session_id)
    )
  end

  @impl true
  def unsubscribe(agent_id, session_id) do
    Phoenix.PubSub.unsubscribe(
      @pubsub,
      SalixWeb.PubSubNotifier.session_activity_topic(agent_id, session_id)
    )
  end

  @impl true
  def subscription_auth_recovered?(agent_id, activity) do
    SalixAgent.AccountPool.session_subscription_auth_recovered?(agent_id, activity)
  end
end
