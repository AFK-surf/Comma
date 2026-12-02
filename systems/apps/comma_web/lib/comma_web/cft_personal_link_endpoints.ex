defmodule CommaWeb.CftPersonalLinkEndpoints do
  @moduledoc """
  The Comma side of a person's personal link to a Comma for Teams
  organization (`BridgeForTeams.PersonalBridge` through `Comma.Ports.CftBridge`).
  Every route needs a full session of a registered, active account
  (`CommaWeb.TeamWorkspaceAdminAuth.verified_principal/2`); the Comma account
  is the session's, never the body's.

    * `GET    /v1/comma/me/cft-personal-links` - the organizations this
      account is linked to.
    * `POST   /v1/comma/me/cft-personal-links/requests` - `code_challenge`
      (PKCE S256): a sealed `request` the person approves in the Comma for
      Teams dashboard.
    * `POST   /v1/comma/me/cft-personal-links` - `grant` (from the dashboard)
      and `code_verifier`: makes the link.
    * `DELETE /v1/comma/me/cft-personal-links/:org_id` - ends the link.

  Errors: 400 bad input, 403 not this account's grant or a guest, 404 no
  link, 409 stale grant or the account is another member's, 422 invalid or
  expired request or grant, 503 Comma for Teams unavailable (fail closed).
  """

  import Plug.Conn

  alias Comma.Ports.CftBridge
  alias CommaWeb.TeamWorkspaceAdminAuth

  @status %{
    invalid_params: 400,
    forbidden: 403,
    guest_not_allowed: 403,
    inactive_account: 403,
    unverified_email: 403,
    not_found: 404,
    not_member: 404,
    org_not_found: 404,
    stale_grant: 409,
    comma_account_in_use: 409,
    invalid_grant: 422,
    expired_grant: 422,
    invalid_verifier: 422,
    personal_link_disabled: 503,
    bft_subsystem_unavailable: 503,
    unavailable: 503
  }

  def list(conn, user_id) do
    with_principal(conn, user_id, fn principal ->
      case CftBridge.list_personal_links(principal.comma_user_id) do
        {:ok, links} when is_list(links) -> {:ok, 200, %{"links" => Enum.map(links, &link/1)}}
        other -> other
      end
    end)
  end

  def start(conn, user_id) do
    with_principal(conn, user_id, fn principal ->
      case CftBridge.start_personal_link(%{
             comma_user_id: principal.comma_user_id,
             comma_email: principal.email,
             code_challenge: body(conn)["code_challenge"]
           }) do
        {:ok, %{request: request, expires_in: expires_in}} ->
          {:ok, 201, %{"request" => request, "expires_in" => expires_in}}

        other ->
          other
      end
    end)
  end

  def complete(conn, user_id) do
    params = body(conn)

    with_principal(conn, user_id, fn principal ->
      case CftBridge.complete_personal_link(%{
             comma_user_id: principal.comma_user_id,
             grant: params["grant"],
             code_verifier: params["code_verifier"]
           }) do
        {:ok, %{} = linked} -> {:ok, 201, %{"link" => link(linked)}}
        other -> other
      end
    end)
  end

  def unlink(conn, user_id, org_id) do
    with_principal(conn, user_id, fn principal ->
      case CftBridge.unlink_personal_link(%{
             comma_user_id: principal.comma_user_id,
             org_id: org_id
           }) do
        {:ok, _unlinked} -> {:ok, 200, %{"status" => "unlinked"}}
        other -> other
      end
    end)
  end

  defp with_principal(conn, user_id, fun) do
    case TeamWorkspaceAdminAuth.verified_principal(user_id, "comma_client") do
      {:ok, principal} -> respond(conn, fun.(principal))
      {:error, reason} -> error(conn, reason)
    end
  end

  defp link(link) do
    %{
      "org_id" => link.org_id,
      "org_name" => link.org_name,
      "org_slug" => link.org_slug,
      "linked_at" => link.linked_at
    }
  end

  defp respond(conn, {:ok, status, body}), do: send_json(conn, status, body)
  defp respond(conn, {:error, reason}), do: error(conn, reason)
  defp respond(conn, _other), do: error(conn, :bft_subsystem_unavailable)

  defp error(conn, reason) when is_atom(reason) and is_map_key(@status, reason),
    do: send_json(conn, Map.fetch!(@status, reason), %{error: Atom.to_string(reason)})

  defp error(conn, _reason), do: error(conn, :bft_subsystem_unavailable)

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
