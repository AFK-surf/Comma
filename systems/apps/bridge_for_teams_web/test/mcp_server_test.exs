defmodule BridgeForTeamsWeb.MCPServerTest do
  @moduledoc """
  The remote MCP server (`POST /mcp`): BFT CLI Bearer authentication with no
  cookie fallback, the JSON-RPC protocol, tool calls that go through the
  dashboard API router with the caller's live org role and org grants, and the
  path checks of `cft_api_call`.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  alias BridgeForTeams.{Accounts, Memberships, Orgs, Repo}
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

  describe "authentication" do
    test "anything but a live CLI Bearer session gets 401 and no cookie",
         %{browser: browser, user: user, org: org, token: token} do
      {:ok, %{token: browser_token}} = Sessions.create(user, [])
      expired = cli_session(user, [org.id])

      Repo.update!(
        AuthSession.changeset(expired.session, %{
          expires_at: DateTime.add(SystemsClock.utc_now(), -60, :second)
        })
      )

      revoked = cli_session(user, [org.id])
      :ok = Sessions.revoke(revoked.token)

      unauthenticated =
        [
          browser,
          build_conn(),
          build_conn() |> put_req_header("authorization", "Bearer nope"),
          build_conn() |> put_req_header("authorization", "Basic Zm9vOmJhcg=="),
          browser |> put_req_header("authorization", "Bearer #{browser_token}"),
          browser |> put_req_header("authorization", "Bearer #{expired.token}"),
          browser |> put_req_header("authorization", "Bearer #{revoked.token}")
        ]

      for conn <- unauthenticated do
        conn = rpc_conn(conn, request("tools/list"))
        assert %{"error" => %{"code" => "unauthenticated"}} = json_response(conn, 401)
        assert [~s(Bearer realm="comma-for-teams")] = get_resp_header(conn, "www-authenticate")
        assert get_resp_header(conn, "set-cookie") == []
      end

      conn = rpc_conn(bearer(token), request("tools/list"))
      assert %{"result" => %{"tools" => [_ | _]}} = json_response(conn, 200)
      assert get_resp_header(conn, "set-cookie") == []
    end

    test "a disabled user is refused", %{user: user, token: token} do
      {:ok, _} = Accounts.update_user(user, %{status: "disabled"})
      assert bearer(token) |> rpc_conn(request("ping")) |> json_response(401)
    end

    test "GET /mcp is 405 with Allow: POST", %{token: token} do
      conn = bearer(token) |> get("/mcp")
      assert json_response(conn, 405)
      assert get_resp_header(conn, "allow") == ["POST"]
    end
  end

  describe "the protocol" do
    test "initialize, notifications, ping and a batch", %{token: token} do
      assert %{
               "id" => 1,
               "result" => %{
                 "protocolVersion" => "2025-03-26",
                 "capabilities" => %{"tools" => %{}},
                 "serverInfo" => %{"name" => "comma-for-teams"}
               }
             } =
               rpc(token, request("initialize", %{"protocolVersion" => "2025-03-26"}))

      conn =
        rpc_conn(bearer(token), %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

      assert response(conn, 202) == ""

      assert %{"id" => 1, "result" => %{}} = rpc(token, request("ping"))

      assert [%{"id" => 1, "result" => %{}}, %{"id" => 2, "error" => %{"code" => -32_601}}] =
               rpc(token, [
                 request("ping"),
                 %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
                 %{"jsonrpc" => "2.0", "id" => 2, "method" => "resources/list"}
               ])
    end

    test "tools/list gives every tool a schema and complete annotations", %{token: token} do
      %{"result" => %{"tools" => tools}} = rpc(token, request("tools/list"))
      assert length(tools) in 25..40

      for tool <- tools do
        assert %{"type" => "object", "properties" => %{}, "required" => required} =
                 tool["inputSchema"]

        assert Enum.all?(required, &Map.has_key?(tool["inputSchema"]["properties"], &1))

        assert %{
                 "readOnlyHint" => read_only,
                 "destructiveHint" => destructive,
                 "idempotentHint" => idempotent,
                 "openWorldHint" => false
               } = tool["annotations"]

        assert is_boolean(read_only) and is_boolean(destructive) and is_boolean(idempotent)
        refute read_only and destructive
      end

      by_name = Map.new(tools, &{&1["name"], &1["annotations"]})
      assert %{"readOnlyHint" => true, "idempotentHint" => true} = by_name["cft_org_overview"]
      assert %{"readOnlyHint" => false, "destructiveHint" => true} = by_name["cft_member_remove"]

      assert %{"readOnlyHint" => false, "destructiveHint" => true, "idempotentHint" => false} =
               by_name["cft_api_call"]

      assert %{"idempotentHint" => false, "destructiveHint" => false} =
               by_name["cft_swarm_create"]

      assert %{"readOnlyHint" => false, "destructiveHint" => true} =
               by_name["cft_member_update"]
    end

    test "JSON-RPC errors", %{token: token} do
      conn = bearer(token) |> put_req_header("content-type", "application/json")

      assert %{"error" => %{"code" => -32_700}} =
               conn |> post("/mcp", "{nope") |> json_response(400)

      assert %{"error" => %{"code" => -32_600}} = rpc(token, %{"id" => 1, "method" => "ping"})
      assert %{"error" => %{"code" => -32_601}} = rpc(token, request("prompts/list"))

      for params <- [
            %{"name" => "cft_nope", "arguments" => %{}},
            %{"name" => "cft_org_overview", "arguments" => %{}},
            %{"name" => "cft_org_overview", "arguments" => %{"org" => "a", "extra" => 1}},
            %{"name" => "cft_member_update", "arguments" => %{"org" => "a", "user_id" => "b"}},
            %{
              "name" => "cft_member_update",
              "arguments" => %{"org" => "a", "user_id" => "b", "role" => "god"}
            }
          ] do
        assert %{"id" => 1, "error" => %{"code" => -32_602}} =
                 rpc(token, request("tools/call", params))
      end
    end
  end

  describe "domain tools" do
    test "read and write through the dashboard API", %{org: org, token: token} do
      assert %{"orgs" => [%{"slug" => slug}]} = ok!(token, "cft_session_info", %{})
      assert slug == org.slug
      assert is_map(ok!(token, "cft_org_overview", %{"org" => org.slug}))

      ok!(token, "cft_org_settings_update", %{"org" => org.slug, "name" => "Renamed by MCP"})
      assert {:ok, %{name: "Renamed by MCP"}} = Orgs.get_org(org.id)
      assert is_map(ok!(token, "cft_org_settings_get", %{"org" => org.slug}))

      swarm = ok!(token, "cft_swarm_create", %{"org" => org.slug, "name" => "Board"})
      assert %{"id" => swarm_id, "name" => "Board"} = swarm

      assert %{"projects" => projects} = ok!(token, "cft_swarms_list", %{"org" => org.slug})
      assert Enum.any?(projects, &(&1["id"] == swarm_id))

      ok!(token, "cft_swarm_settings_update", %{
        "org" => org.slug,
        "swarm_id" => swarm_id,
        "name" => "Board 2"
      })

      assert {:ok, %{name: "Board 2"}} = BridgeForTeams.Projects.get_project(swarm_id)

      for resource <- ~w(agents devices connections) do
        assert is_map(
                 ok!(token, "cft_swarm_resources_list", %{
                   "org" => org.slug,
                   "swarm_id" => swarm_id,
                   "resource" => resource
                 })
               )
      end

      member = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
      assert %{"members" => members} = ok!(token, "cft_members_list", %{"org" => org.slug})
      assert Enum.any?(members, &(&1["user_id"] == member.id))

      ok!(token, "cft_member_update", %{
        "org" => org.slug,
        "user_id" => member.id,
        "role" => "admin"
      })

      assert {:ok, "admin"} = Memberships.org_role(org.id, member.id)

      ok!(token, "cft_member_remove", %{"org" => org.slug, "user_id" => member.id})
      assert {:error, :not_found} = Memberships.org_role(org.id, member.id)

      assert %{"departments" => [%{"id" => dept_id, "name" => "Engineering"}]} =
               ok!(token, "cft_department_manage", %{
                 "org" => org.slug,
                 "action" => "create",
                 "name" => "Engineering"
               })

      assert %{"departments" => [%{"name" => "R&D"}]} =
               ok!(token, "cft_department_manage", %{
                 "org" => org.slug,
                 "action" => "update",
                 "department_id" => dept_id,
                 "name" => "R&D"
               })

      assert %{"departments" => []} =
               ok!(token, "cft_department_manage", %{
                 "org" => org.slug,
                 "action" => "delete",
                 "department_id" => dept_id
               })

      assert %{"error" => %{"code" => -32_602}} =
               call(token, "cft_department_manage", %{"org" => org.slug, "action" => "update"})

      assert is_map(ok!(token, "cft_swarm_governance_get", %{"org" => org.slug}))
    end

    test "the live org role and the org grant decide each call",
         %{user: user, org: org, ungranted: ungranted, token: token, session: session} do
      other_owner = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, other_owner.id, "owner")
      update = %{"org" => org.slug, "name" => "Nope"}

      {:ok, _} = Memberships.put_org_member(org.id, user.id, "member")
      assert %{"status" => 403} = error!(token, "cft_org_settings_update", update)

      refute match?({:error, _}, Memberships.remove_org_member(org.id, user.id))
      assert %{"status" => 404} = error!(token, "cft_org_settings_get", %{"org" => org.slug})

      {:ok, _} = Memberships.put_org_member(org.id, user.id, "owner")
      assert is_map(ok!(token, "cft_org_settings_get", %{"org" => org.slug}))

      assert %{"status" => 404, "code" => "org_not_found"} =
               error!(token, "cft_org_overview", %{"org" => ungranted.slug})

      assert %{"status" => 404, "code" => "org_not_found"} =
               error!(token, "cft_api_call", %{
                 "method" => "GET",
                 "path" => "/orgs/#{String.replace(ungranted.slug, "-", "%2D")}/overview"
               })

      {:ok, _} = CLILogin.revoke_cli_session_org(session, org.id, user.id)

      assert %{"status" => 404, "code" => "org_not_found"} =
               error!(token, "cft_org_overview", %{"org" => org.slug})
    end
  end

  describe "cft_api_call" do
    test "reaches other dashboard API routes", %{org: org, token: token} do
      assert is_map(ok!(token, "cft_api_call", %{"method" => "GET", "path" => "/session"}))

      assert is_map(
               ok!(token, "cft_api_call", %{
                 "method" => "GET",
                 "path" => "/dashboard/api/v1/orgs/#{org.slug}/runners"
               })
             )

      assert %{"status" => 404} =
               error!(token, "cft_api_call", %{"method" => "GET", "path" => "/no-such-route"})
    end

    test "browser-only routes refuse the CLI session, percent-encoded too",
         %{user: user, org: org, token: token} do
      {:ok, %{authorization: authorization}} = CLILogin.start_device_authorization(%{})
      code = authorization.user_code
      other = cli_session(user, [org.id])
      base = "/dashboard/api/v1/orgs/#{org.slug}"

      for {method, path} <- [
            {"GET", "/dashboard/api/v1/cli/device-login/#{code}"},
            {"POST", "/cli/device-login/#{code}/approve"},
            {"GET", "/dashboard/api/v1/onboarding"},
            {"POST", "#{base}/personal-link/approve"},
            {"DELETE", "#{base}/settings/cli-sessions/#{other.session.id}"},
            {"POST", "#{base}/personal%2Dlink/approve"},
            {"DELETE", "#{base}/settings/cli%2Dsessions/#{other.session.id}"},
            {"DELETE", "#{base}/%73ettings/cli-sessions/#{other.session.id}"}
          ] do
        assert %{"status" => 403, "code" => "cli_session_not_allowed"} =
                 error!(token, "cft_api_call", %{"method" => method, "path" => path}),
               "#{method} #{path}"
      end

      assert {:ok, %{status: "pending"}} = CLILogin.get_device_authorization(code)
      assert {:ok, _session} = Sessions.fetch(other.token, touch: false)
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
            {"POST", "#{base}/operators/hire", hire},
            {"PATCH", "#{swarm}/operator", change},
            {"PUT", "#{swarm}/operator/docs/memory", doc},
            {"POST", "/orgs/#{org.slug}/%6Fperators/hire", hire},
            {"PATCH", "#{swarm}/%6Fperator", change},
            {"PUT", "#{swarm}/operator/%64ocs/memory", doc}
          ] do
        assert %{"status" => 403, "code" => "cli_session_not_allowed"} =
                 error!(token, "cft_api_call", %{
                   "method" => method,
                   "path" => path,
                   "body" => body
                 }),
               "#{method} #{path}"
      end

      assert %{operator_role_template: nil} = Repo.get!(BridgeForTeams.Schema.Project, project.id)

      assert [_only] = Repo.get_by(BridgeForTeams.Schema.Project, org_id: org.id) |> List.wrap()

      assert %{"members" => [_ | _]} =
               ok!(token, "cft_api_call", %{
                 "method" => "GET",
                 "path" => "#{base}/operators/hire-options"
               })

      for {method, path, body} <- [
            {"GET", "#{swarm}/operator", nil},
            {"POST", "#{swarm}/operator/pause", %{"paused" => true}}
          ] do
        args = %{"method" => method, "path" => path}
        args = if body, do: Map.put(args, "body", body), else: args

        assert %{"status" => 404, "code" => "operator_not_found"} =
                 error!(token, "cft_api_call", args),
               "#{method} #{path}"
      end

      # On an AI colleague they answer.
      {:ok, _} = BridgeForTeams.Operators.update_operator(org, project, user, change)

      assert %{"operator" => %{"operator" => %{"role_template" => "custom"}}} =
               ok!(token, "cft_api_call", %{"method" => "GET", "path" => "#{swarm}/operator"})

      assert %{"paused" => false} =
               ok!(token, "cft_api_call", %{
                 "method" => "POST",
                 "path" => "#{swarm}/operator/pause",
                 "body" => %{"paused" => false}
               })
    end

    test "paths outside /dashboard/api/v1/ and other methods are refused",
         %{org: org, token: token} do
      for {method, path} <- [
            {"GET", "/dashboard/api/v1/../cli/sessions"},
            {"GET", "/dashboard/api/v1/orgs/#{org.slug}/../../../v1/cli/context"},
            {"GET", "orgs/#{org.slug}/overview"},
            {"GET", "//evil.example/dashboard/api/v1/session"},
            {"GET", "https://evil.example/dashboard/api/v1/session"},
            {"GET", "/dashboard/api/v1/session\\..\\x"},
            {"GET", "/dashboard/api/v1/session\n"},
            {"GET", "/dashboard/api/v1/se\0ssion"},
            {"HEAD", "/dashboard/api/v1/session"},
            {"OPTIONS", "/dashboard/api/v1/session"},
            {"get", "/dashboard/api/v1/session"}
          ] do
        assert %{"error" => %{"code" => -32_602}} =
                 call(token, "cft_api_call", %{"method" => method, "path" => path}),
               inspect({method, path})
      end

      # A path that does not start with the prefix stays under it.
      assert %{"status" => 404} =
               error!(token, "cft_api_call", %{
                 "method" => "GET",
                 "path" => "/dashboard/cli/sessions"
               })

      assert %{"status" => 404} =
               error!(token, "cft_api_call", %{"method" => "GET", "path" => "/v1/cli/context"})
    end
  end

  # ── Helpers ───────────────────────────────────────────────────────────────

  defp cli_session(user, org_ids) do
    {:ok, %{token: token, session: session}} = Sessions.create(user, device: "bft-cli")
    {:ok, _} = CLILogin.grant_cli_session_orgs(session, org_ids, user.id)
    %{token: token, session: session}
  end

  defp bearer(token), do: build_conn() |> put_req_header("authorization", "Bearer #{token}")

  defp request(method, params \\ nil) do
    base = %{"jsonrpc" => "2.0", "id" => 1, "method" => method}
    if params, do: Map.put(base, "params", params), else: base
  end

  defp rpc_conn(conn, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> post("/mcp", Jason.encode!(body))
  end

  defp rpc(token, body), do: token |> bearer() |> rpc_conn(body) |> json_response(200)

  defp call(token, name, args),
    do: rpc(token, request("tools/call", %{"name" => name, "arguments" => args}))

  defp ok!(token, name, args) do
    assert %{
             "result" => %{"isError" => false, "content" => [%{"type" => "text", "text" => text}]}
           } =
             call(token, name, args)

    Jason.decode!(text)
  end

  defp error!(token, name, args) do
    assert %{"result" => %{"isError" => true, "content" => [%{"type" => "text", "text" => text}]}} =
             call(token, name, args)

    refute text =~ token
    Jason.decode!(text)
  end
end
