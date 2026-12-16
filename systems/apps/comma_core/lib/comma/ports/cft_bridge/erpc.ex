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
  # The personal link and handoff reads (`BridgeForTeams.PersonalBridge`). A
  # BridgeForTeams without it answers `{:error, :bft_subsystem_unavailable}`.
  @personal_mod :"Elixir.BridgeForTeams.PersonalBridge"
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
  def check_org_slug_availability(comma_user_id, slug),
    do: rpc(:check_org_slug_availability, [comma_user_id, slug])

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
  def resolve_verified_member_binding(params),
    do: rpc(:resolve_verified_member_binding, [params])

  @impl true
  def verify_receipt_delivery(params),
    do: rpc(:verify_receipt_delivery, [params])

  @impl true
  def verify_provider_link(params),
    do: rpc(:verify_provider_link, [params])

  @impl true
  def record_provider_link_confirmed(params),
    do: rpc(:record_provider_link_confirmed, [params])

  @impl true
  def list_active_org_bindings(org_id),
    do: rpc(:list_active_org_bindings, [org_id])

  @impl true
  def list_accessible_swarms(org_id, bft_user_id),
    do: rpc(:list_accessible_swarms, [org_id, bft_user_id])

  @impl true
  def send_to_swarm(org_id, bft_user_id, swarm_id, payload),
    do: rpc(:send_to_swarm, [org_id, bft_user_id, swarm_id, payload])

  @impl true
  def authorize_org_action(principal, org_ref, capability, opts),
    do: rpc(:authorize_org_action, [principal, org_ref, capability, opts])

  @impl true
  def resolve_member_context(principal, org_ref),
    do: rpc(:resolve_member_context, [principal, org_ref])

  @impl true
  def find_or_create_bft_user_for_comma_user(principal),
    do: rpc(:find_or_create_bft_user_for_comma_user, [principal])

  @impl true
  def create_self_serve_team_workspace(principal, params),
    do: rpc(:create_self_serve_team_workspace, [principal, params])

  @impl true
  def sole_owner_orgs_for_comma_user(comma_user_id),
    do: rpc(:sole_owner_orgs_for_comma_user, [comma_user_id])

  @impl true
  def update_org_general(principal, org_ref, attrs, opts),
    do: rpc(:update_org_general, [principal, org_ref, attrs, opts])

  @impl true
  def update_org_models(principal, org_ref, attrs, opts),
    do: rpc(:update_org_models, [principal, org_ref, attrs, opts])

  @impl true
  def get_team_admin_overview(principal, org_ref, opts),
    do: rpc(:get_team_admin_overview, [principal, org_ref, opts])

  @impl true
  def list_team_admin_members(principal, org_ref, params, opts),
    do: rpc(:list_team_admin_members, [principal, org_ref, params, opts])

  @impl true
  def get_team_admin_icon(principal, org_ref, opts),
    do: rpc(:get_team_admin_icon, [principal, org_ref, opts])

  @impl true
  def get_team_swarm_usage(principal, org_ref, params, opts),
    do: rpc(:get_team_swarm_usage, [principal, org_ref, params, opts])

  @impl true
  def get_team_swarm_models(principal, org_ref, swarm_id, opts),
    do: rpc(:get_team_swarm_models, [principal, org_ref, swarm_id, opts])

  @impl true
  def set_team_swarm_task_model(principal, org_ref, params, opts),
    do: rpc(:set_team_swarm_task_model, [principal, org_ref, params, opts])

  @impl true
  def set_team_swarm_agent_model(principal, org_ref, params, opts),
    do: rpc(:set_team_swarm_agent_model, [principal, org_ref, params, opts])

  @impl true
  def leave_org(principal, org_ref, opts),
    do: rpc(:leave_org, [principal, org_ref, opts])

  @impl true
  def checkout_team_seats(principal, org_ref, params, return_url),
    do:
      rpc(BridgeForTeams.TeamWorkspaceSeats, :checkout, [principal, org_ref, params, return_url])

  @impl true
  def change_team_seats(principal, org_ref, params),
    do: rpc(BridgeForTeams.TeamWorkspaceSeats, :change, [principal, org_ref, params])

  @impl true
  def team_seat_portal(principal, org_ref, return_url),
    do: rpc(BridgeForTeams.TeamWorkspaceSeats, :portal, [principal, org_ref, return_url])

  @impl true
  def invite_team_member(principal, org_ref, params, opts),
    do: rpc(:invite_team_member, [principal, org_ref, params, opts])

  @impl true
  def update_team_member_role(principal, org_ref, bft_user_id, role, opts),
    do: rpc(:update_team_member_role, [principal, org_ref, bft_user_id, role, opts])

  @impl true
  def update_team_member_cap(principal, org_ref, bft_user_id, params, opts),
    do: rpc(:update_team_member_cap, [principal, org_ref, bft_user_id, params, opts])

  @impl true
  def unbind_team_member_workspace(principal, org_ref, bft_user_id, opts),
    do: rpc(:unbind_team_member_workspace, [principal, org_ref, bft_user_id, opts])

  @impl true
  def remove_team_member(principal, org_ref, bft_user_id, opts),
    do: rpc(:remove_team_member, [principal, org_ref, bft_user_id, opts])

  @impl true
  def get_org_icon(org_id),
    do: rpc(:get_org_icon, [org_id])

  @impl true
  def record_colleague_block(params), do: rpc(:record_colleague_block, [params])

  @impl true
  def start_personal_link(params), do: rpc(@personal_mod, :start_personal_link, [params])

  @impl true
  def complete_personal_link(params), do: rpc(@personal_mod, :complete_personal_link, [params])

  @impl true
  def unlink_personal_link(params), do: rpc(@personal_mod, :unlink_personal_link, [params])

  @impl true
  def list_personal_links(comma_user_id),
    do: rpc(@personal_mod, :list_personal_links, [comma_user_id])

  @impl true
  def erase_personal_links(comma_user_id),
    do: rpc(@personal_mod, :erase_personal_links, [comma_user_id])

  @impl true
  def resolve_personal_sender(params),
    do: rpc(@personal_mod, :resolve_personal_sender, [params])

  @impl true
  def personal_member_context(org_id, bft_user_id),
    do: rpc(@personal_mod, :personal_member_context, [org_id, bft_user_id])

  @impl true
  def verify_personal_recipient(params),
    do: rpc(@personal_mod, :verify_personal_recipient, [params])

  @impl true
  def list_org_personal_link_members(org_id, cursor),
    do: rpc(@personal_mod, :list_org_personal_link_members, [org_id, cursor])

  @impl true
  def personal_project_role(org_id, project_id, bft_user_id),
    do: rpc(@personal_mod, :personal_project_role, [org_id, project_id, bft_user_id])

  @impl true
  def personal_conversation_audience(org_id, params),
    do: rpc(@personal_mod, :personal_conversation_audience, [org_id, params])

  @impl true
  def list_personal_dispatch_targets(comma_user_id),
    do: rpc(@personal_mod, :list_personal_dispatch_targets, [comma_user_id])

  @impl true
  def list_orgs_for_admin(params), do: rpc(:list_orgs_for_admin, [params])

  @impl true
  def get_org_for_admin(org_id), do: rpc(:get_org_for_admin, [org_id])

  @impl true
  def verify_swarm_task_request(request, purpose),
    do: rpc(BridgeForTeams.SwarmTaskRequests, :verify, [request, purpose])

  @impl true
  def dispatch_swarm_task_request(request),
    do: rpc(BridgeForTeams.SwarmTaskRequests, :dispatch, [request])

  @impl true
  def lookup_swarm_task_request(request),
    do: rpc(BridgeForTeams.SwarmTaskRequests, :lookup, [request])

  @impl true
  def member_im_policy(org_id), do: rpc(:member_im_policy, [org_id])

  defp rpc(fun, args), do: rpc(@target_mod, fun, args)

  defp rpc(mod, fun, args) do
    total_timeout =
      SystemsRuntime.get_env(:comma_core, :cft_bridge_rpc_timeout_ms, @default_timeout)

    deadline_ms = SystemsClock.monotonic_time(:millisecond) + max(total_timeout, 1)

    cond do
      local_bft_available?(mod, fun, length(args)) ->
        call_local(mod, fun, args, deadline_ms)

      peer = pick_bft_node(deadline_ms) ->
        call_peer(peer, mod, fun, args, deadline_ms)

      true ->
        {:error, :bft_subsystem_unavailable}
    end
  end

  defp local_bft_available?(mod, fun, arity) do
    SystemsRuntime.Proc.whereis(@bft_repo) != nil and
      Code.ensure_loaded?(mod) and
      function_exported?(mod, fun, arity)
  end

  defp call_local(mod, fun, args, deadline_ms) do
    remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :bft_subsystem_unavailable}
    else
      case SystemsRuntime.Proc.whereis(Comma.TaskSupervisor) do
        pid when is_pid(pid) ->
          task =
            SystemsRuntime.TaskSupervisor.async_nolink(Comma.TaskSupervisor, fn ->
              apply(mod, fun, args)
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

  defp call_peer(node, mod, fun, args, deadline_ms) do
    remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :bft_subsystem_unavailable}
    else
      try do
        :erpc.call(node, mod, fun, args, remaining)
      rescue
        _ -> {:error, :bft_subsystem_unavailable}
      catch
        _, _ -> {:error, :bft_subsystem_unavailable}
      end
    end
  end
end
