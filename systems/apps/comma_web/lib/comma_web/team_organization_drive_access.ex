defmodule CommaWeb.TeamOrganizationDriveAccess do
  @moduledoc "Live CFT membership authorization for the Team Workspace file mount."

  @behaviour SalixAgent.OrganizationDriveMount

  alias Comma.Ports.CftBridge
  alias Comma.Workspaces
  alias CommaWeb.TeamWorkspaceAdminAuth
  alias SalixAgent.{OAuthCredentials, Principal}

  @impl true
  def tenant_id(%{group_id: group_id} = ctx) do
    case Workspaces.get_by_group(group_id) do
      {:ok, %{"kind" => "team", "status" => "active"} = workspace} ->
        authorize_member(ctx, workspace)

      {:ok, _workspace} ->
        {:error, :forbidden}

      {:error, :not_found} = error ->
        error
    end
  end

  defp authorize_member(ctx, %{"id" => id, "owner_user_id" => user_id, "org_id" => org_id})
       when is_binary(org_id) and org_id != "" do
    with {:ok, {:comma_user, ^user_id}} <- Principal.decode(OAuthCredentials.acting_for(ctx)),
         {:ok, principal} <- TeamWorkspaceAdminAuth.verified_principal(user_id, "comma_agent"),
         {:ok, %{org_status: "active", org_salix_tenant_id: tenant}} <-
           CftBridge.resolve_member_context(principal, %{workspace_id: id, org_id: org_id}) do
      {:ok, tenant}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp authorize_member(_ctx, _workspace), do: {:error, :forbidden}
end
