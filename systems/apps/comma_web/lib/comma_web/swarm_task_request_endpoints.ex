defmodule CommaWeb.SwarmTaskRequestEndpoints do
  @moduledoc "HTTP API for a registered person's Swarm requests."

  import Plug.Conn

  alias Comma.{SwarmTaskRequests, Workspaces}
  alias CommaWeb.TeamWorkspaceAdminAuth

  def targets(conn, workspace_id) do
    run(conn, workspace_id, 200, fn user, workspace ->
      with {:ok, targets} <- SwarmTaskRequests.targets(user, workspace),
           do: {:ok, %{data: targets}}
    end)
  end

  def create(conn, workspace_id) do
    run(conn, workspace_id, 201, fn user, workspace ->
      with {:ok, request} <- SwarmTaskRequests.submit(user, workspace, conn.body_params),
           do: {:ok, SwarmTaskRequests.public(request)}
    end)
  end

  def list(conn, workspace_id) do
    run(conn, workspace_id, 200, fn user, workspace ->
      SwarmTaskRequests.list(user, workspace["id"], conn.query_params["before"])
    end)
  end

  def show(conn, workspace_id, request_id) do
    run(conn, workspace_id, 200, fn user, workspace ->
      with {:ok, request} <- SwarmTaskRequests.fetch(user, workspace["id"], request_id),
           do: {:ok, SwarmTaskRequests.public(request)}
    end)
  end

  defp run(conn, workspace_id, status, operation) do
    case conn.assigns do
      %{comma_user: %{"id" => user_id} = user, comma_session: session} when is_map(session) ->
        with false <- session["restricted"] == true,
             {:ok, _principal} <-
               TeamWorkspaceAdminAuth.verified_principal(user_id, "comma_client"),
             {:ok, workspace} <-
               Workspaces.authorize_capability(user, session, workspace_id, :cft_swarm_requests),
             {:ok, response} <- operation.(user_id, workspace) do
          json(conn, status, response)
        else
          true -> error(conn, :forbidden)
          {:error, reason} -> error(conn, reason)
        end

      _ ->
        json(conn, 401, %{error: :unauthorized})
    end
  end

  defp error(conn, :invalid_swarm_request), do: json(conn, 400, %{error: :invalid_swarm_request})
  defp error(conn, :not_found), do: json(conn, 404, %{error: :not_found})
  defp error(conn, :idempotency_conflict), do: json(conn, 409, %{error: :idempotency_conflict})
  defp error(conn, :rate_limited), do: json(conn, 429, %{error: :rate_limited})

  # The Swarm's inbound whitelist is on and the sender is neither an org owner
  # nor an explicit grant holder (`BridgeForTeams.InboundPrincipals`). Clients
  # match the stable code.
  defp error(conn, :inbound_whitelist_denied),
    do: json(conn, 403, %{error: :inbound_whitelist_denied, code: :inbound_whitelist_denied})

  defp error(conn, :cmft_profile_unavailable),
    do: json(conn, 422, %{error: :cmft_profile_unavailable})

  defp error(conn, :cmft_swarm_requests_disabled),
    do: json(conn, 503, %{error: :cmft_swarm_requests_disabled})

  defp error(conn, :swarm_task_requests_disabled),
    do: json(conn, 503, %{error: :swarm_task_requests_disabled})

  defp error(conn, :bft_subsystem_unavailable),
    do: json(conn, 503, %{error: :bft_subsystem_unavailable})

  defp error(conn, _reason), do: json(conn, 403, %{error: :forbidden})

  defp json(conn, status, data) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, Jason.encode!(data))
  end
end
