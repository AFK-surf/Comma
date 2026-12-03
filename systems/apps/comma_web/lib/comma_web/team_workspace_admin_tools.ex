defmodule CommaWeb.TeamWorkspaceAdminTools do
  @moduledoc """
  Comma-side adapter for `SalixAgent.Tools.TeamWorkspaceAdmin` (the
  `team_workspace.*` Router tools): the Team Workspace settings reads and
  writes of the Comma app, called by the Agent.

  Each call:

    1. Builds the target with `CommaWeb.TeamWorkspaceAdminAuth.agent_target/2`:
       the sealed `{:comma_user, id}` sender, the Group's own active
       `kind: "team"` Workspace (`:not_team_workspace` otherwise), and a
       principal with `source: "comma_agent"`. Tool arguments never name the
       org, the caller, a role of the caller, or the source.
    2. Makes the same `Comma.Ports.CftBridge` call as the app route. CFT
       authorizes the live binding and role and writes in one transaction,
       with the audit row and the rank, last-owner, self, and rate checks.
       A CFT that is down or lacks the callback answers
       `:bft_subsystem_unavailable` (fail closed).

  Only the fields each tool names pass to CFT. Results are
  `{:ok, map}` or `{:error, reason}`, where `reason` is a CFT refusal atom or
  `{code, %{"fields" => ...}}` for a refused org value.
  """

  alias Comma.Ports.CftBridge
  alias CommaWeb.TeamWorkspaceAdminAuth

  @list_fields ~w(limit offset query role binding_status)
  @invite_fields ~w(email role comma_email cap_credits)
  @cap_fields ~w(cap_credits reset_to_default)
  @general_fields ~w(name slug default_locale)
  @model_fields ~w(allowed_models default_router_model default_task_model)
  @swarm_page_fields ~w(limit offset)
  @swarm_model_fields ~w(swarm_id model clear)

  def overview(_args, ctx),
    do:
      call(ctx, fn t -> CftBridge.get_team_admin_overview(t.principal, t.org_ref, t.request) end)

  def list_members(args, ctx) do
    params = take(args, @list_fields)

    call(ctx, fn t ->
      CftBridge.list_team_admin_members(t.principal, t.org_ref, params, t.request)
    end)
  end

  def invite_member(args, ctx) do
    params = take(args, @invite_fields)
    call(ctx, fn t -> CftBridge.invite_team_member(t.principal, t.org_ref, params, t.request) end)
  end

  def update_member_role(args, ctx) do
    with {:ok, member} <- member_id(args),
         {:ok, role} <- string(args, "role", :invalid_role) do
      call(ctx, fn t ->
        CftBridge.update_team_member_role(t.principal, t.org_ref, member, role, t.request)
      end)
    end
  end

  def update_member_cap(args, ctx) do
    with {:ok, member} <- member_id(args) do
      params = take(args, @cap_fields)

      call(ctx, fn t ->
        CftBridge.update_team_member_cap(t.principal, t.org_ref, member, params, t.request)
      end)
    end
  end

  def unbind_member(args, ctx) do
    with {:ok, member} <- member_id(args) do
      call(ctx, fn t ->
        CftBridge.unbind_team_member_workspace(t.principal, t.org_ref, member, t.request)
      end)
    end
  end

  def remove_member(args, ctx) do
    with {:ok, member} <- member_id(args) do
      call(ctx, fn t ->
        CftBridge.remove_team_member(t.principal, t.org_ref, member, t.request)
      end)
    end
  end

  def update_general(args, ctx) do
    attrs = take(args, @general_fields)
    call(ctx, fn t -> CftBridge.update_org_general(t.principal, t.org_ref, attrs, t.request) end)
  end

  def update_models(args, ctx) do
    attrs = take(args, @model_fields)
    call(ctx, fn t -> CftBridge.update_org_models(t.principal, t.org_ref, attrs, t.request) end)
  end

  def swarm_usage(args, ctx) do
    params = take(args, @swarm_page_fields)

    call(ctx, fn t ->
      CftBridge.get_team_swarm_usage(t.principal, t.org_ref, params, t.request)
    end)
  end

  def swarm_models(args, ctx) do
    with {:ok, swarm_id} <- string(args, "swarm_id", :invalid_params) do
      call(ctx, fn t ->
        CftBridge.get_team_swarm_models(t.principal, t.org_ref, swarm_id, t.request)
      end)
    end
  end

  def set_swarm_task_model(args, ctx) do
    params = take(args, @swarm_model_fields)

    call(ctx, fn t ->
      CftBridge.set_team_swarm_task_model(t.principal, t.org_ref, params, t.request)
    end)
  end

  def set_swarm_agent_model(args, ctx) do
    params = take(args, @swarm_model_fields)

    call(ctx, fn t ->
      CftBridge.set_team_swarm_agent_model(t.principal, t.org_ref, params, t.request)
    end)
  end

  defp call(ctx, fun) do
    with {:ok, target} <- TeamWorkspaceAdminAuth.agent_target(ctx, request_id: ctx[:tool_call_id]) do
      case fun.(target) do
        {:ok, %{} = result} -> {:ok, result}
        {:error, reason} -> {:error, reason}
        _malformed -> {:error, :bft_subsystem_unavailable}
      end
    end
  end

  defp take(args, fields) when is_map(args), do: Map.take(args, fields)
  defp take(_args, _fields), do: %{}

  defp member_id(args), do: string(args, "bft_user_id", :invalid_params)

  defp string(args, key, error) when is_map(args) do
    case args[key] do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, error}
    end
  end

  defp string(_args, _key, error), do: {:error, error}
end
