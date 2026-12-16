defmodule Comma.Workspaces.Capabilities do
  @moduledoc "Kind-level grants for Workspace operations. Ownership and session scope are checked separately."

  @guest ~w(workspace personal_billing personal_llm_accounts local_computers voice personal_im
               public_shares external_collaboration external_task_requests personal_recommendations)a
  @grants %{
    "standard" => [:cft_swarm_requests | @guest],
    "guest" => @guest,
    "team" =>
      ~w(workspace local_computers org_billing manage_seats org_model_policy org_task_requests team_admin cft_swarm_requests personal_recommendations)a
  }

  @capabilities @grants |> Map.values() |> List.flatten() |> Enum.uniq()

  def known?(capability), do: capability in @capabilities

  def allowed?(kind, capability), do: capability in Map.get(@grants, kind, [])

  def check(kind, capability) do
    if allowed?(kind, capability), do: :ok, else: {:error, denial(capability)}
  end

  defp denial(:personal_billing), do: :team_workspace_billing_managed_by_org
  defp denial(capability) when capability in [:team_admin, :manage_seats], do: :not_team_workspace
  defp denial(_capability), do: :forbidden
end
