defmodule BridgeForTeamsWeb.DashboardAPISlackOnboardingTest do
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  alias BridgeForTeams.{Memberships, Observability, Projects}
  alias SalixIM.ProviderConnects

  defmodule StubClient do
    @moduledoc false
    use BridgeForTeams.TestSupport.CanonicalAgentClient

    def list_group_im_connects(_group_id, "slack") do
      {:ok,
       [
         %{
           "connect_id" => "con_slack_api_1",
           "provider" => "slack",
           "app_id" => "A01234567",
           "signing_secret_configured" => true,
           "oauth_completed_at" => 1_700_000_000_000,
           "oauth_bot_scopes" => %{
             "status" => "known",
             "scopes" => BridgeForTeams.RunChecks.required_slack_bot_scopes()
           }
         }
       ]}
    end

    def list_group_im_connects(_group_id, _provider), do: {:ok, []}

    def slack_bot_health(params) do
      record_call(:slack_bot_health, params)

      {:ok,
       %{
         "ok" => true,
         "token_live" => true,
         "bot_id" => "B01",
         "workspace_id" => "T01",
         "channels_joined" => 1,
         "channels_truncated" => false,
         "checked_at" => "2026-12-29T00:00:00Z"
       }}
    end

    def slack_public_channels(params) do
      record_call(:slack_public_channels, params)

      case SystemsRuntime.get_env(:bridge_for_teams_core, :test_slack_public_channels_result) do
        nil ->
          {:ok,
           %{
             "connect_id" => params["connect_id"],
             "channels" => [
               %{
                 "id" => "C01ENG",
                 "name" => "eng",
                 "is_member" => false,
                 "num_members" => 10,
                 "is_ext_shared" => false
               }
             ],
             "truncated" => false
           }}

        override ->
          override
      end
    end

    def slack_join_channels(%{"channel_ids" => ids} = params)
        when is_list(ids) and length(ids) > 10 do
      record_call(:slack_join_channels, params)
      {:error, :too_many_channels}
    end

    def slack_join_channels(%{"channel_ids" => ids, "enable_triage" => enable_triage?} = params) do
      record_call(:slack_join_channels, params)

      case SystemsRuntime.get_env(:bridge_for_teams_core, :test_slack_join_channels_result) do
        nil ->
          {:ok,
           %{
             "connect_id" => params["connect_id"],
             "triage_enabled" => enable_triage?,
             "results" =>
               Enum.map(ids, fn id ->
                 %{
                   "channel_id" => id,
                   "ok" => true,
                   "name" => "eng",
                   "is_ext_shared" => false,
                   "triage_enabled" => enable_triage?,
                   "triage_skipped_reason" => nil,
                   "error" => nil
                 }
               end)
           }}

        override ->
          override
      end
    end

    defp record_call(name, params) do
      if pid = SystemsRuntime.get_env(:bridge_for_teams_core, :test_slack_api_recorder) do
        Agent.update(pid, &[{name, params} | &1])
      end
    end
  end

  defmodule E2EMockSlack do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, raw, conn} = read_body(conn)
      params = parse_params(conn, raw)
      sent_agent = Keyword.fetch!(opts, :sent_agent)

      {status, body} =
        case conn.request_path do
          "/api/oauth.v2.access" ->
            {200,
             %{
               "ok" => true,
               "access_token" => "xoxb-e2e-token",
               "bot_user_id" => "U01BOT",
               "team" => %{"id" => "T01E2E", "name" => "E2E Workspace"},
               "authed_user" => %{"id" => "U01IT"},
               "scope" =>
                 "chat:write,im:write,users:read,users:read.email,channels:read,channels:join,channels:history,groups:read,groups:history"
             }}

          "/api/auth.test" ->
            {200,
             %{
               "ok" => true,
               "bot_id" => "B01E2E",
               "user_id" => "U01BOT",
               "user" => "comma",
               "team_id" => "T01E2E",
               "url" => "https://e2e.slack.com/"
             }}

          "/api/users.lookupByEmail" ->
            case params["email"] do
              "lead@example.com" ->
                {200, %{"ok" => true, "user" => %{"id" => "U02LEAD", "team_id" => "T01E2E"}}}

              "installer@example.com" ->
                {200, %{"ok" => true, "user" => %{"id" => "U01IT", "team_id" => "T01E2E"}}}

              _ ->
                {200, %{"ok" => false, "error" => "users_not_found"}}
            end

          "/api/users.info" ->
            uid = params["user"]

            {200,
             %{
               "ok" => true,
               "user" => %{
                 "id" => uid,
                 "team_id" => "T01E2E",
                 "is_bot" => false,
                 "is_app_user" => false,
                 "deleted" => false
               }
             }}

          "/api/conversations.open" ->
            {200, %{"ok" => true, "channel" => %{"id" => "D_" <> params["users"]}}}

          "/api/chat.postMessage" ->
            Agent.update(sent_agent, fn list ->
              list ++ [{params["channel"], params["text"], params["metadata"]}]
            end)

            {200, %{"ok" => true, "channel" => params["channel"], "ts" => "1700000000.000100"}}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end

    defp parse_params(conn, raw) do
      case get_req_header(conn, "content-type") do
        ["application/json" <> _] -> Jason.decode!(raw)
        _ -> URI.decode_query(raw)
      end
    end
  end

  setup %{conn: conn} do
    previous_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, StubClient)
    {:ok, recorder} = Agent.start_link(fn -> [] end)
    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_api_recorder, recorder)

    on_exit(fn ->
      if previous_client,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous_client),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)

      SystemsRuntime.delete_env(:bridge_for_teams_core, :test_slack_api_recorder)
      SystemsRuntime.delete_env(:bridge_for_teams_core, :test_slack_public_channels_result)
      SystemsRuntime.delete_env(:bridge_for_teams_core, :test_slack_join_channels_result)
    end)

    SalixStore.S3.Fake.reset()
    %{conn: conn, org: org, user: user} = register_and_log_in_user(%{conn: conn})
    {:ok, project} = Projects.create_project(org.id, %{"name" => "Swarm", "slug" => "swarm"})

    {:ok, conn: conn, org: org, project: project, user: user, recorder: recorder}
  end

  test "POST bot-checks passes params and persists Observability under project subject",
       %{conn: conn, org: org, project: project, recorder: recorder} do
    path =
      "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/connections/slack/con_slack_api_1/bot-checks"

    body = conn |> post(path, %{}) |> json_response(200)
    checks = body["data"]["checks"]
    assert checks["surface"] == "slack_bot"
    assert body["data"]["recorded"] == true

    assert Enum.map(checks["gates"], & &1["gate_id"]) ==
             ~w(credentials token_live scopes channels_joined)

    assert Enum.all?(checks["gates"], &(&1["status"] == "ok"))

    assert [{:slack_bot_health, params}] = Agent.get(recorder, & &1)
    assert params["tenant_id"] == org.salix_tenant_id
    assert params["group_id"] == project.salix_group_id
    assert params["connect_id"] == "con_slack_api_1"

    [persisted | _] = Observability.list_check_results(org.id, project_id: project.id, limit: 5)
    assert persisted.surface == "slack_bot"
    assert persisted.subject_type == "project"
    assert persisted.subject_id == project.id
  end

  test "GET public-channels and POST join-channels enforce params, limits, and 503 on unavailable",
       %{conn: conn, org: org, project: project, recorder: recorder} do
    pub_path =
      "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/connections/slack/con_slack_api_1/public-channels"

    join_path =
      "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/connections/slack/con_slack_api_1/join-channels"

    body = conn |> get(pub_path) |> json_response(200)
    assert [%{"id" => "C01ENG", "name" => "eng"}] = body["data"]["channels"]

    ok_body =
      conn
      |> post(join_path, %{"channel_ids" => ["C01ENG"], "enable_triage" => true})
      |> json_response(200)

    assert ok_body["data"]["triage_enabled"] == true

    calls = Agent.get(recorder, & &1)

    assert Enum.any?(calls, fn {k, p} ->
             k == :slack_join_channels and p["channel_ids"] == ["C01ENG"] and
               p["enable_triage"] == true
           end)

    eleven = Enum.map(1..11, &"C000000#{String.pad_leading(Integer.to_string(&1), 2, "0")}")

    assert %{"error" => %{"code" => "too_many_channels"}} =
             conn
             |> post(join_path, %{"channel_ids" => eleven, "enable_triage" => false})
             |> json_response(422)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :test_slack_public_channels_result,
      {:error, :unavailable}
    )

    assert %{"error" => %{"code" => "backend_unavailable"}} =
             conn |> get(pub_path) |> json_response(503)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :test_slack_join_channels_result,
      {:error, :unavailable}
    )

    assert %{"error" => %{"code" => "backend_unavailable"}} =
             conn
             |> post(join_path, %{"channel_ids" => ["C01ENG"], "enable_triage" => false})
             |> json_response(503)
  end

  test "authorization boundaries: member gets 403, outsider and cross-project connect get 404",
       %{conn: conn, org: org, project: project, recorder: recorder} do
    bot_checks =
      "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/connections/slack/con_slack_api_1/bot-checks"

    pub_channels =
      "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/connections/slack/con_slack_api_1/public-channels"

    join_channels =
      "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/connections/slack/con_slack_api_1/join-channels"

    # Org member with non-admin project role -> 403 on all 3 endpoints, 0 downstream calls
    member = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")

    assert build_conn() |> log_in_user(member) |> post(bot_checks, %{}) |> json_response(403)
    assert build_conn() |> log_in_user(member) |> get(pub_channels) |> json_response(403)

    assert build_conn()
           |> log_in_user(member)
           |> post(join_channels, %{"channel_ids" => ["C01ENG"], "enable_triage" => false})
           |> json_response(403)

    assert Agent.get(recorder, & &1) == []

    # Outsider not in org -> 404
    outsider = user_fixture()
    assert build_conn() |> log_in_user(outsider) |> post(bot_checks, %{}) |> json_response(404)

    # Real connect belonging to ANOTHER project in the same org -> 404 on all 3 endpoints with 0 Slack HTTP calls
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, BridgeForTeams.Salix.Erpc)
    slack_http_hits = :atomics.new(1, [])
    prev_slack_url = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)

    counter_server =
      start_supervised!(
        {Bandit,
         plug: fn conn, _opts ->
           :atomics.add(slack_http_hits, 1, 1)
           Plug.Conn.send_resp(conn, 500, "{}")
         end,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false},
        id: :cross_project_slack_counter
      )

    {:ok, {_ip, cport}} = ThousandIsland.listener_info(counter_server)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{cport}/api")

    on_exit(fn ->
      if prev_slack_url,
        do: SystemsRuntime.put_env(:salix_im, :slack_api_base_url, prev_slack_url),
        else: SystemsRuntime.delete_env(:salix_im, :slack_api_base_url)
    end)

    {:ok, project_b} =
      Projects.create_project(org.id, %{"name" => "Swarm B", "slug" => "swarm-b"})

    assert conn
           |> post(
             "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project_b.id}/connections/slack",
             %{
               "app_name" => "Comma B",
               "app_id" => "A0PROJB001",
               "client_id" => "cid_b",
               "client_secret" => "csec_b",
               "signing_secret" => "ssec_b",
               "member_scope" => "organization"
             }
           )
           |> json_response(201)

    {:ok, [connect_b]} =
      ProviderConnects.list_group_im_connects(project_b.salix_group_id, "slack")

    b_id = connect_b["connect_id"]

    assert conn
           |> post(
             "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/connections/slack/#{b_id}/bot-checks",
             %{}
           )
           |> json_response(404)

    assert conn
           |> get(
             "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/connections/slack/#{b_id}/public-channels"
           )
           |> json_response(404)

    assert conn
           |> post(
             "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/connections/slack/#{b_id}/join-channels",
             %{"channel_ids" => ["C01ENG"], "enable_triage" => false}
           )
           |> json_response(404)

    assert :atomics.get(slack_http_hits, 1) == 0
  end

  test "e2e create_slack -> ProjectIMConnects -> real SalixWeb OAuth callback -> Bandit Slack dual-persona DMs",
       %{conn: conn, org: org, project: project} do
    # Use real Salix Erpc client so create_slack flows through ProjectIMConnects -> ProviderConnects.
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, BridgeForTeams.Salix.Erpc)
    {:ok, sent_agent} = Agent.start_link(fn -> [] end)

    previous_slack_url = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)

    server =
      start_supervised!(
        {Bandit,
         plug: {E2EMockSlack, sent_agent: sent_agent},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}/api")

    on_exit(fn ->
      if previous_slack_url,
        do: SystemsRuntime.put_env(:salix_im, :slack_api_base_url, previous_slack_url),
        else: SystemsRuntime.delete_env(:salix_im, :slack_api_base_url)
    end)

    create_path =
      "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/connections/slack"

    assert conn
           |> post(create_path, %{
             "app_name" => "Comma",
             "app_id" => "A0E2E0001",
             "client_id" => "cid_e2e_1",
             "client_secret" => "csec_e2e_1",
             "signing_secret" => "ssec_e2e_1",
             "member_scope" => "organization",
             "initiator_email" => "lead@example.com"
           })
           |> json_response(201)

    {:ok, [created]} = ProviderConnects.list_group_im_connects(project.salix_group_id, "slack")
    assert created["app_id"] == "A0E2E0001"

    {:ok, raw_connect} =
      ProviderConnects.get_active_connect_by_id(
        project.salix_group_id,
        created["connect_id"],
        "slack"
      )

    assert raw_connect["initiator_email"] == "lead@example.com"
    oauth_state = raw_connect["oauth_state"]
    assert is_binary(oauth_state) and oauth_state != ""

    # Hit the real SalixWeb.Router OAuth callback endpoint.
    oauth_conn =
      Plug.Test.conn(:get, "/v1/im/slack/oauth/callback?state=#{oauth_state}&code=code_e2e_1")
      |> SalixWeb.Router.call(SalixWeb.Router.init([]))

    assert oauth_conn.status == 200

    # Deterministically await any async onboarding tasks spawned under SalixIM.OnboardingTasks.
    for pid <- SystemsRuntime.TaskSupervisor.children(SalixIM.OnboardingTasks) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      end
    end

    raw_sent = Agent.get(sent_agent, & &1)
    assert length(raw_sent) == 2

    [
      {"D_U01IT", it_text, it_meta_raw},
      {"D_U02LEAD", lead_text, lead_meta_raw}
    ] = raw_sent

    it_meta = if is_binary(it_meta_raw), do: Jason.decode!(it_meta_raw), else: it_meta_raw
    lead_meta = if is_binary(lead_meta_raw), do: Jason.decode!(lead_meta_raw), else: lead_meta_raw

    assert it_text == "Comma is now connected to E2E Workspace."
    assert lead_text =~ "/invite"
    assert it_meta["event_type"] == "comma_delivery"
    assert is_binary(it_meta["event_payload"]["operation_ref"])
    assert lead_meta["event_type"] == "comma_delivery"
    assert is_binary(lead_meta["event_payload"]["operation_ref"])

    assert it_meta["event_payload"]["operation_ref"] !=
             lead_meta["event_payload"]["operation_ref"]

    # Resync same app with installer@example.com (same person as U01IT) and verify initiator_email updates.
    assert conn
           |> post(create_path, %{
             "app_name" => "Comma",
             "app_id" => "A0E2E0001",
             "client_id" => "cid_e2e_1",
             "client_secret" => "csec_e2e_1",
             "signing_secret" => "ssec_e2e_1",
             "member_scope" => "organization",
             "initiator_email" => "installer@example.com"
           })
           |> json_response(201)

    {:ok, resynced_raw} =
      ProviderConnects.get_active_connect_by_id(
        project.salix_group_id,
        created["connect_id"],
        "slack"
      )

    assert resynced_raw["initiator_email"] == "installer@example.com"
  end
end
