defmodule BridgeForTeamsWeb.DashboardUsage do
  @moduledoc """
  The usage pages for `DashboardAPIController` (`BridgeForTeams.UsageReport`):
  the organization's, for its owners and admins, and one Agent Swarm's, for
  its members. People and model accounts are shown to admins only.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.{Projects, UsageReport}

  @admin_roles ~w(owner admin)

  def org(org, _user, role, params) do
    if role in @admin_roles,
      do: reply(UsageReport.page(org, Projects.list_projects(org.id), nil, true, params)),
      else: {:error, 403, "forbidden", gettext("Only owners and admins can see usage."), %{}}
  end

  def swarm(org, _user, project, role, org_role, params) do
    admin = role == "admin" or org_role in @admin_roles
    reply(UsageReport.page(org, [project], project, admin, params))
  end

  defp reply({:ok, page}), do: {:ok, page}

  defp reply({:error, :forbidden}),
    do:
      {:error, 403, "forbidden", gettext("Only admins can see usage by person or account."), %{}}

  defp reply({:error, reason})
       when reason in [:invalid_days, :invalid_offset, :invalid_day, :invalid_only],
       do: {:error, 422, Atom.to_string(reason), gettext("The usage query is not valid."), %{}}

  defp reply({:error, {:salix, :too_much_usage}}),
    do: {:error, 422, "too_much_usage", gettext("Too much usage to show at once."), %{}}

  defp reply({:error, {:salix, :unsupported}}),
    do: {:error, 503, "unavailable", gettext("Salix cannot answer this yet."), %{}}

  defp reply({:error, {:salix, reason}}),
    do:
      {:error, 503, "unavailable",
       gettext("Salix did not answer: %{reason}", reason: inspect(reason)), %{}}
end
