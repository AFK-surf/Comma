defmodule BridgeForTeamsWeb.DashboardSlackOnboardingReportController do
  @moduledoc false
  use BridgeForTeamsWeb.Dashboard, :controller

  import BridgeForTeamsWeb.ProjectAPIResponse, only: [send_ok: 2, send_error: 5]

  alias BridgeForTeams.{Memberships, Orgs, Projects, SlackOnboardingReport}

  def trigger(conn, %{"org" => slug, "id" => project_id} = params) do
    user = conn.assigns.current_user

    with {:ok, org} <- resolve_org(slug, user),
         {:ok, project, role} <- resolve_project(org, project_id, user),
         :ok <- require_admin(role),
         {:ok, data} <-
           SlackOnboardingReport.trigger(
             project,
             user,
             params,
             trigger_opts()
           ) do
      send_ok(conn, data)
    else
      :org_not_found ->
        send_error(conn, 404, "org_not_found", "Organization not found.", %{})

      :project_not_found ->
        send_error(conn, 404, "project_not_found", "Agent Swarm not found.", %{})

      :forbidden ->
        send_error(
          conn,
          403,
          "forbidden",
          "Only Agent Swarm admins can trigger an onboarding report.",
          %{}
        )

      {:error, :project_archived} ->
        send_error(conn, 404, "project_not_found", "Agent Swarm not found.", %{})

      {:error, :missing_connect_id} ->
        send_error(conn, 422, "missing_connect_id", "A Slack connect_id is required.", %{})

      {:error, :invalid_channels} ->
        send_error(
          conn,
          422,
          "invalid_channels",
          "Select 1 or 2 valid Slack channel IDs.",
          %{}
        )

      {:error, :too_many_channels} ->
        send_error(
          conn,
          422,
          "too_many_channels",
          "Select at most 2 Slack channels for the onboarding report.",
          %{}
        )

      {:error, {:channel_not_accessible, channel_id}} ->
        send_error(
          conn,
          422,
          "channel_not_accessible",
          "The Slack bot must be a member of each selected channel.",
          %{"channel_id" => channel_id}
        )

      {:error, :missing_recipient} ->
        send_error(
          conn,
          422,
          "missing_recipient",
          "A Slack DM recipient is required for the onboarding report.",
          %{}
        )

      {:error, :invalid_recipient} ->
        send_error(conn, 422, "invalid_recipient", "Invalid Slack DM recipient.", %{})

      {:error, :invalid_report_id} ->
        send_error(conn, 422, "invalid_report_id", "Invalid report_id.", %{})

      {:error, :recipient_not_found} ->
        send_error(
          conn,
          422,
          "recipient_not_found",
          "Could not find a matching Slack member for the onboarding DM.",
          %{}
        )

      {:error, :recipient_not_internal_human} ->
        send_error(
          conn,
          403,
          "recipient_not_internal_human",
          "Onboarding reports can only be sent by DM to an internal workspace member.",
          %{}
        )

      {:error, :recipient_not_matchable} ->
        send_error(
          conn,
          422,
          "recipient_not_matchable",
          "Slack user profile lacks a matchable name or email for DM delivery.",
          %{}
        )

      {:error, :recipient_lookup_failed} ->
        send_error(
          conn,
          503,
          "recipient_lookup_failed",
          "Could not verify the Slack DM recipient right now. Try again shortly.",
          %{}
        )

      {:error, reason} when reason in [:invalid_connect, :not_found] ->
        send_error(
          conn,
          404,
          "connect_not_found",
          "Active Slack connection not found for this Agent Swarm.",
          %{}
        )

      {:error, {:ignored, reason}} ->
        send_error(
          conn,
          403,
          Atom.to_string(reason),
          "Onboarding report activation was refused by audience policy.",
          %{}
        )

      {:error, :unavailable} ->
        send_error(
          conn,
          503,
          "runtime_unavailable",
          "The runtime is unreachable right now. Try again shortly.",
          %{}
        )

      {:error, _reason} ->
        send_error(
          conn,
          503,
          "runtime_unavailable",
          "Could not queue the onboarding report right now.",
          %{}
        )
    end
  end

  defp resolve_org(slug, user) do
    with {:ok, org} <- Orgs.get_org_by_slug(slug),
         {:ok, _role} <- Memberships.org_role(org.id, user.id) do
      {:ok, org}
    else
      _ -> :org_not_found
    end
  end

  defp resolve_project(org, project_id, user) do
    with {:ok, _uuid} <- Ecto.UUID.cast(project_id),
         {:ok, project} <- Projects.get_project(project_id),
         true <- project.org_id == org.id,
         {:ok, role} <- Memberships.project_role(project.id, user.id) do
      {:ok, project, role}
    else
      _ -> :project_not_found
    end
  end

  defp require_admin("admin"), do: :ok
  defp require_admin(_role), do: :forbidden

  defp trigger_opts do
    case SystemsRuntime.get_env(:bridge_for_teams_web, :slack_onboarding_report_trigger) do
      fun when is_function(fun, 2) -> [salix_trigger: fun]
      _ -> []
    end
  end
end
