defmodule Comma.Ports.CmftControl do
  @moduledoc """
  Narrow runtime port from `comma_core` / `comma_web` to `BridgeForTeams.Cmft`.

  Uses local-first bounded dispatch through `Comma.TaskSupervisor` (matching
  `Comma.Ports.CftBridge.Erpc`) when `BridgeForTeams.Repo` is running on the
  current node, falling back to ETS-cached peer discovery + bounded `:erpc.call/5`
  to a visible peer node running `:bridge_for_teams_core`. Keeps zero compile-time
  dependency on `bridge_for_teams_*`.

  Hot-path isolation (`resolve_cmft_project/1`):
  - Backed by ETS (`Comma.Ports.CmftControl.Cache`, zero `:persistent_term.put`
    global GC) and kept immediately coherent across cluster nodes via
    `SalixStore.Stations.Events.cmft_mode_topic/0`.
  - Pure-Comma deployments (no local or peer `BridgeForTeams.Repo`) return
    `{:ok, :cloud}` with zero DB/RPC traffic.
  - On BFT refresh/RPC failure, **only** groups in `:last_known_cmft_groups`
    fail closed (`{:error, :cft_unavailable}`); all other groups (including all
    Comma personal workspaces and cloud CFT Swarms) continue on `:cloud` with
    zero blast radius.
  """

  alias Comma.Ports.CmftControl.Cache

  @target_mod :"Elixir.BridgeForTeams.Cmft"
  @bft_repo :"Elixir.BridgeForTeams.Repo"
  @default_timeout 15_000
  @default_hot_path_timeout_ms 300
  @default_refresh_rpc_timeout_ms 5_000
  @probe_timeout 1_500
  @default_cache_ttl_ms 5_000
  @peer_cache_ttl_ms 5_000

  # ── Projects & Sandboxes ───────────────────────────────────────────────

  def list_projects(opts \\ []), do: rpc(:list_projects, [opts])

  def get_project_status(project_ref, opts \\ []),
    do: rpc(:get_project_status, [project_ref, opts])

  def eligible_station_ids(project_id, opts \\ []),
    do: rpc(:eligible_station_ids, [project_id, opts])

  def set_execution_mode(project_ref, mode, opts \\ []) do
    result = rpc(:set_execution_mode, [project_ref, mode, opts])

    case result do
      {:ok, %{"salix_group_id" => group_id, "execution_mode" => updated_mode}}
      when is_binary(group_id) and updated_mode in ["cloud", "cmft"] ->
        Cache.apply_mode_change(group_id, updated_mode)

      _ ->
        :ok
    end

    result
  end

  def create_sandbox(project_ref, attrs \\ %{}), do: rpc(:create_sandbox, [project_ref, attrs])
  def start_sandbox(sandbox_id, opts \\ []), do: rpc(:start_sandbox, [sandbox_id, opts])
  def stop_sandbox(sandbox_id), do: rpc(:stop_sandbox, [sandbox_id])
  def restart_sandbox(sandbox_id, opts \\ []), do: rpc(:restart_sandbox, [sandbox_id, opts])
  def sync_sandbox(sandbox_id), do: rpc(:sync_sandbox, [sandbox_id])
  def delete_sandbox(sandbox_id), do: rpc(:delete_sandbox, [sandbox_id])

  # ── Subscription Pools & Accounts ──────────────────────────────────────

  def list_pools(opts \\ []), do: rpc(:list_pools, [opts])
  def create_pool(attrs), do: rpc(:create_pool, [attrs])
  def update_pool(pool_id, attrs), do: rpc(:update_pool, [pool_id, attrs])
  def delete_pool(pool_id), do: rpc(:delete_pool, [pool_id])
  def add_account(pool_id, attrs), do: rpc(:add_account, [pool_id, attrs])
  def update_account(account_id, attrs), do: rpc(:update_account, [account_id, attrs])
  def delete_account(account_id), do: rpc(:delete_account, [account_id])
  def assign_account(account_id, sandbox_id), do: rpc(:assign_account, [account_id, sandbox_id])
  def refresh_account(account_id), do: rpc(:refresh_account, [account_id])

  # ── Enrollment & Station Lifecycle ─────────────────────────────────────

  def consume_enroll_token(tenant_id, group_id, token_id, secret),
    do: rpc(:consume_enroll_token, [tenant_id, group_id, token_id, secret])

  def register_managed_station(sandbox_id, station_id),
    do: rpc(:register_managed_station, [sandbox_id, station_id])

  def unregister_managed_station(station_id),
    do: rpc(:unregister_managed_station, [station_id])

  def unregister_managed_station_outside_group(station_id, group_id),
    do: rpc(:unregister_managed_station_outside_group, [station_id, group_id])

  def is_managed_station?(station_id) do
    case rpc(:is_managed_station?, [station_id]) do
      true -> true
      _ -> false
    end
  end

  # ── Monoid v3 Primitives ───────────────────────────────────────────────

  def managed_profiles_frame(station_id) do
    case rpc(:managed_profiles_frame, [station_id]) do
      {:ok, frame} -> {:ok, frame}
      _ -> :not_managed
    end
  end

  def record_managed_profiles_status(station_id, payload),
    do: rpc(:record_managed_profiles_status, [station_id, payload])

  def managed_mcp_servers_frame(station_id, origin \\ nil) do
    case rpc(:managed_mcp_servers_frame, [station_id, origin]) do
      {:ok, frame} -> {:ok, frame}
      _ -> :not_managed
    end
  end

  def station_mcp_context(station_id),
    do: rpc(:station_mcp_context, [station_id])

  @doc """
  Resolves whether `salix_group_id` belongs to an active CFT Project in `"cmft"`
  mode.

  - Zero per-message PG queries for non-CMFT groups (ETS lookup).
  - Zero blast radius on BFT failure: only groups previously known to be in
    `"cmft"` mode fail closed with `{:error, :cft_unavailable}`; all other
    groups (including Comma personal workspaces) continue on `{:ok, :cloud}`.
  """
  def resolve_cmft_project(salix_group_id) when is_binary(salix_group_id) do
    if not bft_present?() do
      if Cache.last_known_member?(salix_group_id),
        do: {:error, :cft_unavailable},
        else: {:ok, :cloud}
    else
      case cached_cmft_group_ids() do
        {:ok, group_set} ->
          if MapSet.member?(group_set, salix_group_id) do
            do_resolve_cmft_project(salix_group_id)
          else
            {:ok, :cloud}
          end

        {:error, _reason} ->
          # Zero blast radius: only fail closed for groups known to be in cmft mode.
          if Cache.last_known_member?(salix_group_id),
            do: {:error, :cft_unavailable},
            else: {:ok, :cloud}
      end
    end
  end

  def resolve_cmft_project(_), do: {:ok, :cloud}

  @doc """
  Whether an agent of `role` in `salix_group_id` ran on the group's CMFT
  machine when this node last knew, from its ETS cache alone (no database or
  RPC): the group in `"cmft"` mode and, in a `workers_only` workspace, not
  the Router. Unknown answers false. A hint for work that only prepares a
  cloud round, never a routing decision (`resolve_cmft_project/1` decides).
  """
  def runs_on_cmft_cached?(salix_group_id, role) when is_binary(salix_group_id) do
    member? =
      case Cache.get_groups(SystemsClock.monotonic_time(:millisecond)) do
        {:hit, group_set} -> MapSet.member?(group_set, salix_group_id)
        :miss -> Cache.last_known_member?(salix_group_id)
      end

    member? and
      case Cache.workspace_mode(salix_group_id) do
        {:ok, "workers_only"} -> role != "router"
        {:ok, _full} -> true
        :miss -> false
      end
  end

  def runs_on_cmft_cached?(_group_id, _role), do: false

  def invalidate_cmft_group_cache do
    Cache.invalidate()
  end

  def record_channel_thread(thread_key, project_id, salix_group_id, attrs),
    do: rpc(:record_channel_thread, [thread_key, project_id, salix_group_id, attrs])

  def authorize_channel_outbound(station_id, thread_key),
    do: rpc(:authorize_channel_outbound, [station_id, thread_key])

  # ── CMFT v2: workspace binding, affinity, usage ────────────────────────

  def project_mcp_context(project_id, device_id),
    do: rpc(:project_mcp_context, [project_id, device_id])

  @doc "See `BridgeForTeams.Cmft.claim_request_thread/4`."
  def claim_request_thread(thread_key, project_id, salix_group_id, attrs),
    do: rpc(:claim_request_thread, [thread_key, project_id, salix_group_id, attrs])

  @doc "See `BridgeForTeams.Cmft.swarm_request_binding/2`."
  def swarm_request_binding(project_id, thread_key),
    do: rpc(:swarm_request_binding, [project_id, thread_key])

  def thread_affinity(thread_key, project_id),
    do: rpc(:thread_affinity, [thread_key, project_id])

  @doc "See `BridgeForTeams.Cmft.channel_thread_source/2`."
  def channel_thread_source(thread_key, project_id),
    do: rpc(:channel_thread_source, [thread_key, project_id])

  def bind_workspace(project_ref, device_id, mode),
    do: rpc(:bind_workspace, [project_ref, device_id, mode])

  def set_workspace_mode(project_ref, mode), do: rpc(:set_workspace_mode, [project_ref, mode])

  def unbind_workspace(project_ref), do: rpc(:unbind_workspace, [project_ref])

  def record_turn_usage(project_id, reported_by, attrs),
    do: rpc(:record_turn_usage, [project_id, reported_by, attrs])

  def usage_summary(project_id, since), do: rpc(:usage_summary, [project_id, since])

  # ── Cache Helpers ──────────────────────────────────────────────────────

  defp do_resolve_cmft_project(salix_group_id) do
    rpc_timeout =
      SystemsRuntime.get_env(:comma_core, :cmft_control_rpc_timeout_ms, @default_timeout)

    timeout =
      if rpc_timeout <= 0,
        do: 0,
        else: min(rpc_timeout, max(hot_path_timeout_ms(), 2_000))

    case rpc(:resolve_cmft_project, [salix_group_id], timeout) do
      {:ok, {:cmft, ctx}} ->
        Cache.note_workspace_mode(salix_group_id, ctx[:cmft_workspace_mode])
        {:ok, {:cmft, ctx}}

      {:ok, :cloud} ->
        {:ok, :cloud}

      {:error, _} ->
        {:error, :cft_unavailable}

      _ ->
        {:error, :cft_unavailable}
    end
  end

  defp cached_cmft_group_ids do
    ttl = SystemsRuntime.get_env(:comma_core, :cmft_group_cache_ttl_ms, @default_cache_ttl_ms)
    now = SystemsClock.monotonic_time(:millisecond)

    case if(ttl > 0, do: Cache.get_groups(now), else: :miss) do
      {:hit, group_set} ->
        {:ok, group_set}

      :miss ->
        hot_timeout = hot_path_timeout_ms()

        fetch_fn = fn ->
          case SystemsRuntime.get_env(:comma_core, :cmft_active_groups_fetcher) do
            fun when is_function(fun, 0) ->
              fun.()

            _ ->
              refresh_timeout =
                SystemsRuntime.get_env(
                  :comma_core,
                  :cmft_refresh_rpc_timeout_ms,
                  @default_refresh_rpc_timeout_ms
                )

              rpc(:active_cmft_group_ids, [], refresh_timeout)
          end
        end

        Cache.ensure_fresh(fetch_fn, ttl, hot_timeout)
    end
  end

  defp hot_path_timeout_ms do
    hot =
      SystemsRuntime.get_env(
        :comma_core,
        :cmft_hot_path_rpc_timeout_ms,
        @default_hot_path_timeout_ms
      )

    rpc_timeout =
      SystemsRuntime.get_env(:comma_core, :cmft_control_rpc_timeout_ms, @default_timeout)

    min(max(hot, 0), max(rpc_timeout, 0))
  end

  defp bft_present? do
    local_ready?() or cached_bft_node() != nil
  end

  # ── Bounded Transport (aligned with Comma.Ports.CftBridge.Erpc) ────────

  defp rpc(fun, args) do
    total_timeout =
      SystemsRuntime.get_env(:comma_core, :cmft_control_rpc_timeout_ms, @default_timeout)

    rpc(fun, args, total_timeout)
  end

  defp rpc(fun, args, total_timeout) do
    deadline_ms = SystemsClock.monotonic_time(:millisecond) + max(total_timeout, 0)

    cond do
      local_ready?(fun, length(args)) ->
        call_local(fun, args, deadline_ms)

      peer = cached_bft_node(deadline_ms) ->
        call_peer(peer, fun, args, deadline_ms)

      true ->
        {:error, :bft_subsystem_unavailable}
    end
  end

  defp local_ready? do
    Code.ensure_loaded?(@target_mod) and SystemsRuntime.Proc.whereis(@bft_repo) != nil
  end

  defp local_ready?(fun, arity) do
    local_ready?() and function_exported?(@target_mod, fun, arity)
  end

  defp call_local(fun, args, deadline_ms) do
    remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :bft_subsystem_unavailable}
    else
      case SystemsRuntime.Proc.whereis(Comma.TaskSupervisor) do
        pid when is_pid(pid) ->
          task =
            SystemsRuntime.TaskSupervisor.async_nolink(Comma.TaskSupervisor, fn ->
              apply(@target_mod, fun, args)
            end)

          case SystemsClock.yield(task, remaining) || Task.shutdown(task, :brutal_kill) do
            {:ok, result} -> result
            _ -> {:error, :bft_subsystem_unavailable}
          end

        _ ->
          {:error, :bft_subsystem_unavailable}
      end
    end
  rescue
    _ -> {:error, :bft_subsystem_unavailable}
  catch
    _, _ -> {:error, :bft_subsystem_unavailable}
  end

  defp cached_bft_node(deadline_ms \\ nil) do
    now = SystemsClock.monotonic_time(:millisecond)

    case Cache.get_peer(now) do
      {:hit, peer} ->
        peer

      :miss ->
        peer = pick_bft_node(deadline_ms || now + @probe_timeout)
        Cache.put_peer(now + @peer_cache_ttl_ms, peer)
        peer
    end
  end

  defp pick_bft_node(deadline_ms) do
    Enum.reduce_while(Node.list(:visible), nil, fn node, nil ->
      remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

      if remaining <= 0 do
        {:halt, nil}
      else
        probe_ms = min(@probe_timeout, remaining)

        present? =
          try do
            :erpc.call(node, Process, :whereis, [@bft_repo], probe_ms) != nil
          rescue
            _ -> false
          catch
            _, _ -> false
          end

        if present?, do: {:halt, node}, else: {:cont, nil}
      end
    end)
  end

  defp call_peer(node, fun, args, deadline_ms) do
    remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :bft_subsystem_unavailable}
    else
      try do
        :erpc.call(node, @target_mod, fun, args, remaining)
      rescue
        _ ->
          Cache.invalidate_peer()
          {:error, :bft_subsystem_unavailable}
      catch
        _, _ ->
          Cache.invalidate_peer()
          {:error, :bft_subsystem_unavailable}
      end
    end
  end
end
