defmodule CommaWeb.TeamWorkspaceAdminGeneralEndpoints do
  @moduledoc """
  Org profile and model policy writes of the Team Workspace settings section.
  Each route needs a full signed-in session on the caller's own active
  `kind: "team"` Workspace (`CommaWeb.TeamWorkspaceAdminAuth.client_target/4`).
  Then one CFT call authorizes the live role and writes in one transaction
  (`BridgeForTeams.TeamWorkspaceAdminGeneral`).

    * `PATCH /v1/comma/workspaces/:ws/team-admin/general`: `name`, `slug`,
      `icon` (inline image data URL, or null or `""` to clear), and
      `default_locale`. Needs owner or admin.
    * `PATCH /v1/comma/workspaces/:ws/team-admin/models`: `allowed_models`,
      `default_router_model`, and `default_task_model`. Needs owner or admin.

  An absent field keeps its value. Any other field is refused.

  Status codes: 200 with the updated DTO; 403 for a refused role, account, or
  binding; 404 for an unknown Workspace; 409 `slug_taken`; 422 for a refused
  value (`error` names it, `fields` lists the messages); 503 when CFT or the
  model check is not reachable.
  """

  import Plug.Conn

  alias Comma.Ports.CftBridge
  alias CommaWeb.TeamWorkspaceAdminAuth

  # `BridgeForTeams.TeamWorkspaceAdminGeneral.validation_codes/0`. Comma does
  # not depend on CFT at compile time.
  @validation_codes ~w(
    slug_taken reserved_slug invalid_slug invalid_name invalid_icon invalid_locale
    invalid_model_settings default_model_not_allowed unsupported_field empty_update
    invalid_organization
  )a

  def update_general(conn, workspace_id), do: write(conn, workspace_id, :update_org_general)

  def update_models(conn, workspace_id), do: write(conn, workspace_id, :update_org_models)

  defp write(conn, workspace_id, fun) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        with :ok <- full_session(session),
             {:ok, target} <- TeamWorkspaceAdminAuth.client_target(user, session, workspace_id) do
          attrs = conn.body_params || %{}

          CftBridge
          |> apply(fun, [target.principal, target.org_ref, attrs, target.request])
          |> respond(conn)
        else
          {:error, reason} -> respond({:error, reason}, conn)
        end

      _ ->
        send_json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp full_session(%{"restricted" => true}), do: {:error, :forbidden}
  defp full_session(_session), do: :ok

  defp respond({:ok, %{} = body}, conn), do: send_json(conn, 200, body)

  defp respond({:error, {code, %{} = details}}, conn) when code in @validation_codes do
    status = if code == :slug_taken, do: 409, else: 422
    send_json(conn, status, %{error: Atom.to_string(code), fields: details["fields"] || %{}})
  end

  defp respond({:error, :models_unavailable}, conn),
    do: send_json(conn, 503, %{error: "models_unavailable"})

  defp respond({:error, :update_failed}, conn),
    do: send_json(conn, 500, %{error: "update_failed"})

  defp respond({:error, reason}, conn) do
    {status, code} = TeamWorkspaceAdminAuth.http_error(reason)
    send_json(conn, status, %{error: Atom.to_string(code)})
  end

  defp respond(_other, conn), do: respond({:error, :bft_subsystem_unavailable}, conn)

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
