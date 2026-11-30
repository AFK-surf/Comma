defmodule Salix.Bindings.AgentCapabilityRequests do
  @moduledoc false

  @behaviour SalixAgent.CapabilityRequests

  @impl true
  def notify_capability_request(%{"group_id" => group_id, "request_id" => request_id} = request) do
    if SystemsRuntime.Proc.whereis(SalixWeb.PubSub) do
      Phoenix.PubSub.broadcast(
        SalixWeb.PubSub,
        SalixAgent.CapabilityRequests.topic(group_id),
        {:capability_request_event, group_id, request_id}
      )

      notify_requester(request)
    end

    :ok
  end

  def notify_capability_request(_request), do: :ok

  defp notify_requester(%{
         "request_type" => "location",
         "surface_ref" => %{"requester" => requester},
         "group_id" => group_id,
         "tenant_id" => tenant_id,
         "request_id" => request_id
       }) do
    Phoenix.PubSub.broadcast(
      SalixWeb.PubSub,
      SalixAgent.CapabilityRequests.location_requester_topic(requester),
      {:location_request_event, group_id, tenant_id, request_id}
    )
  end

  defp notify_requester(_request), do: :ok
end
