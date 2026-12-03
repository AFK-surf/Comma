defmodule BridgeForTeams.Comma.TeamWorkspaceAdapter do
  @moduledoc """
  Production adapter for `BridgeForTeams.Ports.CommaTeamWorkspace`.

  Short-circuits locally when `:comma_core` is running in the same BEAM node
  (avoiding unnecessary cluster-wide `:erpc` probes), and falls back to `:erpc`
  against visible cluster nodes advertising `:comma_core` under a single
  request-level timeout budget. Targets Comma modules by name at runtime so
  `bridge_for_teams_core` has zero compile-time dependency on `comma_core`.

  Never raises on offline/unreachable Comma nodes or local exceptions; returns
  `{:error, :comma_subsystem_unavailable}`.
  """
  @behaviour BridgeForTeams.Ports.CommaTeamWorkspace

  @default_target_mod :"Elixir.Comma.TeamWorkspaces"
  @default_timeout 15_000
  @cap_probe_timeout 1_500

  @impl true
  def provision_member_workspace(%{comma_user_id: comma_user_id} = params)
      when is_binary(comma_user_id) and comma_user_id != "" do
    call(:provision_member_workspace, [params], hint: params[:org_id])
  end

  def provision_member_workspace(_params), do: {:error, :missing_comma_user_id}

  @impl true
  def suspend_member_workspace(%{} = params) do
    call(:suspend_member_workspace, [params], hint: params[:org_id])
  end

  def suspend_member_workspace(_params), do: {:error, :invalid_suspend_params}

  @impl true
  def apply_org_projection(%{org_id: org_id} = params) when is_binary(org_id) do
    call(:apply_org_projection, [params], hint: org_id)
  end

  def apply_org_projection(_params), do: {:error, :invalid_org_projection}

  @impl true
  def personal_dashboard_origins(org_id, project_id, refs) do
    call(:personal_dashboard_origins, [org_id, project_id, refs],
      hint: org_id,
      target_mod: :"Elixir.Comma.SwarmTaskRequests",
      timeout: 500
    )
  end

  @impl true
  def cxo_read_workspace_groups(org_id, org_salix_tenant_id, workspace_ids)
      when is_binary(org_id) and is_binary(org_salix_tenant_id) and is_list(workspace_ids) do
    call(:cxo_read_workspace_groups, [org_id, org_salix_tenant_id, workspace_ids], hint: org_id)
  end

  def cxo_read_workspace_groups(_org_id, _tenant_id, _workspace_ids),
    do: {:error, :invalid_cxo_read_request}

  defp call(fun, args, opts) do
    target_mod =
      opts[:target_mod] ||
        SystemsRuntime.get_env(
          :bridge_for_teams_core,
          :comma_team_workspace_target_mod,
          @default_target_mod
        )

    timeout = Keyword.get(opts, :timeout, @default_timeout)
    deadline_ms = SystemsClock.monotonic_time(:millisecond) + timeout
    hint = Keyword.get(opts, :hint)

    case pick_node(hint, deadline_ms) do
      {:ok, node} when node == node() ->
        remaining = remaining_budget(deadline_ms)

        if remaining > 0 do
          local_apply(target_mod, fun, args, remaining)
        else
          {:error, :comma_subsystem_unavailable}
        end

      {:ok, node} ->
        remaining = remaining_budget(deadline_ms)

        if remaining > 0 do
          remote_apply(node, target_mod, fun, args, remaining)
        else
          {:error, :comma_subsystem_unavailable}
        end

      {:error, :comma_subsystem_unavailable} = err ->
        err
    end
  end

  defp local_apply(mod, fun, args, timeout) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, fun, length(args)) and
         is_pid(Process.whereis(BridgeForTeams.TaskSupervisor)) do
      try do
        task =
          SystemsRuntime.TaskSupervisor.async_nolink(BridgeForTeams.TaskSupervisor, fn ->
            try do
              apply(mod, fun, args)
            rescue
              _ -> {:error, :comma_subsystem_unavailable}
            catch
              _kind, _reason -> {:error, :comma_subsystem_unavailable}
            end
          end)

        case SystemsRuntime.Task.yield(task, SystemsClock.timeout(timeout)) ||
               SystemsRuntime.Task.shutdown(task, :brutal_kill) do
          {:ok, result} -> result
          _ -> {:error, :comma_subsystem_unavailable}
        end
      catch
        _kind, _reason -> {:error, :comma_subsystem_unavailable}
      end
    else
      {:error, :comma_subsystem_unavailable}
    end
  end

  defp remote_apply(node, mod, fun, args, timeout) do
    :erpc.call(node, mod, fun, args, SystemsClock.timeout(timeout))
  catch
    :error, {:erpc, :noconnection} ->
      {:error, :comma_subsystem_unavailable}

    :error, {:erpc, :timeout} ->
      {:error, :comma_subsystem_unavailable}

    :error, {:exception, :undef, _stack} ->
      {:error, :comma_subsystem_unavailable}

    _kind, _reason ->
      {:error, :comma_subsystem_unavailable}
  end

  defp pick_node(hint, deadline_ms) do
    case comma_nodes(deadline_ms) do
      [] ->
        {:error, :comma_subsystem_unavailable}

      nodes ->
        idx =
          if is_nil(hint) do
            SystemsRuntime.Proc.uniform(length(nodes)) - 1
          else
            :erlang.phash2(hint, length(nodes))
          end

        {:ok, Enum.at(nodes, idx)}
    end
  end

  defp comma_nodes(deadline_ms) do
    case SystemsRuntime.get_env(:bridge_for_teams_core, :comma_nodes_override) do
      nodes when is_list(nodes) ->
        Enum.sort(nodes)

      _ ->
        if local_comma_started?() do
          [Node.self()]
        else
          Node.list(:visible)
          |> Enum.filter(&remote_comma_node?(&1, deadline_ms))
          |> Enum.uniq()
          |> Enum.sort()
        end
    end
  end

  defp local_comma_started? do
    Application.started_applications()
    |> Enum.any?(fn {app, _desc, _vsn} -> app == :comma_core end)
  end

  defp remote_comma_node?(node, deadline_ms) do
    budget = min(@cap_probe_timeout, remaining_budget(deadline_ms))

    if budget <= 0 do
      false
    else
      case :erpc.call(node, :application, :which_applications, [], SystemsClock.timeout(budget)) do
        apps when is_list(apps) ->
          Enum.any?(apps, fn {app, _desc, _vsn} -> app == :comma_core end)

        _ ->
          false
      end
    end
  catch
    _kind, _reason -> false
  end

  defp remaining_budget(deadline_ms) do
    max(deadline_ms - SystemsClock.monotonic_time(:millisecond), 0)
  end
end
