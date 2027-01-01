defmodule CommaWeb.OfacGeoTest do
  use SystemsClock.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Ecto.Adapters.SQL.Sandbox

  @router CommaWeb.Router
  @message "This service is not available in your region due to U.S. sanctions and export control restrictions."
  @workspace "/v1/comma/workspaces/00000000-0000-0000-0000-000000000001"

  @login {:post, "/v1/comma/auth/email/login", :json}
  @consent {:get, "/oauth2/authorize", :html}
  @checkout {:post, @workspace <> "/billing/checkout", :json}

  @blocked_countries ~w(CU IR KP SY RU BY cu ir kp sy ru by)
  @blocked_regions ~w(09 14 40 43)

  test "restricted countries and occupied Ukrainian regions are refused on login and payment surfaces" do
    for route <- [@login, @consent, @checkout] do
      for country <- @blocked_countries, do: assert_blocked(route, country)
      for region <- @blocked_regions, do: assert_blocked(route, "ua", " #{region} ")
      assert_blocked(route, " ru ")
    end
  end

  test "each authentication and payment entry point applies the restriction" do
    auth_paths = ~w(
      email/login email/verify google/attempt google google/link/verify apple/attempt
      apple apple/link/verify afk-id registration/complete telegram-miniapp watch/pairing
      watch/exchange guest guest/handoff
    )

    for path <- auth_paths, do: assert_blocked({:post, "/v1/comma/auth/" <> path, :json}, "RU")

    for {method, path} <- [
          {:get, "/oauth2/login"},
          {:post, "/oauth2/login"},
          {:get, "/oauth2/login/google/callback"},
          {:get, "/oauth2/login/apple/callback"},
          {:post, "/oauth2/login/apple/callback"},
          {:get, "/oauth2/authorize"},
          {:post, "/oauth2/authorize"}
        ] do
      assert_blocked({method, path, :html}, "RU")
    end

    assert_blocked({:post, "/oauth2/token", :json}, "RU")

    for action <- ~w(request verify) do
      path = "/v1/comma/public/collaborations/invites/example/otp/" <> action
      assert_blocked({:post, path, :json}, "RU")
    end

    for {method, path} <- [
          {:post, "billing/checkout"},
          {:post, "billing/subscription/change"},
          {:post, "billing/subscription/preview"},
          {:post, "billing/redeem"},
          {:post, "billing/store/intent"},
          {:post, "team-admin/seats/checkout"},
          {:patch, "team-admin/seats"}
        ] do
      assert_blocked({method, @workspace <> "/" <> path, :json}, "RU")
    end
  end

  test "China, Hong Kong, Macao, and other unrestricted or unknown locations pass the gate" do
    allowed = [
      {"CN", nil},
      {"HK", nil},
      {"MO", nil},
      {"US", "43"},
      {"UA", nil},
      {"UA", "30"},
      {nil, "43"},
      {"", nil},
      {"XX", nil},
      {"T1", nil},
      {"RUS", nil},
      {"ſY", nil}
    ]

    for {method, path, _format} <- [@login, @consent, @checkout],
        {country, region} <- allowed do
      refute request(method, path, country, region).status == 451
    end
  end

  test "restricted regions can disable auto top-up" do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "auto-topup@example.com"})
    {:ok, session} = Comma.Accounts.create_session(user["id"])

    # The missing workspace returns 404 when the request passes the region check.
    for {body, status} <- [{%{enabled: true}, 451}, {%{}, 451}, {%{enabled: false}, 404}] do
      response =
        conn(:put, @workspace <> "/billing/auto-topup", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer " <> session["token"])
        |> put_req_header("cf-ipcountry", "RU")
        |> @router.call(@router.init([]))

      assert response.status == status
    end
  end

  test "webhooks, cancellations, settlement, reads, session management, and probes pass the gate" do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)

    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Sandbox.start_owner!(BillingCore.Repo)
    on_exit(fn -> Sandbox.stop_owner(billing_owner) end)

    for {method, path} <- [
          {:post, "/v1/comma/billing/stripe/webhook"},
          {:post, "/v1/comma/billing/apple/notifications"},
          {:post, @workspace <> "/billing/subscription/cancel"},
          {:post, @workspace <> "/billing/portal"},
          {:post, @workspace <> "/team-admin/seats/portal"},
          {:post, @workspace <> "/billing/store/transactions"},
          {:get, "/v1/comma/billing/plans"},
          {:get, @workspace <> "/billing/summary"},
          {:get, @workspace <> "/billing/auto-topup"},
          {:post, "/v1/comma/auth/logout"},
          {:delete, "/v1/comma/auth/sessions/session"},
          {:post, "/v1/comma/auth/sessions/revoke-all"},
          {:get, "/v1/comma/auth/session"},
          {:get, "/v1/comma/auth/sessions"},
          {:get, "/live"},
          {:get, "/ready"},
          {:get, "/health"}
        ] do
      refute request(method, path, "RU").status == 451
    end
  end

  defp assert_blocked({method, path, format}, country, region \\ nil) do
    response = request(method, path, country, region)

    assert response.status == 451, "#{method} #{path} with #{country}/#{region}"
    assert response.halted
    assert [cache_control] = get_resp_header(response, "cache-control")
    assert "no-store" in String.split(cache_control, ", ", trim: true)

    case format do
      :json ->
        assert ["application/json" <> _] = get_resp_header(response, "content-type")

        assert Jason.decode!(response.resp_body) == %{
                 "error" => "region_unavailable",
                 "message" => @message
               }

      :html ->
        assert ["text/html" <> _] = get_resp_header(response, "content-type")
        assert response.resp_body =~ @message
        refute response.resp_body =~ "<script"
    end
  end

  defp request(method, path, country, region \\ nil) do
    conn(method, path)
    |> maybe_location("cf-ipcountry", country)
    |> maybe_location("cf-region-code", region)
    |> @router.call(@router.init([]))
  end

  defp maybe_location(conn, _name, nil), do: conn
  defp maybe_location(conn, name, value), do: put_req_header(conn, name, value)
end
