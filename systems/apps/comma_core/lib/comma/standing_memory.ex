defmodule Comma.StandingMemory do
  @moduledoc """
  Sole-owner control plane for Agent-private Standing Memory (D2/D3).

  Strict ownership boundary:
    * Only the active sole owner of a Personal (`"standard"`) or 1:1 Team
      (`"team"`) Workspace may read, edit, pin, unpin, forget, or toggle
      Standing Memory.
    * Organization admins, CXO global readers, other members, multi-owner CFT
      Swarms, and suspended/deleted workspaces are unconditionally rejected
      with `{:error, :forbidden}` (fail-closed).
    * Workspace-level `standing_memory_enabled` is stored independently inside
      `condensed_workspaces` (`standing_memories["__settings__"]`), completely
      decoupled from `workspace.personal_im_settings` so `PersonalIM` updates
      never overwrite it.
  """

  alias Comma.Data.Workspace
  alias Comma.PersonalIM
  alias SalixStore.CondensedWorkspaces

  @doc "Authorizes that `user` (with `session`) is the active sole owner of `group_id`."
  @spec authorize_sole_owner(map(), map(), String.t()) ::
          {:ok, Workspace.t()} | {:error, :forbidden | :not_found | term()}
  def authorize_sole_owner(user, session, group_id) do
    with {:ok, %Workspace{status: "active", kind: kind} = workspace}
         when kind in ["standard", "team"] <-
           PersonalIM.authorize_sole_owner(user, session, group_id) do
      {:ok, workspace}
    else
      {:ok, %Workspace{}} -> {:error, :forbidden}
      {:error, _} = err -> err
    end
  end

  @doc "Returns the sole owner's Standing Memory view and effective toggle state."
  @spec get_for_group(map(), map(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def get_for_group(user, session, group_id) do
    with {:ok, workspace} <- authorize_sole_owner(user, session, group_id),
         {:ok, agent_id} <- router_agent_id(workspace),
         {:ok, memory} <- CondensedWorkspaces.get_standing_memory(group_id, agent_id) do
      {enabled?, org_disabled?} =
        effective_toggle(workspace, Map.get(memory, :workspace_enabled?, true))

      {:ok,
       %{
         "group_id" => group_id,
         "agent_id" => agent_id,
         "policy_epoch" => memory.policy_epoch,
         "revision" => memory.revision,
         "content_revision" => memory.content_revision,
         "statements" => memory.statements,
         "enabled" => enabled?,
         "workspace_enabled" => Map.get(memory, :workspace_enabled?, true),
         "org_disabled" => org_disabled?,
         "updated_at" => memory.updated_at
       }}
    end
  end

  @doc "Returns the positive Team workspace binding version, or `nil` for personal/unversioned workspaces."
  @spec effective_binding_version(Workspace.t() | term()) :: pos_integer() | nil
  def effective_binding_version(%Workspace{kind: "team", binding_version: v})
      when is_integer(v) and v > 0,
      do: v

  def effective_binding_version(_), do: nil

  @doc "Applies owner-authored standing memory operations (`origin: \"owner\"`, `pinned: true` by default)."
  @spec apply_operations_for_group(map(), map(), String.t(), list()) ::
          {:ok, map()} | {:error, term()}
  def apply_operations_for_group(user, session, group_id, operations) when is_list(operations) do
    with {:ok, workspace} <- authorize_sole_owner(user, session, group_id),
         {:ok, agent_id} <- router_agent_id(workspace),
         binding_version = effective_binding_version(workspace),
         opts =
           if(is_integer(binding_version),
             do: [actor_origin: "owner", expected_binding_version: binding_version],
             else: [actor_origin: "owner"]
           ),
         {:ok, memory, evicted_ids} <-
           CondensedWorkspaces.apply_standing_operations(
             group_id,
             agent_id,
             operations,
             %{"kind" => "user", "user_id" => user["id"]},
             opts
           ) do
      {:ok,
       %{
         "group_id" => group_id,
         "agent_id" => agent_id,
         "policy_epoch" => memory.policy_epoch,
         "revision" => memory.revision,
         "content_revision" => memory.content_revision,
         "statements" => memory.statements,
         "evicted_ids" => evicted_ids,
         "updated_at" => memory.updated_at
       }}
    end
  end

  def apply_operations_for_group(_user, _session, _group_id, _operations),
    do: {:error, {:bad_request, "operations must be a list"}}

  @doc "Updates the sole owner's independent workspace-level `standing_memory_enabled` toggle."
  @spec set_enabled_for_group(map(), map(), String.t(), boolean()) ::
          {:ok, map()} | {:error, term()}
  def set_enabled_for_group(user, session, group_id, enabled?) when is_boolean(enabled?) do
    with {:ok, workspace} <- authorize_sole_owner(user, session, group_id),
         {:ok, ^enabled?} <- CondensedWorkspaces.set_standing_memory_enabled(group_id, enabled?) do
      {effective?, org_disabled?} = effective_toggle(workspace, enabled?)

      {:ok,
       %{
         "group_id" => group_id,
         "enabled" => effective?,
         "workspace_enabled" => enabled?,
         "org_disabled" => org_disabled?
       }}
    end
  end

  def set_enabled_for_group(_user, _session, _group_id, _enabled),
    do: {:error, {:bad_request, "enabled must be a boolean"}}

  @doc "Whether workspace-level Standing Memory is enabled (defaults to true per D2=A; fail-closed on DB error)."
  @spec workspace_enabled?(Workspace.t()) :: boolean()
  def workspace_enabled?(%Workspace{salix_group_id: group_id})
      when is_binary(group_id) and group_id != "" do
    case CondensedWorkspaces.get_standing_memory_enabled(group_id) do
      {:ok, enabled?} -> enabled?
      {:error, _} -> false
    end
  end

  def workspace_enabled?(_), do: false

  @doc "Computes `{:ok, {effective_enabled?, org_disabled?}}` or `{:error, :standing_memory_unavailable}` on storage/policy errors."
  @spec effective_toggle_checked(Workspace.t(), boolean() | nil) ::
          {:ok, {boolean(), boolean()}} | {:error, :standing_memory_unavailable}
  def effective_toggle_checked(
        %Workspace{kind: kind, org_id: org_id, salix_group_id: group_id},
        ws_enabled_override \\ nil
      ) do
    ws_res =
      cond do
        is_boolean(ws_enabled_override) ->
          {:ok, ws_enabled_override}

        is_binary(group_id) and group_id != "" ->
          case CondensedWorkspaces.get_standing_memory_enabled(group_id) do
            {:ok, enabled?} -> {:ok, enabled?}
            {:error, _} -> {:error, :standing_memory_unavailable}
          end

        true ->
          {:ok, false}
      end

    with {:ok, ws_enabled?} <- ws_res,
         {:ok, %{} = policy} <- PersonalIM.fetch_org_policy(kind, org_id) do
      org_disabled? = Map.get(policy, :standing_memory_enabled, true) == false
      {:ok, {ws_enabled? and not org_disabled?, org_disabled?}}
    else
      _ -> {:error, :standing_memory_unavailable}
    end
  end

  @doc "Computes `{effective_enabled?, org_disabled?}` failing closed if org policy is unreachable."
  @spec effective_toggle(Workspace.t(), boolean() | nil) :: {boolean(), boolean()}
  def effective_toggle(%Workspace{} = workspace, ws_enabled_override \\ nil) do
    case effective_toggle_checked(workspace, ws_enabled_override) do
      {:ok, {enabled?, org_disabled?}} -> {enabled?, org_disabled?}
      {:error, _} -> {false, true}
    end
  end

  defp router_agent_id(%Workspace{salix_router_agent_id: id})
       when is_binary(id) and id != "",
       do: {:ok, id}

  defp router_agent_id(_), do: {:error, :not_found}
end
