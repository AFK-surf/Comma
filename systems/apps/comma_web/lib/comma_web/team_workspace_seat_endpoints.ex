defmodule CommaWeb.TeamWorkspaceSeatEndpoints do
  @moduledoc "Checkout, quantity changes, and billing portal for Team Workspace seats."

  import Plug.Conn

  alias Comma.Ports.CftBridge
  alias Comma.Workspaces.Capabilities
  alias CommaWeb.TeamWorkspaceAdminAuth

  def checkout(conn, workspace_id) do
    with_target(conn, workspace_id, fn target ->
      with {:ok, url} <- return_url() do
        CftBridge.checkout_team_seats(target.principal, target.org_ref, params(conn), url)
      end
    end)
  end

  def change(conn, workspace_id) do
    with_target(conn, workspace_id, fn target ->
      CftBridge.change_team_seats(target.principal, target.org_ref, params(conn))
    end)
  end

  def portal(conn, workspace_id) do
    with_target(conn, workspace_id, fn target ->
      with {:ok, url} <- return_url() do
        CftBridge.team_seat_portal(target.principal, target.org_ref, url)
      end
    end)
  end

  defp with_target(conn, workspace_id, fun) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case conn.assigns do
      %{comma_user: user, comma_session: session} ->
        with :ok <- full_session(session),
             {:ok, target} <- TeamWorkspaceAdminAuth.client_target(user, session, workspace_id),
             :ok <- Capabilities.check(target.workspace["kind"], :manage_seats),
             {:ok, data} <- fun.(target) do
          json(conn, 200, data)
        else
          {:error, reason} -> error(conn, reason)
        end

      _ ->
        json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp full_session(%{"restricted" => true}), do: {:error, :forbidden}
  defp full_session(_), do: :ok

  defp params(%{body_params: %Plug.Conn.Unfetched{}}), do: %{}

  defp params(%{body_params: body}) when is_map(body),
    do: Map.take(body, ~w(quantity operation_key))

  defp params(_), do: %{}

  defp return_url do
    case SystemsRuntime.get_env(:salix_web, :public_base_url) do
      url when is_binary(url) and url != "" -> {:ok, url}
      _ -> {:error, :team_seat_return_url_unavailable}
    end
  end

  defp error(conn, {:team_seat_limit_reached, details}),
    do: json(conn, 402, Map.put(details, :error, "team_seat_limit_reached"))

  defp error(conn, {:team_seat_change_unknown, details}),
    do: json(conn, 503, Map.put(details, :error, "team_seat_change_unknown"))

  defp error(conn, reason)
       when reason in [
              :invalid_team_seat_quantity,
              :invalid_team_seat_operation_key,
              :team_seat_change_too_small
            ],
       do: json(conn, 422, %{error: reason})

  defp error(conn, reason)
       when reason in [
              :teams_managed_account,
              :team_seat_price_not_configured,
              :team_seat_subscription_required,
              :team_seat_paid_cycle_required,
              :team_seat_change_pending,
              :team_seat_proration_mismatch,
              :team_seat_change_rejected,
              :team_seat_operation_key_conflict,
              :team_seat_dispute_pending,
              :team_seat_period_changed,
              :team_seat_billing_mode_unsupported,
              :subscription_already_exists,
              :subscription_checkout_pending
            ],
       do: json(conn, 409, %{error: reason})

  defp error(conn, reason)
       when reason in [
              :team_seat_change_unknown,
              :team_seat_subscription_unavailable,
              :billing_unavailable,
              :stripe_not_configured,
              :team_seat_return_url_unavailable
            ],
       do: json(conn, 503, %{error: reason})

  defp error(conn, reason) do
    {status, code} = TeamWorkspaceAdminAuth.http_error(reason)
    json(conn, status, %{error: code})
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
