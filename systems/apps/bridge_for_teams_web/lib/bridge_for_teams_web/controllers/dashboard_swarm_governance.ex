defmodule BridgeForTeamsWeb.DashboardSwarmGovernance do
  @moduledoc """
  The dashboard side of the organization's strict Agent Swarm governance
  switch (`BridgeForTeams.SwarmGovernance`), for `DashboardAPIController`.
  Organization owners and admins read it (the controller's settings gate);
  only an owner changes it.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.SwarmGovernance
  alias BridgeForTeamsWeb.DashboardSettings

  @doc "The switch."
  def policy(org), do: {:ok, public(SwarmGovernance.policy(org))}

  @doc "Turn the switch on or off; owners only."
  def update(org, user, params) do
    opts = [
      actor_user_id: user.id,
      actor_label: user.email,
      request_id: SystemsRuntime.Proc.uuid()
    ]

    case SwarmGovernance.set(org, params["strict_swarm_governance"], opts) do
      {:ok, policy} ->
        {:ok, public(policy)}

      # An org admin's refused attempt is audited like a member's.
      {:error, :forbidden} ->
        _ = DashboardSettings.deny(org, user, "org.swarm_governance.updated")
        error(:forbidden)

      {:error, reason} ->
        error(reason)
    end
  end

  defp public(policy), do: %{"strict_swarm_governance" => policy.strict_swarm_governance}

  defp error(:invalid_policy),
    do: {:error, 422, "invalid_policy", gettext("Each switch is on or off."), %{}}

  defp error(:forbidden),
    do:
      {:error, 403, "forbidden",
       gettext("Only organization owners can change Agent Swarm governance."), %{}}

  defp error({:multiple_swarm_leads, swarms}),
    do:
      {:error, 409, "multiple_swarm_leads",
       gettext(
         "Some Agent Swarms have more than one admin. Keep one admin on each Agent Swarm, then try again."
       ), %{"swarms" => Enum.map(swarms, &%{"id" => &1.id, "name" => &1.name})}}

  defp error(:org_not_found),
    do: {:error, 404, "org_not_found", gettext("Organization not found."), %{}}

  defp error(_reason),
    do: {:error, 500, "write_failed", gettext("That change could not be saved."), %{}}
end
