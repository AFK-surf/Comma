defmodule SalixAgent.WorkspacePolicy do
  @moduledoc "Workspace grants for tools registered with a workspace requirement."

  @tool_grants %{
    "standard" => [:local_computers],
    "guest" => [:local_computers],
    # Standalone Salix Groups have no Comma Workspace.
    nil => [:local_computers],
    "team" => [:local_computers, :cft_swarms, :team_admin]
  }

  def tool_grants(ctx) do
    kind = ctx[:workspace_kind] || ctx["workspace_kind"]
    org_id = ctx[:org_id] || ctx["org_id"]
    status = ctx[:workspace_status] || ctx["workspace_status"]

    @tool_grants
    |> Map.get(kind, [])
    |> Enum.filter(fn
      :cft_swarms -> present?(org_id)
      :team_admin -> present?(org_id) and status == "active"
      :local_computers -> true
    end)
  end

  def allowed_tool?(_grants, nil), do: true
  def allowed_tool?(grants, capability), do: capability in grants

  defp present?(id), do: is_binary(id) and id != ""
end
