defmodule BridgeForTeamsWeb.DashboardAPISlackOneTokenTest do
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  import ExUnit.CaptureLog

  alias BridgeForTeams.{Memberships, Observability, Projects, TestBandit}
  alias BridgeForTeams.Salix.Reconciler

  defmodule FakeSlackWebAPI do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_opts \\ []) do
      Agent.start_link(fn -> %{handler: nil, requests: [], waiters: []} end, name: __MODULE__)
    end

    def reset(handler) do
      waiters =
        Agent.get_and_update(__MODULE__, fn state ->
          {state.waiters, %{handler: handler, requests: [], waiters: []}}
        end)

      Enum.each(waiters, &send(&1, :release))
      :ok
    end

    def release_waiters do
      waiters =
        Agent.get_and_update(__MODULE__, fn state ->
          {state.waiters, %{state | waiters: []}}
        end)

      Enum.each(waiters, &send(&1, :release))
      :ok
    end

    def requests, do: Agent.get(__MODULE__, &Enum.reverse(&1.requests))

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      method = String.trim_leading(conn.request_path, "/")
      params = URI.decode_query(raw)
      auth = get_req_header(conn, "authorization") |> List.first()
      req = %{method: method, params: params, authorization: auth}

      handler =
        Agent.get_and_update(__MODULE__, fn state ->
          {state.handler, %{state | requests: [req | state.requests]}}
        end)

      case handler.(method, req) do
        {:block, status, body} ->
          Agent.update(__MODULE__, &%{&1 | waiters: [self() | &1.waiters]})

          receive do
            :release -> :ok
          end

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, JSON.encode!(body))

        {status, headers, body} when is_list(headers) ->
          conn =
            Enum.reduce(headers, conn, fn {k, v}, acc -> put_resp_header(acc, k, v) end)

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, JSON.encode!(body))

        {status, body} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, JSON.encode!(body))
      end
    end
  end

  defmodule MixedVersionSalixClient do
    @moduledoc false
    defdelegate get_group(group_id), to: BridgeForTeams.Salix.Erpc
    defdelegate list_group_im_connects(group_id, provider), to: BridgeForTeams.Salix.Erpc
  end

  defmodule UnavailableSalixClient do
    @moduledoc false
    defdelegate get_group(group_id), to: BridgeForTeams.Salix.Erpc
    defdelegate list_group_im_connects(group_id, provider), to: BridgeForTeams.Salix.Erpc

    def create_slack_connect_from_config_token(_tenant_id, _group_id, _attrs) do
      {:error, :unavailable}
    end
  end

  setup %{conn: conn} do
    prev_slack_url = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
    prev_public_url = SystemsRuntime.get_env(:salix_im, :public_base_url)
    prev_req_opts = SystemsRuntime.get_env(:salix_im, :slack_req_options)
    prev_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)

    start_supervised!(FakeSlackWebAPI)

    %{pid: bandit, url: url} =
      TestBandit.start_unlinked!(
        plug: FakeSlackWebAPI,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, url)
    SystemsRuntime.put_env(:salix_im, :public_base_url, "https://salix-bft.example")

    on_exit(fn ->
      if SystemsRuntime.Proc.whereis(FakeSlackWebAPI), do: FakeSlackWebAPI.release_waiters()

      if Process.alive?(bandit) do
        try do
          Supervisor.stop(bandit, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end

      restore_env(:salix_im, :slack_api_base_url, prev_slack_url)
      restore_env(:salix_im, :public_base_url, prev_public_url)
      restore_env(:salix_im, :slack_req_options, prev_req_opts)
      restore_env(:bridge_for_teams_core, :salix_client, prev_client)
    end)

    %{conn: conn, user: owner, org: org} = register_and_log_in_user(%{conn: conn})

    {:ok, project} =
      Projects.create_project(org.id, %{"name" => "One Token Swarm", "slug" => "onetoken"})

    drain_all()
    {:ok, project} = Projects.get_project(project.id)

    member = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")

    {:ok, conn: conn, org: org, owner: owner, member: member, project: project}
  end

  defp endpoint(org, project),
    do:
      "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/connections/slack/from-config-token"

  test "creates Slack connect from config token with default logged-in initiator_email, records ok audit, and never leaks secret",
       %{conn: conn, org: org, owner: owner, project: project} do
    token = "xoxe.xoxp-dashboard-secret-token-123"

    FakeSlackWebAPI.reset(fn
      "apps.manifest.create", _req ->
        {200,
         %{
           "ok" => true,
           "app_id" => "A01DASHAPP",
           "credentials" => %{
             "client_id" => "cid.dash.1",
             "client_secret" => "csec.dash.1",
             "signing_secret" => "ssec.dash.1"
           }
         }}
    end)

    assert {:ok, group_rec} =
             SalixStore.CasRecord.get(SalixStore.Keys.ctl_group(project.salix_group_id))

    tenant_id = group_rec["tenant_id"]

    assert {:error, :not_found} =
             SalixStore.TenantConfigs.get(tenant_id, "slack_command_configuration")

    {resp_conn, log} =
      with_log(fn ->
        conn
        |> put_req_header("content-type", "application/json")
        |> post(endpoint(org, project), %{"config_token" => token, "app_name" => "OneToken Bot"})
      end)

    assert resp_conn.status == 201
    resp = json_response(resp_conn, 201)
    connect_id = resp["data"]["connect"]["connect_id"]
    assert is_binary(connect_id)

    assert {:ok, stored} =
             SalixStore.CasRecord.get(
               SalixStore.Keys.ctl_im_connect(project.salix_group_id, connect_id)
             )

    assert stored["app_id"] == "A01DASHAPP"
    assert stored["initiator_email"] == owner.email
    assert String.contains?(resp["data"]["oauth_url"], "state=")
    refute String.contains?(inspect(resp), token)
    refute String.contains?(log, token)

    audits = Observability.list_audit_logs(org.id, limit: 30)
    assert Enum.any?(audits, &(&1.action == "integration.slack.created" and &1.result == "ok"))
    refute String.contains?(inspect(audits), token)

    assert {:error, :not_found} =
             SalixStore.TenantConfigs.get(tenant_id, "slack_command_configuration")
  end

  test "preserves explicit initiator_email when provided",
       %{conn: conn, org: org, project: project} do
    FakeSlackWebAPI.reset(fn
      "apps.manifest.create", _req ->
        {200,
         %{
           "ok" => true,
           "app_id" => "A02EXPLICITEMAIL",
           "credentials" => %{
             "client_id" => "cid.exp.2",
             "client_secret" => "csec.exp.2",
             "signing_secret" => "ssec.exp.2"
           }
         }}
    end)

    resp_conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post(endpoint(org, project), %{
        "config_token" => "xoxe.xoxp-explicit-email-token",
        "initiator_email" => "ops-admin@example.com"
      })

    assert resp_conn.status == 201
    resp = json_response(resp_conn, 201)
    connect_id = resp["data"]["connect"]["connect_id"]

    assert {:ok, stored} =
             SalixStore.CasRecord.get(
               SalixStore.Keys.ctl_im_connect(project.salix_group_id, connect_id)
             )

    assert stored["app_id"] == "A02EXPLICITEMAIL"
    assert stored["initiator_email"] == "ops-admin@example.com"
  end

  test "rejects non-admin swarm member with 403 and makes zero Slack calls",
       %{org: org, member: member, project: project} do
    FakeSlackWebAPI.reset(fn _, _ -> flunk("must not call Slack for non-admin") end)

    resp_conn =
      Phoenix.ConnTest.build_conn()
      |> log_in_user(member)
      |> put_req_header("content-type", "application/json")
      |> post(endpoint(org, project), %{"config_token" => "xoxe.xoxp-should-not-run"})

    assert resp_conn.status == 403
    assert FakeSlackWebAPI.requests() == []
  end

  test "maps 429 retry-after header (>3600s), 502 post-create failure, 504 timeout, 502 unavailable, and 503 mixed-version/undef",
       %{conn: conn, org: org, project: project} do
    FakeSlackWebAPI.reset(fn _, _ -> flunk("must not call Slack for invalid token") end)

    bad_conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post(endpoint(org, project), %{"config_token" => "xoxb-bad-prefix"})

    assert bad_conn.status == 422
    assert json_response(bad_conn, 422)["error"]["code"] == "invalid_configuration_token"
    assert FakeSlackWebAPI.requests() == []

    FakeSlackWebAPI.reset(fn
      "apps.manifest.create", _req ->
        {429, [{"retry-after", "7200"}], %{"ok" => false, "error" => "ratelimited"}}
    end)

    rl_conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post(endpoint(org, project), %{"config_token" => "xoxe.xoxp-dash-429"})

    assert rl_conn.status == 429
    assert get_resp_header(rl_conn, "retry-after") == ["7200"]
    rl_body = json_response(rl_conn, 429)
    assert rl_body["error"]["code"] == "rate_limited"
    assert rl_body["error"]["details"]["retry_after"] == 7200

    FakeSlackWebAPI.reset(fn
      "apps.manifest.create", _req ->
        {200,
         %{"ok" => true, "app_id" => "A09DASHPARTIAL", "credentials" => %{"client_id" => "cid"}}}
    end)

    partial_conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post(endpoint(org, project), %{"config_token" => "xoxe.xoxp-dash-partial"})

    assert partial_conn.status == 502
    partial_body = json_response(partial_conn, 502)
    assert partial_body["error"]["code"] == "slack_app_created_connect_failed"
    assert partial_body["error"]["details"]["app_id"] == "A09DASHPARTIAL"

    SystemsRuntime.put_env(:salix_im, :slack_req_options,
      adapter: fn req -> {req, %Req.TransportError{reason: :timeout}} end
    )

    timeout_conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post(endpoint(org, project), %{"config_token" => "xoxe.xoxp-dash-timeout"})

    assert timeout_conn.status == 504
    assert json_response(timeout_conn, 504)["error"]["code"] == "slack_create_timeout"
    SystemsRuntime.delete_env(:salix_im, :slack_req_options)

    FakeSlackWebAPI.reset(fn
      "apps.manifest.create", _req -> {503, %{"ok" => false, "error" => "service_unavailable"}}
    end)

    unavail_conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post(endpoint(org, project), %{"config_token" => "xoxe.xoxp-dash-503"})

    assert unavail_conn.status == 502
    assert json_response(unavail_conn, 502)["error"]["code"] == "slack_unavailable"

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, MixedVersionSalixClient)

    mv_conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post(endpoint(org, project), %{"config_token" => "xoxe.xoxp-dash-mv"})

    assert mv_conn.status == 503
    assert json_response(mv_conn, 503)["error"]["code"] == "runtime_unavailable"

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, UnavailableSalixClient)

    undef_conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post(endpoint(org, project), %{"config_token" => "xoxe.xoxp-dash-undef"})

    assert undef_conn.status == 503
    assert json_response(undef_conn, 503)["error"]["code"] == "runtime_unavailable"
  end

  defp drain_all do
    case Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, val), do: SystemsRuntime.put_env(app, key, val)

  defmodule TimeoutSalixClient do
    @moduledoc false
    defdelegate get_group(group_id), to: BridgeForTeams.Salix.Erpc
    defdelegate list_group_im_connects(group_id, provider), to: BridgeForTeams.Salix.Erpc

    def create_slack_connect_from_config_token(_tenant_id, _group_id, _attrs) do
      {:error, :timeout}
    end
  end

  test "maps Salix client {:error, :timeout} to HTTP 504 slack_create_timeout",
       %{conn: conn, org: org, project: project} do
    prev_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)

    on_exit(fn ->
      restore_env(:bridge_for_teams_core, :salix_client, prev_client)
    end)

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, TimeoutSalixClient)

    resp_conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post(endpoint(org, project), %{"config_token" => "xoxe.xoxp-erpc-timeout-token"})

    assert resp_conn.status == 504
    body = json_response(resp_conn, 504)
    assert body["error"]["code"] == "slack_create_timeout"
    assert String.contains?(body["error"]["message"], "api.slack.com/apps")
  end
end
