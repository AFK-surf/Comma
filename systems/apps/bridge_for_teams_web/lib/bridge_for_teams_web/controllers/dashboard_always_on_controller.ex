defmodule BridgeForTeamsWeb.DashboardAlwaysOnController do
  @moduledoc false
  use BridgeForTeamsWeb.Dashboard, :controller
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  import BridgeForTeamsWeb.ProjectAPIResponse, only: [send_ok: 2, send_error: 5]

  alias BridgeForTeams.AlwaysOnSandboxes

  def task(conn, %{"org" => org, "id" => project, "task_id" => task}) do
    reply(conn, AlwaysOnSandboxes.task_status(org, project, task, actor(conn)))
  end

  def put_task(conn, %{"org" => org, "id" => project, "task_id" => task}) do
    days = Map.get(conn.body_params, "days", 7)
    reply(conn, AlwaysOnSandboxes.set_task(org, project, task, days, actor(conn)))
  end

  def release_task(conn, %{"org" => org, "id" => project, "task_id" => task}) do
    reply(conn, AlwaysOnSandboxes.release_task(org, project, task, actor(conn)))
  end

  def index(conn, %{"org" => org}) do
    reply(conn, AlwaysOnSandboxes.org_usage(org, actor(conn)))
  end

  def release_workload(conn, %{"org" => org, "workload_id" => workload}) do
    reply(conn, AlwaysOnSandboxes.release_workload(org, workload, actor(conn)))
  end

  defp actor(conn), do: conn.assigns.current_user.id

  defp reply(conn, {:ok, data}), do: send_ok(conn, data)

  defp reply(conn, {:error, {:keepalive_limit_reached, limit}}) do
    send_error(
      conn,
      409,
      "keepalive_limit_reached",
      gettext("There are no always-on sandbox seats available."),
      %{"limit" => limit}
    )
  end

  defp reply(conn, {:error, reason}) do
    {status, code, message} = error(reason)
    send_error(conn, status, Atom.to_string(code), message, %{})
  end

  defp error(:org_not_found),
    do: {404, :org_not_found, gettext("Organization not found.")}

  defp error(:project_not_found),
    do: {404, :project_not_found, gettext("Agent Swarm not found.")}

  defp error({:bad_request, _reason}), do: error(:task_not_found)

  defp error(:task_not_found),
    do: {404, :task_not_found, gettext("Task not found.")}

  defp error(:workload_not_found),
    do: {404, :workload_not_found, gettext("Always-on sandbox not found.")}

  defp error(:org_admin_required),
    do:
      {403, :org_admin_required,
       gettext("Only organization owners and admins can manage these seats.")}

  defp error(:keepalive_forbidden),
    do: {403, :keepalive_forbidden, gettext("Only Agent Swarm managers can change this lease.")}

  defp error(:keepalive_disallowed_in_privacy_swarm),
    do:
      {403, :keepalive_disallowed_in_privacy_swarm,
       gettext("Privacy Swarms cannot use always-on sandboxes.")}

  defp error(:keepalive_not_supported_in_collaboration),
    do:
      {403, :keepalive_not_supported_in_collaboration,
       gettext("Collaborative tasks cannot use always-on sandboxes.")}

  defp error(:invalid_days),
    do: {422, :invalid_days, gettext("Choose a whole number of days from 1 to 30.")}

  defp error(reason)
       when reason in [:no_sandbox, :sandbox_not_running, :sandbox_unavailable, :task_detached],
       do: {409, reason, gettext("This task needs a running sandbox to use always-on.")}

  defp error(:keepalive_requires_metered_billing),
    do:
      {402, :keepalive_requires_metered_billing,
       gettext(
         "Ask your organization admin to contact platform support to switch to a monthly credit pool."
       )}

  defp error(:keepalive_metering_unconfigured),
    do:
      {409, :keepalive_metering_unconfigured,
       gettext("Sandbox metering is unavailable. Contact platform support.")}

  defp error(:keepalive_workspace_inactive),
    do: {409, :keepalive_workspace_inactive, gettext("This workspace is inactive.")}

  defp error({:billing_unavailable, _decision}),
    do:
      {402, :billing_unavailable,
       gettext("The organization pool cannot cover this sandbox. Check billing and try again.")}

  defp error(:pool_grant_pending),
    do:
      {503, :pool_grant_pending,
       gettext("The organization pool is being renewed. Try again shortly.")}

  defp error(_reason),
    do:
      {503, :runtime_unavailable,
       gettext("Could not update or read always-on sandbox leases. Try again shortly.")}
end
