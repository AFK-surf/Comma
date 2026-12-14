defmodule SalixWeb.OAuthEgressProxy.Limiter do
  @moduledoc """
  Supervised in-flight concurrency limiter for `SalixWeb.OAuthEgressProxy`.

  Enforces three bounded tiers:
    * global total (`:oauth_egress_proxy_max_inflight_total`, default 64)
    * per-tenant (`:oauth_egress_proxy_max_inflight_per_tenant`, default 16)
    * per-connection (`:oauth_egress_proxy_max_inflight_per_connection`, default 4)

  Each acquired slot monitors the caller process via `SystemsRuntime.Proc.monitor/1`.
  Normal completion calls `release/1` in `try ... after`, and abrupt process
  termination (such as an HTTP/2 `RST_STREAM` or `:kill`) automatically reclaims
  all three tier counters via `:DOWN` so slots can never leak permanently.
  """

  use GenServer

  @default_max_inflight_total 64
  @default_max_inflight_per_tenant 16
  @default_max_inflight_per_connection 4

  @doc "Start the supervised concurrency limiter."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    SystemsRuntime.Server.start_link(__MODULE__, :ok, name: name)
  end

  @doc "Acquire one in-flight slot for `{tenant_id, connection_id}`."
  @spec acquire(String.t(), String.t(), GenServer.server()) ::
          {:ok, reference()} | {:error, :too_many_requests}
  def acquire(tenant_id, connection_id, server \\ __MODULE__)
      when is_binary(tenant_id) and is_binary(connection_id) do
    SystemsRuntime.Server.call(server, {:acquire, tenant_id, connection_id})
  end

  @doc "Release a previously acquired slot (idempotent)."
  @spec release(reference(), GenServer.server()) :: :ok
  def release(ref, server \\ __MODULE__) when is_reference(ref) do
    SystemsRuntime.Server.call(server, {:release, ref})
  end

  @doc false
  @spec reset_for_test(GenServer.server()) :: :ok
  def reset_for_test(server \\ __MODULE__) do
    SystemsRuntime.Server.call(server, :reset_for_test)
  end

  @impl true
  def init(:ok) do
    {:ok, %{total: 0, tenants: %{}, connections: %{}, monitors: %{}}}
  end

  @impl true
  def handle_call({:acquire, tenant_id, connection_id}, {caller_pid, _tag}, state) do
    tenant_count = Map.get(state.tenants, tenant_id, 0)
    conn_count = Map.get(state.connections, connection_id, 0)

    if state.total < max_inflight_total() and
         tenant_count < max_inflight_per_tenant() and
         conn_count < max_inflight_per_connection() do
      ref = SystemsRuntime.Proc.monitor(caller_pid)

      new_state = %{
        total: state.total + 1,
        tenants: Map.put(state.tenants, tenant_id, tenant_count + 1),
        connections: Map.put(state.connections, connection_id, conn_count + 1),
        monitors: Map.put(state.monitors, ref, {tenant_id, connection_id})
      }

      {:reply, {:ok, ref}, new_state}
    else
      {:reply, {:error, :too_many_requests}, state}
    end
  end

  @impl true
  def handle_call({:release, ref}, _from, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _monitors} ->
        {:reply, :ok, state}

      {{tenant_id, connection_id}, monitors} ->
        SystemsRuntime.Proc.demonitor(ref, [:flush])
        {:reply, :ok, decrement(state, monitors, tenant_id, connection_id)}
    end
  end

  @impl true
  def handle_call(:reset_for_test, _from, state) do
    Enum.each(Map.keys(state.monitors), fn ref ->
      SystemsRuntime.Proc.demonitor(ref, [:flush])
    end)

    {:reply, :ok, %{total: 0, tenants: %{}, connections: %{}, monitors: %{}}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _monitors} ->
        {:noreply, state}

      {{tenant_id, connection_id}, monitors} ->
        {:noreply, decrement(state, monitors, tenant_id, connection_id)}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp decrement(state, monitors, tenant_id, connection_id) do
    %{
      total: max(state.total - 1, 0),
      tenants: decrement_map(state.tenants, tenant_id),
      connections: decrement_map(state.connections, connection_id),
      monitors: monitors
    }
  end

  defp decrement_map(map, key) do
    case Map.get(map, key, 0) do
      n when n > 1 -> Map.put(map, key, n - 1)
      _ -> Map.delete(map, key)
    end
  end

  defp max_inflight_total do
    env_positive(:oauth_egress_proxy_max_inflight_total, @default_max_inflight_total)
  end

  defp max_inflight_per_tenant do
    env_positive(:oauth_egress_proxy_max_inflight_per_tenant, @default_max_inflight_per_tenant)
  end

  defp max_inflight_per_connection do
    env_positive(
      :oauth_egress_proxy_max_inflight_per_connection,
      @default_max_inflight_per_connection
    )
  end

  defp env_positive(key, default) do
    case SystemsRuntime.get_env(:salix_web, key, default) do
      n when is_integer(n) and n > 0 -> n
      _ -> default
    end
  end
end
