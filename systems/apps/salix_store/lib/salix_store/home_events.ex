defmodule SalixStore.HomeEvents do
  @moduledoc """
  Cluster-wide real-time change notifications for Home Spaces and Home Widgets
  over `SalixStore.Stations.PubSub`.

  Scoped by `workspace_id` (the workspace's canonical Salix Group ID).
  Notifications carry lightweight metadata; SSE streams and clients reconcile
  by monotonic revision. Safe no-op when PubSub is not running (e.g. isolated
  unit tests).
  """

  @pubsub SalixStore.Stations.PubSub

  @spec topic(String.t()) :: String.t()
  def topic(workspace_id) when is_binary(workspace_id),
    do: "comma_home_layout:" <> workspace_id

  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(workspace_id) when is_binary(workspace_id) and workspace_id != "" do
    if SystemsRuntime.Proc.whereis(@pubsub) do
      Phoenix.PubSub.subscribe(@pubsub, topic(workspace_id))
    else
      :ok
    end
  end

  def subscribe(_workspace_id), do: :ok

  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(workspace_id) when is_binary(workspace_id) and workspace_id != "" do
    if SystemsRuntime.Proc.whereis(@pubsub) do
      Phoenix.PubSub.unsubscribe(@pubsub, topic(workspace_id))
    else
      :ok
    end
  end

  def unsubscribe(_workspace_id), do: :ok

  @spec broadcast(String.t(), String.t(), map()) :: :ok
  def broadcast(workspace_id, event_type, payload \\ %{})

  def broadcast(workspace_id, event_type, payload)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(event_type) and
             is_map(payload) do
    if SystemsRuntime.Proc.whereis(@pubsub) do
      message =
        payload
        |> Map.put("type", event_type)
        |> Map.put("at", SystemsClock.system_time(:millisecond))

      _ = Phoenix.PubSub.broadcast(@pubsub, topic(workspace_id), {:home_layout_changed, message})
    end

    :ok
  end

  def broadcast(_workspace_id, _event_type, _payload), do: :ok

  @doc """
  Broadcasts a Home layout event only to subscribers on the local node.
  Used when each node serializes its own live snapshot read from a cluster-wide
  invalidation signal so an older snapshot from one node can never overwrite a
  newer state on another node.
  """
  @spec local_broadcast(String.t(), String.t(), map()) :: :ok
  def local_broadcast(workspace_id, event_type, payload \\ %{})

  def local_broadcast(workspace_id, event_type, payload)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(event_type) and
             is_map(payload) do
    if SystemsRuntime.Proc.whereis(@pubsub) do
      message =
        payload
        |> Map.put("type", event_type)
        |> Map.put("at", SystemsClock.system_time(:millisecond))

      _ =
        Phoenix.PubSub.local_broadcast(
          @pubsub,
          topic(workspace_id),
          {:home_layout_changed, message}
        )
    end

    :ok
  end

  def local_broadcast(_workspace_id, _event_type, _payload), do: :ok
end
