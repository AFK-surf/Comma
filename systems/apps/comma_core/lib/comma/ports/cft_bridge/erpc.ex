defmodule Comma.Ports.CftBridge.Erpc do
  @moduledoc """
  Local-first + `:erpc` adapter for `Comma.Ports.CftBridge`.

  Targets `BridgeForTeams.TeamWorkspaceBridge` by runtime module name (zero
  compile-time dependency on `bridge_for_teams_*`). When `BridgeForTeams.Repo`
  runs on the current node (unified deployment), calls it locally; otherwise
  discovers a peer node running `:bridge_for_teams_core` via `Node.list(:visible)`
  within a single bounded request deadline and invokes via `:erpc.call/5`.
  Returns `{:error, :bft_subsystem_unavailable}` if no BFT node is reachable or
  if local/remote dispatch raises or times out.
  """

  @behaviour Comma.Ports.CftBridge

  @target_mod :"Elixir.BridgeForTeams.TeamWorkspaceBridge"
  @bft_repo :"Elixir.BridgeForTeams.Repo"
  @default_timeout 15_000
  @probe_timeout 1_500

  @impl true
  def claim_pending_bindings(comma_user_id, verified_email),
    do: rpc(:claim_pending_bindings, [comma_user_id, verified_email])

  @impl true
  def list_pending_invitations(comma_user_id),
    do: rpc(:list_pending_invitations, [comma_user_id])

  @impl true
  def accept_member_binding(params),
    do: rpc(:accept_member_binding, [params])

  @impl true
  def decline_member_binding(params),
    do: rpc(:decline_member_binding, [params])

  @impl true
  def notify_member_account_deleted(params),
    do: rpc(:notify_member_account_deleted, [params])

  @impl true
  def resolve_member_binding(params),
    do: rpc(:resolve_member_binding, [params])

  @impl true
  def verify_receipt_delivery(params),
    do: rpc(:verify_receipt_delivery, [params])

  @impl true
  def list_active_org_bindings(org_id),
    do: rpc(:list_active_org_bindings, [org_id])

  @impl true
  def list_accessible_swarms(org_id, bft_user_id),
    do: rpc(:list_accessible_swarms, [org_id, bft_user_id])

  @impl true
  def send_to_swarm(org_id, bft_user_id, swarm_id, payload),
    do: rpc(:send_to_swarm, [org_id, bft_user_id, swarm_id, payload])

  defp rpc(fun, args) do
    total_timeout =
      SystemsRuntime.get_env(:comma_core, :cft_bridge_rpc_timeout_ms, @default_timeout)

    deadline_ms = SystemsClock.monotonic_time(:millisecond) + max(total_timeout, 1)

    cond do
      local_bft_available?(fun, length(args)) ->
        call_local(fun, args, deadline_ms)

      peer = pick_bft_node(deadline_ms) ->
        call_peer(peer, fun, args, deadline_ms)

      true ->
        {:error, :bft_subsystem_unavailable}
    end
  end

  defp local_bft_available?(fun, arity) do
    SystemsRuntime.Proc.whereis(@bft_repo) != nil and
      Code.ensure_loaded?(@target_mod) and
      function_exported?(@target_mod, fun, arity)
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
          # Fail closed when Comma.TaskSupervisor is not running: never run an unbounded local apply.
          {:error, :bft_subsystem_unavailable}
      end
    end
  rescue
    _ -> {:error, :bft_subsystem_unavailable}
  catch
    _, _ -> {:error, :bft_subsystem_unavailable}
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
        _ -> {:error, :bft_subsystem_unavailable}
      catch
        _, _ -> {:error, :bft_subsystem_unavailable}
      end
    end
  end
end
