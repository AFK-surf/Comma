defmodule CommaWeb.TeamOrganizationDriveAccess do
  @moduledoc """
  Live CFT membership authorization for the Organization Drive (`/org`) of a
  Team Workspace.

    * A Team Workspace's own Group: the person the round acts for must be the
      Workspace's owner, with an active binding and membership in its org.
    * A Collaborative Task Group that a Team Workspace started (its Worker
      has the purpose `team_collaboration_worker`,
      `SalixAgent.CollaborationPolicy`): the person the round acts for (the
      host or another person of the Task) must have an active binding and
      membership in the host Workspace's org. A guest, a person of another
      org and a person whose binding is suspended read nothing. The mount
      refuses every write of this Worker (`SalixAgent.OrganizationDriveMount`).

  Any other Group is not found here.
  """

  @behaviour SalixAgent.OrganizationDriveMount

  alias Comma.Ports.CftBridge
  alias Comma.Workspaces
  alias CommaWeb.{SalixClient, TeamWorkspaceAdminAuth}
  alias SalixAgent.{CollaborationPolicy, OAuthCredentials, Principal}

  @impl true
  def tenant_id(%{group_id: group_id} = ctx) do
    case Workspaces.get_by_group(group_id) do
      {:ok, %{"kind" => "team", "status" => "active"} = workspace} ->
        authorize_member(ctx, workspace)

      {:ok, _workspace} ->
        {:error, :forbidden}

      {:error, :not_found} = error ->
        if CollaborationPolicy.team?(ctx),
          do: authorize_collaboration(ctx, group_id),
          else: error
    end
  end

  @doc """
  Resolves the Organization Drive Salix tenant for a Comma user accessing a
  Team Workspace's own Group over HTTP (`/v1/comma/groups/:group_id/drive/*`).

  Returns `{:ok, tenant_id}` for an active Team Workspace whose owner holds an
  active membership in an active CFT Organization, `{:error, :forbidden}` for an
  inactive or unauthorized Team Workspace, and `:not_team` for personal or
  non-workspace Groups.
  """
  @spec authorize_user_group(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, :forbidden} | :not_team
  def authorize_user_group(user_id, group_id)
      when is_binary(user_id) and is_binary(group_id) do
    case Workspaces.get_by_group(group_id) do
      {:ok, %{"kind" => "team", "status" => "active"} = workspace} ->
        authorize_workspace_member(user_id, "comma_client", workspace)

      {:ok, %{"kind" => "team"}} ->
        {:error, :forbidden}

      _other ->
        :not_team
    end
  end

  def authorize_user_group(_user_id, _group_id), do: {:error, :forbidden}

  defp authorize_member(ctx, %{"owner_user_id" => user_id} = workspace) do
    with {:ok, {:comma_user, ^user_id}} <- Principal.decode(OAuthCredentials.acting_for(ctx)) do
      authorize_workspace_member(user_id, "comma_agent", workspace)
    else
      _ -> {:error, :forbidden}
    end
  end

  defp authorize_member(_ctx, _workspace), do: {:error, :forbidden}

  defp authorize_workspace_member(
         user_id,
         source,
         %{"id" => id, "owner_user_id" => user_id, "org_id" => org_id}
       )
       when is_binary(org_id) and org_id != "" do
    with {:ok, principal} <- TeamWorkspaceAdminAuth.verified_principal(user_id, source),
         {:ok, %{org_status: "active", org_salix_tenant_id: tenant}}
         when is_binary(tenant) and tenant != "" <-
           CftBridge.resolve_member_context(principal, %{workspace_id: id, org_id: org_id}) do
      {:ok, tenant}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp authorize_workspace_member(_user_id, _source, _workspace), do: {:error, :forbidden}

  defp authorize_collaboration(ctx, group_id) do
    with {:ok, %{"purpose" => "collaboration", "tenant_id" => tenant_id} = group} <-
           Salix.Control.Groups.get(group_id),
         {:ok, workspace_id} <- SalixClient.collaboration_host_workspace_id(group),
         {:ok,
          %{
            "kind" => "team",
            "status" => "active",
            "org_id" => org_id,
            "salix_tenant_id" => ^tenant_id
          }}
         when is_binary(org_id) and org_id != "" <- Workspaces.get(workspace_id),
         true <- collaboration_org_matches?(group["billing_owner"], org_id),
         {:ok, {:comma_user, user_id}} <- Principal.decode(OAuthCredentials.acting_for(ctx)),
         {:ok, principal} <- TeamWorkspaceAdminAuth.verified_principal(user_id, "comma_agent"),
         {:ok, %{org_status: "active", org_salix_tenant_id: tenant}} <-
           CftBridge.resolve_member_context(principal, %{org_id: org_id}) do
      {:ok, tenant}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp collaboration_org_matches?(%{"product_owner_type" => "organization"} = owner, org_id),
    do: owner["product_owner_id"] == org_id

  defp collaboration_org_matches?(%{"product_owner_type" => "workspace"}, _org_id), do: true
end
