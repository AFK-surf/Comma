defmodule SalixWeb.SlackOneTokenRouteTest do
  use ExUnit.Case, async: false
  import Plug.Conn
  import Plug.Test

  alias Salix.Control.Tenants
  alias Salix.Control.Groups

  defmodule FakeSlackRouteAPI do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_opts \\ []) do
      Agent.start_link(fn -> %{handler: nil, waiters: []} end, name: __MODULE__)
    end

    def reset(handler) do
      waiters =
        Agent.get_and_update(__MODULE__, fn state ->
          {state.waiters, %{handler: handler, waiters: []}}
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

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, _raw, conn} = read_body(conn)
      ["api", method] = conn.path_info
      handler = Agent.get(__MODULE__, & &1.handler)

      case handler.(method) do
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

  setup do
    prev_slack_url = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
    prev_public_url = SystemsRuntime.get_env(:salix_im, :public_base_url)
    prev_req_opts = SystemsRuntime.get_env(:salix_im, :slack_req_options)
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      SalixStore.S3.Fake.reset()
    else
      start_supervised!(SalixStore.S3.Fake)
    end

    start_supervised!(FakeSlackRouteAPI)

    bandit =
      start_supervised!(
        {Bandit, plug: FakeSlackRouteAPI, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}/api")
    SystemsRuntime.put_env(:salix_im, :public_base_url, "https://salix-route.example")

    {:ok, tenant} = Tenants.create(%{"name" => "Salix Route Test"})
    {:ok, tenant_key} = Tenants.create_api_key(tenant["tenant_id"], %{"name" => "Route Key"})
    {:ok, group} = Groups.create(%{"name" => "Route Swarm"}, tenant["tenant_id"])
    group_id = group["group_id"]
    agent_id = SalixStore.Ids.new_agent_id(group_id)

    agent =
      SalixAgent.TestSupport.create_control_agent!(agent_id, %{
        "tenant_id" => tenant["tenant_id"],
        "group_id" => group_id,
        "name" => "Router",
        "role" => "router"
      })

    {:ok, _} =
      SalixStore.CasRecord.update(SalixStore.Keys.ctl_group(group_id), fn rec ->
        Map.put(rec, "router_agent_id", agent["agent_id"])
      end)

    on_exit(fn ->
      if SystemsRuntime.Proc.whereis(FakeSlackRouteAPI), do: FakeSlackRouteAPI.release_waiters()
      restore_env(:salix_im, :slack_api_base_url, prev_slack_url)
      restore_env(:salix_im, :public_base_url, prev_public_url)
      restore_env(:salix_im, :slack_req_options, prev_req_opts)
      restore_env(:salix_store, :s3_backend, prev_s3)
    end)

    {:ok, tenant_key: tenant_key["key"], group_id: group["group_id"]}
  end

  test "returns 429 with HTTP retry-after header (> 3600s), 502 post-create failure, 504 timeout, and 502 unavailable",
       %{tenant_key: tenant_key, group_id: group_id} do
    FakeSlackRouteAPI.reset(fn "apps.manifest.create" ->
      {429, [{"retry-after", "7200"}], %{"ok" => false, "error" => "ratelimited"}}
    end)

    conn = post_one_token(tenant_key, group_id, %{"config_token" => "xoxe.xoxp-route-429"})
    assert conn.status == 429
    assert get_resp_header(conn, "retry-after") == ["7200"]
    body = JSON.decode!(conn.resp_body)
    assert body["error"] == "rate_limited"
    assert body["retry_after"] == 7200

    FakeSlackRouteAPI.reset(fn "apps.manifest.create" ->
      {200, %{"ok" => true, "app_id" => "A05ROUTEFAIL", "credentials" => %{"client_id" => "cid"}}}
    end)

    conn = post_one_token(tenant_key, group_id, %{"config_token" => "xoxe.xoxp-route-502"})
    assert conn.status == 502
    body = JSON.decode!(conn.resp_body)
    assert body["error"] == "slack_app_created_connect_failed"
    assert body["app_id"] == "A05ROUTEFAIL"
    assert is_binary(body["message"]) and body["message"] != ""

    SystemsRuntime.put_env(:salix_im, :slack_req_options,
      adapter: fn req -> {req, %Req.TransportError{reason: :timeout}} end
    )

    conn = post_one_token(tenant_key, group_id, %{"config_token" => "xoxe.xoxp-route-504"})
    assert conn.status == 504
    body = JSON.decode!(conn.resp_body)
    assert body["error"] == "slack_create_timeout"
    assert String.contains?(body["message"], "api.slack.com/apps")

    SystemsRuntime.delete_env(:salix_im, :slack_req_options)

    FakeSlackRouteAPI.reset(fn "apps.manifest.create" ->
      {504, %{"ok" => false, "error" => "gateway_timeout"}}
    end)

    conn = post_one_token(tenant_key, group_id, %{"config_token" => "xoxe.xoxp-route-http-504"})
    assert conn.status == 504
    body = JSON.decode!(conn.resp_body)
    assert body["error"] == "slack_create_timeout"
    assert String.contains?(body["message"], "api.slack.com/apps")

    SystemsRuntime.delete_env(:salix_im, :slack_req_options)

    FakeSlackRouteAPI.reset(fn "apps.manifest.create" ->
      {503, %{"ok" => false, "error" => "service_unavailable"}}
    end)

    conn = post_one_token(tenant_key, group_id, %{"config_token" => "xoxe.xoxp-route-unavail"})
    assert conn.status == 502
    body = JSON.decode!(conn.resp_body)
    assert body["error"] == "slack_unavailable"
  end

  defp post_one_token(tenant_key, group_id, payload) do
    :post
    |> conn(
      "/v1/runtime/agent-groups/#{group_id}/im/providers/slack/connects/from-config-token",
      JSON.encode!(payload)
    )
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer #{tenant_key}")
    |> SalixWeb.Router.call(SalixWeb.Router.init([]))
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, val), do: SystemsRuntime.put_env(app, key, val)
end
