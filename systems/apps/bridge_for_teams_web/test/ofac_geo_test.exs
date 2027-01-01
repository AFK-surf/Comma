defmodule BridgeForTeamsWeb.OfacGeoTest do
  use BridgeForTeamsWeb.DashboardCase, async: false
  import Plug.Test

  @message "This service is not available in your region due to U.S. sanctions and export control restrictions."
  @org_api "/dashboard/api/v1/orgs/example"

  @login {:get, "/login", :html}
  @team_signup {:get, "/signup/teams", :html}
  @checkout {:post, @org_api <> "/billing/seats/checkout", :json}

  @blocked_countries ~w(CU IR KP SY RU BY cu ir kp sy ru by)
  @blocked_regions ~w(09 14 40 43)

  test "restricted countries and occupied Ukrainian regions are refused on login and payment surfaces" do
    for route <- [@login, @team_signup, @checkout] do
      for country <- @blocked_countries, do: assert_blocked(route, country)
      for region <- @blocked_regions, do: assert_blocked(route, "ua", " #{region} ")
      assert_blocked(route, " ru ")
    end
  end

  test "each authentication and payment entry point applies the restriction" do
    for {method, path} <- [
          {:get, "/login"},
          {:get, "/signup"},
          {:post, "/signup"},
          {:get, "/signup/teams"},
          {:post, "/signup/teams"},
          {:post, "/auth/start"},
          {:get, "/auth/callback"},
          {:get, "/auth/recovery"},
          {:get, "/auth/email"},
          {:post, "/auth/email/send"},
          {:get, "/auth/email/verify"}
        ] do
      assert_blocked({method, path, :html}, "RU")
    end

    for path <- [
          "/v1/cli/auth/device",
          "/v1/cli/auth/device/poll",
          "/dashboard/api/v1/cli/device-login/ABCD-EFGH/approve"
        ] do
      assert_blocked({:post, path, :json}, "RU")
    end

    for {method, path} <- [
          {:post, "billing/seats/checkout"},
          {:patch, "billing/seats"},
          {:post, "billing/topup-checkout"},
          {:post, "billing/setup-checkout"},
          {:post, "billing/setup-intent"},
          {:post, "settings/billing/renew"}
        ] do
      assert_blocked({method, @org_api <> "/" <> path, :json}, "RU")
    end
  end

  test "China, Hong Kong, Macao, and other unrestricted or unknown locations pass the gate" do
    for {country, region} <- [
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
        ] do
      assert request(:get, "/login", country, region).status == 200

      checkout =
        conn(:post, @org_api <> "/billing/seats/checkout")
        |> put_req_header("authorization", "Invalid")
        |> dispatch(country, region)

      assert checkout.status == 401
    end
  end

  test "restricted regions can disable auto top-up" do
    %{org: org, user: user} = org_with_owner_fixture()
    path = "/dashboard/api/v1/orgs/#{org.slug}/billing/auto-topup"

    for {body, status} <- [{%{enabled: true}, 451}, {%{}, 451}, {%{enabled: false}, 200}] do
      response =
        conn(:patch, path, Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> put_private(:plug_skip_csrf_protection, true)
        |> log_in_user(user, onboarded: false)
        |> dispatch("RU", nil)

      assert response.status == status

      case status do
        451 -> assert_region_error(response)
        200 -> assert %{"data" => %{"enabled" => false}} = Jason.decode!(response.resp_body)
      end
    end
  end

  test "logout, settlement, the webhook, billing overview, and probes pass the gate" do
    logout =
      conn(:delete, "/logout")
      |> put_private(:plug_skip_csrf_protection, true)
      |> put_req_header("cf-ipcountry", "RU")
      |> @endpoint.call(@endpoint.init([]))

    assert logout.status == 302

    portal =
      conn(:post, @org_api <> "/settings/billing/portal")
      |> put_req_header("authorization", "Invalid")
      |> dispatch("RU", nil)

    assert portal.status == 401

    for {method, path} <- [
          {:post, "/v1/billing/m2square/webhook"},
          {:get, "/signup/payment"},
          {:get, @org_api <> "/billing/overview"},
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
    assert get_resp_header(response, "cache-control") == ["no-store"]

    case format do
      :json ->
        assert_region_error(response)

      :html ->
        assert ["text/html" <> _] = get_resp_header(response, "content-type")
        assert response.resp_body =~ @message
        refute response.resp_body =~ "<script"
    end
  end

  defp assert_region_error(response) do
    assert ["application/json" <> _] = get_resp_header(response, "content-type")

    assert %{
             "ok" => false,
             "error" => %{"code" => "region_unavailable", "message" => @message}
           } = Jason.decode!(response.resp_body)
  end

  defp request(method, path, country, region \\ nil) do
    dispatch(conn(method, path), country, region)
  end

  defp dispatch(conn, country, region) do
    conn
    |> maybe_location("cf-ipcountry", country)
    |> maybe_location("cf-region-code", region)
    |> @endpoint.call(@endpoint.init([]))
  end

  defp maybe_location(conn, _name, nil), do: conn
  defp maybe_location(conn, name, value), do: put_req_header(conn, name, value)
end
