defmodule CommaWeb.TenantConfigWrites do
  @moduledoc """
  Who may write Tenant-level configuration from a Comma Workspace.

  Tenant-level configuration is shared by every Group of a Salix Tenant: MCP
  definitions, Tenant-scoped plugin definitions, the Tenant's OAuth provider
  apps and custom OAuth providers. The Tenant of a Team Workspace
  (`kind: "team"`) is the org's, so a write there changes what every other
  Group of the org (other Team Workspaces, CFT Swarms) sees and runs.

  The rule depends only on the Workspace kind of the calling `(tenant_id,
  group_id)`, never on how many people share a Group:

    * A Group of a Team Workspace writes Tenant-level configuration only when
      the person acting is a live org owner or admin. CFT checks the live
      binding and role (`:manage_tenant_config`) and audits the decision with
      the named operation (`CommaWeb.TeamWorkspaceAdminAuth`). Every other
      caller, a member included, is refused and nothing is written.
    * A Collaborative Task Group hosted in a Team Workspace has no org
      authority and is refused.
    * A personal (`standard`) or `guest` Workspace, and a Group that belongs to
      no Comma Workspace (a CFT Swarm or a plain Salix Group), keep their rules.

  `CommaWeb.LinearIntegration` uses the same rule to remove the Linear
  installation a Team Workspace holds (`uninstall_linear`): every colleague
  who links that Linear organization uses it.

  Group-level writes (bindings, enablements, a person's credentials, Group
  plugin definitions) never come here.
  """

  alias Comma.Workspaces
  alias CommaWeb.TeamWorkspaceAdminAuth

  @capability :manage_tenant_config

  @doc """
  An app request on an authorized Workspace map. `:ok` or `{:error, reason}`
  (map the reason with `TeamWorkspaceAdminAuth.http_error/1`).
  """
  @spec authorize_client(map(), map(), map(), String.t()) :: :ok | {:error, atom()}
  def authorize_client(user, session, %{"kind" => "team", "id" => workspace_id}, operation) do
    case TeamWorkspaceAdminAuth.authorize_client(user, session, workspace_id, @capability,
           operation: operation
         ) do
      {:ok, _context} -> :ok
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _malformed -> {:error, :bft_subsystem_unavailable}
    end
  end

  def authorize_client(_user, _session, %{} = _workspace, _operation), do: :ok

  @doc """
  An Agent tool call (`ctx` holds `group_id`, `trusted_origin` and
  `tool_call_id`). The adapter of `SalixAgent.TenantConfigWrites`.
  """
  @spec authorize_agent(map(), String.t()) :: :ok | {:error, atom()}
  def authorize_agent(ctx, operation) when is_map(ctx) do
    case workspace_kind(ctx[:group_id]) do
      :team ->
        case TeamWorkspaceAdminAuth.authorize_agent(ctx, @capability,
               request_id: ctx[:tool_call_id],
               operation: operation
             ) do
          {:ok, _context} -> :ok
          {:error, reason} when is_atom(reason) -> {:error, reason}
          _malformed -> {:error, :bft_subsystem_unavailable}
        end

      :team_collaboration ->
        {:error, :forbidden}

      :other ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  def authorize_agent(_ctx, _operation), do: {:error, :forbidden}

  # The Workspace kind that owns `group_id`: its own Group, or the host of a
  # Collaborative Task Group. A failed read refuses (fail closed).
  defp workspace_kind(group_id) when is_binary(group_id) and group_id != "" do
    case Workspaces.get_by_group(group_id) do
      {:ok, %{"kind" => "team"}} ->
        :team

      {:ok, _workspace} ->
        :other

      {:error, :not_found} ->
        collaboration_host_kind(group_id)
    end
  rescue
    _error -> {:error, :workspace_unavailable}
  catch
    :exit, _reason -> {:error, :workspace_unavailable}
  end

  defp workspace_kind(_group_id), do: {:error, :forbidden}

  defp collaboration_host_kind(group_id) do
    case Comma.Salix.Client.collaboration_group_workspace_id(group_id) do
      {:ok, workspace_id} ->
        case Workspaces.get(workspace_id) do
          {:ok, %{"kind" => "team"}} -> :team_collaboration
          {:ok, _workspace} -> :other
          # A Collaborative Task Group whose host cannot be read is refused.
          {:error, _reason} -> {:error, :workspace_unavailable}
        end

      _not_a_collaboration_group ->
        :other
    end
  end
end
