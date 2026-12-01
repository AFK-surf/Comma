defmodule Salix.Bindings.AgentOrganizationDrive do
  @moduledoc "Resolve the live product authority for an Agent's Organization Drive."

  @behaviour SalixAgent.OrganizationDriveMount

  @impl true
  def tenant_id(ctx) do
    case resolve(:team_organization_drive_access, ctx) do
      {:error, :not_found} -> resolve(:swarm_organization_drive_access, ctx)
      result -> result
    end
  rescue
    DBConnection.ConnectionError -> {:error, :forbidden}
  end

  defp resolve(key, ctx) do
    case SystemsRuntime.get_env(:salix_web, key) do
      nil -> {:error, :not_found}
      module -> module.tenant_id(ctx)
    end
  end
end
