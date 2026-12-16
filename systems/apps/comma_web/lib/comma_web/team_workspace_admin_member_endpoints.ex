defmodule CommaWeb.TeamWorkspaceAdminMemberEndpoints do
  @moduledoc """
  Member write routes of the Team Workspace settings section. Every route
  needs a full signed-in session on the caller's own active `kind: "team"`
  Workspace (`CommaWeb.TeamWorkspaceAdminAuth.client_target/4`), then makes
  one CFT call that authorizes `:manage_members` on the live binding and role
  and writes in the same transaction (`BridgeForTeams.TeamWorkspaceAdminMembers`).

    * `POST   /v1/comma/workspaces/:ws/team-admin/members` - invite
      (`email`, `role`, `comma_email`, `cap_credits`).
    * `PATCH  /v1/comma/workspaces/:ws/team-admin/members/:bft_user_id/role` - `role`.
    * `PATCH  /v1/comma/workspaces/:ws/team-admin/members/:bft_user_id/cap` -
      `cap_credits` or `reset_to_default`.
    * `DELETE /v1/comma/workspaces/:ws/team-admin/members/:bft_user_id/binding` -
      suspend the member's Team Workspace, keep the membership.
    * `DELETE /v1/comma/workspaces/:ws/team-admin/members/:bft_user_id` - remove.

  Errors: 400/422 bad input, 403 refused by role, 404 no such member or
  binding, 409 conflict (last owner, self, already a member or bound, seats),
  429 rate limited, 503 CFT or a dependency unavailable (fail closed).
  """

  import Plug.Conn

  alias Comma.Ports.CftBridge
  alias CommaWeb.TeamWorkspaceAdminAuth

  @invite_fields ~w(email role comma_email cap_credits)

  @status %{
    invalid_params: 400,
    invalid_email: 422,
    invalid_role: 422,
    invalid_cap: 422,
    owner_required: 403,
    member_not_found: 404,
    binding_not_found: 404,
    last_owner: 409,
    cannot_target_self: 409,
    already_member: 409,
    already_bound: 409,
    comma_account_already_bound: 409,
    member_inactive: 409,
    binding_provisioning: 409,
    stale_binding_version: 409,
    teams_subscription_required: 409,
    team_seat_limit_reached: 402,
    billing_account_not_found: 409,
    rate_limited: 429,
    invite_rate_limited: 429,
    rate_limiter_unavailable: 503,
    billing_unavailable: 503,
    bft_subsystem_unavailable: 503
  }

  def invite(conn, workspace_id) do
    params = Map.take(body(conn), @invite_fields)

    with_target(conn, workspace_id, fn target ->
      CftBridge.invite_team_member(target.principal, target.org_ref, params, target.request)
    end)
  end

  def update_role(conn, workspace_id, bft_user_id) do
    role = body(conn)["role"]

    with_target(conn, workspace_id, fn target ->
      CftBridge.update_team_member_role(
        target.principal,
        target.org_ref,
        bft_user_id,
        role,
        target.request
      )
    end)
  end

  def update_cap(conn, workspace_id, bft_user_id) do
    params = Map.take(body(conn), ~w(cap_credits reset_to_default))

    with_target(conn, workspace_id, fn target ->
      CftBridge.update_team_member_cap(
        target.principal,
        target.org_ref,
        bft_user_id,
        params,
        target.request
      )
    end)
  end

  def unbind(conn, workspace_id, bft_user_id) do
    with_target(conn, workspace_id, fn target ->
      CftBridge.unbind_team_member_workspace(
        target.principal,
        target.org_ref,
        bft_user_id,
        target.request
      )
    end)
  end

  def remove(conn, workspace_id, bft_user_id) do
    with_target(conn, workspace_id, fn target ->
      CftBridge.remove_team_member(target.principal, target.org_ref, bft_user_id, target.request)
    end)
  end

  @doc "HTTP status and error code for a member write refusal."
  @spec http_error(term()) :: {pos_integer(), atom()}
  def http_error(reason) when is_map_key(@status, reason),
    do: {Map.fetch!(@status, reason), reason}

  def http_error({:team_seat_limit_reached, _}), do: {402, :team_seat_limit_reached}

  def http_error(reason), do: TeamWorkspaceAdminAuth.http_error(reason)

  defp with_target(conn, workspace_id, fun) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        with :ok <- full_session(session),
             {:ok, target} <- TeamWorkspaceAdminAuth.client_target(user, session, workspace_id) do
          respond(conn, fun.(target))
        else
          {:error, reason} -> error(conn, reason)
        end

      _ ->
        send_json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp full_session(%{"restricted" => true}), do: {:error, :forbidden}
  defp full_session(_session), do: :ok

  defp respond(conn, {:ok, %{} = body}), do: send_json(conn, 200, body)
  defp respond(conn, {:error, reason}), do: error(conn, reason)
  defp respond(conn, _other), do: error(conn, :bft_subsystem_unavailable)

  defp error(conn, {:team_seat_limit_reached, details}) do
    send_json(conn, 402, Map.put(details, :error, "team_seat_limit_reached"))
  end

  defp error(conn, reason) do
    {status, code} = http_error(reason)
    send_json(conn, status, %{error: Atom.to_string(code)})
  end

  defp body(conn) do
    case conn.body_params do
      %Plug.Conn.Unfetched{} -> %{}
      %{} = params -> params
      _ -> %{}
    end
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
