defmodule BridgeForTeamsWeb.DashboardAPIBearerAuthTest do
  @moduledoc """
  The dashboard JSON API (`/dashboard/api/v1`) with a BFT CLI Bearer session:
  org-scoped reads and writes for granted orgs under the caller's live org
  role, no session cookie, no fallback to the browser cookie, the org grant
  boundary, and the browser-only routes. Also the unchanged browser cookie and
  CSRF path.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  import Ecto.Query

  alias BridgeForTeams.{Accounts, Memberships, Repo}
  alias BridgeForTeams.Auth.Sessions
  alias BridgeForTeams.CLI.Login, as: CLILogin
  alias BridgeForTeams.Schema.AuthSession

  setup %{conn: conn} do
    %{user: user, org: org} = org_with_owner_fixture()
    complete_onboarding(user)
    ungranted = org_fixture()
    {:ok, _} = Memberships.put_org_member(ungranted.id, user.id, "owner")
    %{token: token, session: session} = cli_session(user, [org.id])

    %{
      browser: log_in_user(conn, user),
      user: user,
      org: org,
      ungranted: ungranted,
      token: token,
      session: session
    }
  end

  describe "a CLI Bearer session on a granted org" do
    test "reads and writes under the caller's org role and sets no cookie",
         %{org: org, token: token} do
      base = "/dashboard/api/v1/orgs/#{org.slug}"

      for path <- ["#{base}/overview", "#{base}/members", "#{base}/settings/general"] do
        conn = bearer(token) |> get(path)
        assert %{"ok" => true} = json_response(conn, 200)
        assert get_resp_header(conn, "set-cookie") == []
      end

      conn = bearer(token) |> patch("#{base}/settings/general", %{"name" => "Renamed by CLI"})
      assert %{"ok" => true} = json_response(conn, 200)
      assert get_resp_header(conn, "set-cookie") == []
      assert {:ok, %{name: "Renamed by CLI"}} = BridgeForTeams.Orgs.get_org(org.id)

      conn = bearer(token) |> post("#{base}/departments", %{"name" => "Engineering"})
      assert %{"departments" => [%{"name" => "Engineering"}]} = json_response(conn, 201)["data"]
      assert get_resp_header(conn, "set-cookie") == []

      conn =
        bearer(token)
        |> get("#{base}/billing/usage-audit/export", %{"format" => "json"})

      assert response(conn, 200)
      assert get_resp_header(conn, "set-cookie") == []
    end

    test "resolves the locale without a session", %{org: org, token: token} do
      conn =
        bearer(token)
        |> put_req_header("accept-language", "zh-CN")
        |> get("/dashboard/api/v1/orgs/#{org.slug}/overview")

      assert json_response(conn, 200)["ok"]
      assert conn.assigns.locale == "zh_Hans"
      assert get_resp_header(conn, "set-cookie") == []
    end

    test "GET /session lists only the granted orgs where the user is a member",
         %{user: user, org: org, token: token, session: session} do
      left = org_fixture()
      {:ok, _} = Memberships.put_org_member(left.id, user.id, "member")
      {:ok, _} = CLILogin.grant_cli_session_orgs(session, [left.id], user.id)
      refute match?({:error, _}, Memberships.remove_org_member(left.id, user.id))

      conn = bearer(token) |> get("/dashboard/api/v1/session")
      assert %{"orgs" => [%{"slug" => slug}]} = json_response(conn, 200)["data"]
      assert slug == org.slug
      assert get_resp_header(conn, "set-cookie") == []

      context = bearer(token) |> get("/dashboard/api/v1/orgs/#{org.slug}/context")
      assert [%{"slug" => ^slug}] = json_response(context, 200)["data"]["orgs"]
    end

    test "the live org role decides each request", %{user: user, org: org, token: token} do
      path = "/dashboard/api/v1/orgs/#{org.slug}/settings/general"
      other_owner = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, other_owner.id, "owner")

      {:ok, _} = Memberships.put_org_member(org.id, user.id, "member")
      assert bearer(token) |> patch(path, %{"name" => "Nope"}) |> json_response(403)

      refute match?({:error, _}, Memberships.remove_org_member(org.id, user.id))
      assert bearer(token) |> get(path) |> json_response(404)

      {:ok, _} = Memberships.put_org_member(org.id, user.id, "owner")
      assert bearer(token) |> get(path) |> json_response(200)

      {:ok, _} = Accounts.update_user(user, %{status: "disabled"})

      assert %{"error" => %{"code" => "unauthenticated"}} =
               bearer(token) |> get(path) |> json_response(401)
    end
  end

  describe "the CLI org grant" do
    test "an ungranted org answers like an unknown org",
         %{ungranted: ungranted, token: token} do
      ungranted_conn = bearer(token) |> get("/dashboard/api/v1/orgs/#{ungranted.slug}/overview")
      unknown_conn = bearer(token) |> get("/dashboard/api/v1/orgs/no-such-org/overview")

      assert json_response(ungranted_conn, 404) == json_response(unknown_conn, 404)
      assert %{"error" => %{"code" => "org_not_found"}} = json_response(ungranted_conn, 404)

      export =
        bearer(token)
        |> get("/dashboard/api/v1/orgs/#{ungranted.slug}/billing/usage-audit/export")

      assert export.status == 404
    end

    test "a revoked grant ends access", %{user: user, org: org, token: token, session: session} do
      {:ok, _} = CLILogin.revoke_cli_session_org(session, org.id, user.id)
      assert bearer(token) |> get("/dashboard/api/v1/orgs/#{org.slug}/overview") |> response(404)
    end
  end

  describe "an Authorization header never falls back to the browser cookie" do
    test "invalid, non-CLI, expired and revoked tokens get 401",
         %{browser: browser, user: user, org: org, session: session, token: token} do
      path = "/dashboard/api/v1/orgs/#{org.slug}/overview"
      assert browser |> get(path) |> json_response(200)

      {:ok, %{token: browser_token}} = Sessions.create(user, [])

      for header <- ["Bearer nope", "Bearer ", "Basic Zm9vOmJhcg==", "Bearer #{browser_token}"] do
        conn = browser |> put_req_header("authorization", header) |> get(path)
        assert %{"error" => %{"code" => "unauthenticated"}} = json_response(conn, 401)
        assert get_resp_header(conn, "set-cookie") == []
      end

      expired = cli_session(user, [org.id])

      Repo.update!(
        AuthSession.changeset(expired.session, %{
          expires_at: DateTime.add(SystemsClock.utc_now(), -60, :second)
        })
      )

      assert browser |> with_bearer(expired.token) |> get(path) |> json_response(401)

      :ok = Sessions.revoke(token)
      assert browser |> with_bearer(token) |> get(path) |> json_response(401)
    end
  end

  describe "browser-only routes" do
    test "reject a CLI session", %{org: org, token: token} do
      {:ok, %{authorization: authorization}} = CLILogin.start_device_authorization(%{})
      code = authorization.user_code

      for {method, path} <- [
            {:get, "/dashboard/api/v1/cli/device-login/#{code}"},
            {:post, "/dashboard/api/v1/cli/device-login/#{code}/approve"},
            {:post, "/dashboard/api/v1/orgs/#{org.slug}/personal-link/approve"},
            {:delete, "/dashboard/api/v1/orgs/#{org.slug}/settings/cli-sessions/x"},
            # No agent or MCP tool reads what the inbound gate refused.
            {:get,
             "/dashboard/api/v1/orgs/#{org.slug}/data-policy/00000000-0000-0000-0000-000000000001/recent-blocks"},
            {:get,
             "/dashboard/api/v1/orgs/#{org.slug}/data-policy/00000000-0000-0000-0000-000000000001/pending-requests"},
            {:get, "/dashboard/api/v1/onboarding"},
            {:post, "/dashboard/api/v1/onboarding/skip"},
            {:get, "/dashboard/cli/sessions"},
            {:delete, "/dashboard/cli/sessions/x"}
          ] do
        conn = bearer(token) |> dispatch(@endpoint, method, path, %{})

        assert %{"error" => %{"code" => "cli_session_not_allowed"}} = json_response(conn, 403),
               "#{method} #{path}"
      end

      assert {:ok, %{status: "pending"}} = CLILogin.get_device_authorization(code)
    end

    test "reject a CLI session on percent-encoded paths",
         %{user: user, org: org, ungranted: ungranted, token: token} do
      other = cli_session(user, [org.id])
      base = "/dashboard/api/v1/orgs/#{org.slug}"

      for {method, path} <- [
            {:post, "#{base}/personal%2Dlink/approve"},
            {:delete, "#{base}/settings/cli%2Dsessions/#{other.session.id}"},
            {:delete, "#{base}/%73ettings/cli-sessions/#{other.session.id}"}
          ] do
        conn = bearer(token) |> dispatch(@endpoint, method, path, %{})

        assert %{"error" => %{"code" => "cli_session_not_allowed"}} = json_response(conn, 403),
               "#{method} #{path}"
      end

      assert {:ok, _session} = Sessions.fetch(other.token, touch: false)

      encoded_slug = String.replace(ungranted.slug, "-", "%2D")

      assert bearer(token)
             |> get("/dashboard/api/v1/orgs/#{encoded_slug}/overview")
             |> json_response(404)
    end

    test "an AI colleague's text is written only in a browser; reads and pause stay open",
         %{user: user, org: org, token: token} do
      {:ok, project} =
        BridgeForTeams.Projects.create_project(org.id, %{"name" => "Ops"},
          creator_user_id: user.id
        )

      base = "/dashboard/api/v1/orgs/#{org.slug}"
      swarm = "#{base}/projects/#{project.id}"
      hire = %{"name" => "Support", "role_template" => "custom", "charter" => "Answer tickets."}
      change = %{"role_template" => "custom", "charter" => "Answer tickets."}
      doc = %{"content" => "# Plan", "base_revision" => nil}

      for {method, path, body} <- [
            {:post, "#{base}/operators/hire", hire},
            {:patch, "#{swarm}/operator", change},
            {:put, "#{swarm}/operator/docs/plan", doc},
            {:post, "#{base}/%6Fperators/hire", hire},
            {:patch, "#{swarm}/%6Fperator", change},
            {:put, "#{swarm}/operator/%64ocs/plan", doc}
          ] do
        conn = bearer(token) |> dispatch(@endpoint, method, path, body)

        assert %{"error" => %{"code" => "cli_session_not_allowed"}} = json_response(conn, 403),
               "#{method} #{path}"
      end

      assert [%{operator_role_template: nil}] =
               Repo.all(from(p in BridgeForTeams.Schema.Project, where: p.org_id == ^org.id))

      assert %{"data" => %{"members" => [_ | _]}} =
               bearer(token) |> get("#{base}/operators/hire-options") |> json_response(200)

      # Reached, not refused: this Swarm is no AI colleague.
      assert %{"error" => %{"code" => "operator_not_found"}} =
               bearer(token) |> get("#{swarm}/operator") |> json_response(404)

      assert %{"error" => %{"code" => "operator_not_found"}} =
               bearer(token)
               |> post("#{swarm}/operator/pause", %{"paused" => true})
               |> json_response(404)

      # On an AI colleague they answer (a pause with the real Salix:
      # DashboardAPIOperatorsTest).
      {:ok, _} = BridgeForTeams.Operators.update_operator(org, project, user, change)

      assert %{"data" => %{"operator" => %{"operator" => %{"role_template" => "custom"}}}} =
               bearer(token) |> get("#{swarm}/operator") |> json_response(200)

      assert %{"data" => %{"paused" => false}} =
               bearer(token)
               |> post("#{swarm}/operator/pause", %{"paused" => false})
               |> json_response(200)
    end

    test "the org-scoped onboarding checklist stays open", %{org: org, token: token} do
      assert bearer(token)
             |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding")
             |> json_response(200)
    end
  end

  describe "the browser cookie session" do
    test "reads and writes with the CSRF token and refuses writes without it",
         %{browser: browser, org: org} do
      path = "/dashboard/api/v1/orgs/#{org.slug}/settings/general"
      assert browser |> get(path) |> json_response(200)

      page = get(browser, "/orgs/#{org.slug}/settings")

      [_, csrf] =
        Regex.run(~r/<meta name="csrf-token" content="([^"]+)"/, html_response(page, 200))

      conn = page |> recycle() |> put_private(:plug_skip_csrf_protection, false)

      assert_error_sent(403, fn -> patch(conn, path, %{"name" => "No token"}) end)

      assert %{"ok" => true} =
               conn
               |> put_req_header("x-csrf-token", csrf)
               |> patch(path, %{"name" => "With token"})
               |> json_response(200)

      assert {:ok, %{name: "With token"}} = BridgeForTeams.Orgs.get_org(org.id)
    end
  end

  defp cli_session(user, org_ids) do
    {:ok, %{token: token, session: session}} = Sessions.create(user, device: "bft-cli")
    {:ok, _} = CLILogin.grant_cli_session_orgs(session, org_ids, user.id)
    %{token: token, session: session}
  end

  defp bearer(token), do: build_conn() |> with_bearer(token)

  defp with_bearer(conn, token) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer #{token}")
  end
end
