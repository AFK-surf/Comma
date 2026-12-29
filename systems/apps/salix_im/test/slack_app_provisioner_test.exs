defmodule SalixIM.SlackAppProvisionerTest do
  use SystemsClock.Case, async: false

  import ExUnit.CaptureLog

  alias SalixIM.SlackAppProvisioner
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{CasRecord, Keys}

  defmodule FakeSlackAPI do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_opts \\ []) do
      Agent.start_link(fn -> %{handler: nil, requests: [], waiters: []} end, name: __MODULE__)
    end

    def reset(handler) when is_function(handler, 2) do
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

  setup do
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_slack_url = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
    prev_public_url = SystemsRuntime.get_env(:salix_im, :public_base_url)
    prev_req_opts = SystemsRuntime.get_env(:salix_im, :slack_req_options)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_im, :public_base_url, "https://salix-test.example")

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      SalixStore.S3.Fake.reset()
    else
      start_supervised!(SalixStore.S3.Fake)
    end

    SalixAgent.TestSupport.configure_control_fixtures!()
    start_supervised!(FakeSlackAPI)
    url = BanditServer.serve!(FakeSlackAPI, [])
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, url)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    agent_id = SalixStore.Ids.new_agent_id(group_id)

    agent =
      SalixAgent.TestSupport.create_control_agent!(agent_id, %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "name" => "Router",
        "role" => "router"
      })

    {:ok, _group} =
      CasRecord.update(Keys.ctl_group(group_id), fn rec ->
        Map.put(rec, "router_agent_id", agent["agent_id"])
      end)

    on_exit(fn ->
      if SystemsRuntime.Proc.whereis(FakeSlackAPI), do: FakeSlackAPI.release_waiters()
      restore_env(:salix_store, :s3_backend, prev_s3)
      restore_env(:salix_im, :slack_api_base_url, prev_slack_url)
      restore_env(:salix_im, :public_base_url, prev_public_url)
      restore_env(:salix_im, :slack_req_options, prev_req_opts)
    end)

    {:ok, tenant_id: tenant_id, group_id: group_id}
  end

  test "provisions app directly with xoxe.xoxp access token, persists initiator_email, and never leaks token",
       %{tenant_id: tenant_id, group_id: group_id} do
    access_token = "xoxe.xoxp-direct-secret-token-999"

    FakeSlackAPI.reset(fn
      "apps.manifest.create", req ->
        assert req.authorization == "Bearer #{access_token}"
        manifest = JSON.decode!(req.params["manifest"])
        expected_manifest = SalixIM.ProviderHTTP.slack_manifest("Comma Ops").manifest
        assert manifest == expected_manifest

        {200,
         %{
           "ok" => true,
           "app_id" => "A01DIRECTAPP",
           "oauth_authorize_url" =>
             "https://slack.com/oauth/v2/authorize?client_id=raw-slack-url",
           "credentials" => %{
             "client_id" => "cid.direct.1",
             "client_secret" => "csec.direct.1",
             "signing_secret" => "ssec.direct.1"
           }
         }}
    end)

    assert {:error, :not_found} =
             SalixStore.TenantConfigs.get(tenant_id, "slack_command_configuration")

    {result, log} =
      with_log(fn ->
        SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
          "config_token" => "  #{access_token}  ",
          "app_name" => "Comma Ops",
          "initiator_email" => "owner@example.com"
        })
      end)

    assert {:ok, payload} = result
    assert is_binary(payload["connect_id"])
    assert String.contains?(payload["oauth_url"], "state=")
    refute String.contains?(payload["oauth_url"], "raw-slack-url")
    refute String.contains?(inspect(payload), access_token)
    refute String.contains?(log, access_token)

    assert [%{method: "apps.manifest.create"}] = FakeSlackAPI.requests()

    connect_id = payload["connect_id"]
    assert {:ok, stored} = CasRecord.get(Keys.ctl_im_connect(group_id, connect_id))
    assert stored["provider"] == "slack"
    assert stored["app_id"] == "A01DIRECTAPP"
    assert stored["initiator_email"] == "owner@example.com"
    refute String.contains?(inspect(stored), access_token)

    assert {:error, :not_found} =
             SalixStore.TenantConfigs.get(tenant_id, "slack_command_configuration")
  end

  test "rotates xoxe- refresh token exactly once and never leaks original or rotated token",
       %{tenant_id: tenant_id, group_id: group_id} do
    refresh_token = "xoxe-1-refresh-secret-token-777"
    rotated_token = "xoxe.xoxp-rotated-access-token-888"

    FakeSlackAPI.reset(fn
      "tooling.tokens.rotate", req ->
        assert req.params["refresh_token"] == refresh_token
        assert is_nil(req.authorization)

        {200,
         %{
           "ok" => true,
           "token" => rotated_token,
           "refresh_token" => "xoxe-1-next-refresh-should-not-persist"
         }}

      "apps.manifest.create", req ->
        assert req.authorization == "Bearer #{rotated_token}"

        {200,
         %{
           "ok" => true,
           "app_id" => "A02ROTATEAPP",
           "credentials" => %{
             "client_id" => "cid.rot.2",
             "client_secret" => "csec.rot.2",
             "signing_secret" => "ssec.rot.2"
           }
         }}
    end)

    assert {:error, :not_found} =
             SalixStore.TenantConfigs.get(tenant_id, "slack_command_configuration")

    {result, log} =
      with_log(fn ->
        SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
          "config_token" => refresh_token
        })
      end)

    assert {:ok, payload} = result
    assert is_binary(payload["connect_id"])

    reqs = FakeSlackAPI.requests()
    assert Enum.map(reqs, & &1.method) == ["tooling.tokens.rotate", "apps.manifest.create"]
    assert Enum.count(reqs, &(&1.method == "tooling.tokens.rotate")) == 1

    connect_id = payload["connect_id"]
    assert {:ok, stored} = CasRecord.get(Keys.ctl_im_connect(group_id, connect_id))
    assert stored["provider"] == "slack"
    assert stored["app_id"] == "A02ROTATEAPP"

    for secret <- [refresh_token, rotated_token, "xoxe-1-next-refresh-should-not-persist"] do
      refute String.contains?(inspect(payload), secret)
      refute String.contains?(inspect(stored), secret)
      refute String.contains?(log, secret)
    end

    assert {:error, :not_found} =
             SalixStore.TenantConfigs.get(tenant_id, "slack_command_configuration")
  end

  test "strictly rejects invalid config_token shapes and oversized raw tokens before any Slack call",
       %{tenant_id: tenant_id, group_id: group_id} do
    FakeSlackAPI.reset(fn _, _ -> flunk("must not call Slack API for invalid config_token") end)

    oversized_padded = String.duplicate(" ", 4080) <> "xoxe-12345678901234567890"
    assert byte_size(oversized_padded) > 4096
    assert byte_size(String.trim(oversized_padded)) < 4096

    invalid_tokens = [
      nil,
      "",
      "   ",
      "xoxe-",
      "xoxe.xoxp-",
      "xoxb-12345",
      "xoxe-abc def",
      "xoxe.xoxp-abc\ndef",
      "xoxe-abc\tdef",
      "xoxe-abc\x00def",
      "xoxe-" <> String.duplicate("a", 4100),
      oversized_padded
    ]

    for bad <- invalid_tokens do
      assert {:error, :invalid_configuration_token} =
               SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
                 "config_token" => bad
               })
    end

    assert FakeSlackAPI.requests() == []
  end

  test "rejects malformed rotated access token from tooling.tokens.rotate without calling apps.manifest.create",
       %{tenant_id: tenant_id, group_id: group_id} do
    FakeSlackAPI.reset(fn
      "tooling.tokens.rotate", _req ->
        {200, %{"ok" => true, "token" => "xoxb-not-an-xoxe-xoxp-token"}}

      "apps.manifest.create", _req ->
        flunk("must not call apps.manifest.create with invalid rotated token")
    end)

    assert {:error, :invalid_configuration_token} =
             SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
               "config_token" => "xoxe-1-refresh-bad-rotate"
             })

    assert [%{method: "tooling.tokens.rotate"}] = FakeSlackAPI.requests()
  end

  test "validates local group, member_scope, and inbound_agent_id BEFORE calling Slack",
       %{tenant_id: tenant_id, group_id: group_id} do
    FakeSlackAPI.reset(fn _, _ ->
      flunk("must not create orphan Slack App on invalid local args")
    end)

    assert {:error, :not_found} =
             SlackAppProvisioner.create_connect_from_config_token(
               tenant_id,
               "grp_nonexistent",
               %{"config_token" => "xoxe.xoxp-valid-token"}
             )

    assert {:error, :invalid_member_scope} =
             SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
               "config_token" => "xoxe.xoxp-valid-token",
               "member_scope" => "bogus_scope"
             })

    assert {:error, {:bad_request, "inbound_agent_id is not a group agent"}} =
             SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
               "config_token" => "xoxe.xoxp-valid-token",
               "inbound_agent_id" => "agt_does_not_exist"
             })

    assert FakeSlackAPI.requests() == []
  end

  test "returns {:slack_app_created_connect_failed, app_id} when credentials are incomplete after create",
       %{tenant_id: tenant_id, group_id: group_id} do
    FakeSlackAPI.reset(fn
      "apps.manifest.create", _req ->
        {200,
         %{
           "ok" => true,
           "app_id" => "A03PARTIALCREDS",
           "credentials" => %{
             "client_id" => "cid.partial",
             "client_secret" => "csec.partial"
           }
         }}
    end)

    assert {:error, {:slack_app_created_connect_failed, "A03PARTIALCREDS"}} =
             SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
               "config_token" => "xoxe.xoxp-partial-creds"
             })
  end

  test "returns {:slack_app_created_connect_failed, app_id} when connect persistence fails after Slack create",
       %{tenant_id: tenant_id, group_id: group_id} do
    FakeSlackAPI.reset(fn
      "apps.manifest.create", _req ->
        {200,
         %{
           "ok" => true,
           "app_id" => "A04DUPAPP",
           "credentials" => %{
             "client_id" => "cid.dup",
             "client_secret" => "csec.dup",
             "signing_secret" => "ssec.dup"
           }
         }}
    end)

    assert {:ok, _} =
             SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
               "config_token" => "xoxe.xoxp-dup-1"
             })

    assert {:error, {:slack_app_created_connect_failed, "A04DUPAPP"}} =
             SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
               "config_token" => "xoxe.xoxp-dup-2"
             })
  end

  test "returns :slack_create_timeout when apps.manifest.create times out",
       %{tenant_id: tenant_id, group_id: group_id} do
    SystemsRuntime.put_env(:salix_im, :slack_req_options,
      adapter: fn req -> {req, %Req.TransportError{reason: :timeout}} end
    )

    assert {:error, :slack_create_timeout} =
             SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
               "config_token" => "xoxe.xoxp-timeout-token"
             })
  end

  test "preserves full positive Retry-After (> 3600s) and classifies Slack errors cleanly",
       %{tenant_id: tenant_id, group_id: group_id} do
    FakeSlackAPI.reset(fn
      "apps.manifest.create", _req ->
        {429, [{"retry-after", "7200"}], %{"ok" => false, "error" => "ratelimited"}}
    end)

    assert {:error, {:rate_limited, 7200}} =
             SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
               "config_token" => "xoxe.xoxp-rate-limited"
             })

    for {slack_err, expected} <- [
          {"token_revoked", :invalid_configuration_token},
          {"not_allowed_token_type", :configuration_access_denied},
          {"invalid_manifest", :invalid_manifest}
        ] do
      FakeSlackAPI.reset(fn
        "apps.manifest.create", _req -> {200, %{"ok" => false, "error" => slack_err}}
      end)

      assert {:error, ^expected} =
               SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
                 "config_token" => "xoxe.xoxp-err-check"
               })
    end

    FakeSlackAPI.reset(fn
      "apps.manifest.create", _req -> {503, %{"ok" => false, "error" => "service_unavailable"}}
    end)

    assert {:error, :slack_unavailable} =
             SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
               "config_token" => "xoxe.xoxp-503-check"
             })
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, val), do: SystemsRuntime.put_env(app, key, val)

  test "returns :slack_create_timeout when apps.manifest.create returns HTTP 504 or ok:true without app_id",
       %{tenant_id: tenant_id, group_id: group_id} do
    FakeSlackAPI.reset(fn
      "apps.manifest.create", _req ->
        {504, %{"ok" => false, "error" => "gateway_timeout"}}
    end)

    assert {:error, :slack_create_timeout} =
             SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
               "config_token" => "xoxe.xoxp-http-504-token"
             })

    FakeSlackAPI.reset(fn
      "apps.manifest.create", _req ->
        {200, %{"ok" => true, "app_id" => "   "}}
    end)

    assert {:error, :slack_create_timeout} =
             SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
               "config_token" => "xoxe.xoxp-blank-app-id-token"
             })

    FakeSlackAPI.reset(fn
      "apps.manifest.create", _req ->
        {200, %{"ok" => true}}
    end)

    assert {:error, :slack_create_timeout} =
             SlackAppProvisioner.create_connect_from_config_token(tenant_id, group_id, %{
               "config_token" => "xoxe.xoxp-missing-app-id-token"
             })
  end
end
