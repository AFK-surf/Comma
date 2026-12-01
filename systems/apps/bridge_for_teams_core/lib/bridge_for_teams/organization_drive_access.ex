defmodule BridgeForTeams.OrganizationDriveAccess do
  @moduledoc "Resolve the Organization Drive of an active CFT Swarm."

  alias BridgeForTeams.{Orgs, Projects, Repo}
  alias SalixStore.Ids

  def tenant_id(%{group_id: group_id}) do
    with pid when is_pid(pid) <- SystemsRuntime.Proc.whereis(Repo),
         {:ok, %{archived_at: nil, status: "active", org_id: org_id}} <-
           Projects.get_project_by_salix_group(group_id),
         {:ok, %{status: "active", salix_tenant_id: tenant}} <- Orgs.get_org(org_id),
         true <- Ids.valid_group_id_for_tenant?(group_id, tenant) do
      {:ok, tenant}
    else
      _ -> {:error, :forbidden}
    end
  end
end
