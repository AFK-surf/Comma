defmodule BridgeForTeams.ProjectIMConnectsTest do
  use BridgeForTeams.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.BridgeForTeams"]

  alias BridgeForTeams.{Agents, Observability, Orgs, ProjectIMConnects, Projects, TestBandit}
  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]

  defmodule RejectingSalixClient do
    @moduledoc false

    def list_group_im_connects(_group_id, _provider), do: {:ok, []}

    def create_feishu_im_connect(_tenant_id, _group_id, _attrs),
      do: {:error, {:bad_request, "Feishu credential validation failed"}}
  end

  defmodule RejectingListSalixClient do
    @moduledoc false

    def list_group_im_connects(_group_id, _provider), do: {:error, :unavailable}
  end

  defmodule AppInUseSalixClient do
    @moduledoc false

    def list_group_im_connects(_group_id, _provider), do: {:ok, []}

    def create_feishu_im_connect(_tenant_id, _group_id, _attrs),
      do: {:error, {:bad_request, "feishu app_id is already used by another connect"}}
  end

  defmodule RejectingUpdateSalixClient do
    @moduledoc false

    def update_feishu_im_connect(_tenant_id, _group_id, _connect_id, _attrs),
      do: {:error, {:bad_request, "Feishu credential validation failed"}}
  end

  # Records each route read; the group id picks the answer.
  defmodule RouteListSalixClient do
    @moduledoc false

    def list_group_im_connects(group_id, provider, opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.self(),
        {:route_list_read, group_id, provider, opts}
      )

      case group_id do
        "g-ok" -> {:ok, [%{"connect_id" => "c-1", "app_id" => "cli_app"}]}
        "g-missing" -> {:error, :not_found}
        "g-rejected" -> {:error, {:error, :boom}}
        _ -> {:error, :timeout}
      end
    end
  end

  defmodule GroupMissingSalixClient do
    @moduledoc false

    # The group lookup never resolves, so the drain-and-retry still ends in
    # group_not_ready.
    def list_group_im_connects(_group_id, _provider), do: {:error, :not_found}
  end

  defmodule SecretBearingErrorSalixClient do
    @moduledoc false

    def list_group_im_connects(_group_id, _provider), do: {:ok, []}

    def create_feishu_im_connect(_tenant_id, _group_id, _attrs) do
      {:error,
       {:provider_error,
        %{
          "app_secret" => "fake-app-value",
          "nested" => [%{"encrypt_key" => "fake-encryption-value"}],
          "provider_message" => "credential check included fake-provider-string-value",
          verification_token: "fake-verification-value"
        }}}
    end
  end

  defmodule MockFeishuAPI do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(%{request_path: "/open-apis/auth/v3/tenant_access_token/internal"} = conn, _opts) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{"code" => 0, "tenant_access_token" => "test-token"}))
    end

    def call(%{request_path: "/open-apis/bot/v3/info"} = conn, _opts) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(%{
          "code" => 0,
          "bot" => %{"open_id" => "ou_test_bot", "app_name" => "Feishu Org Bot"}
        })
      )
    end
  end

  setup do
    SalixStore.S3.Fake.reset()
    prev_feishu_api_base = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)

    %{url: feishu_url} =
      TestBandit.start_supervised!(plug: MockFeishuAPI, startup_log: false)

    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, feishu_url <> "/open-apis")
    on_exit(fn -> restore_env(:salix_im, :feishu_api_base_url, prev_feishu_api_base) end)

    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme"})
    {:ok, project} = Projects.create_project(org.id, %{name: "Bridge", slug: "bridge"})
    seed_feishu_tenant_app(org.salix_tenant_id)
    %{org: org, project: project}
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp drain_all do
    case BridgeForTeams.Salix.Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end

  defp feishu_creds(attrs \\ %{}) do
    Map.merge(
      %{
        "app_id" => "cli_app"
      },
      attrs
    )
  end

  defp seed_feishu_tenant_app(tenant_id, attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          "app_id" => "cli_app",
          "app_secret" => "fake-app-value",
          "verification_token" => "fake-verification-value",
          "encrypt_key" => "fake-encryption-value"
        },
        attrs
      )

    assert {:ok, _app} = Salix.Control.Tenants.put_feishu_tenant_app(tenant_id, attrs)
  end

  defp slack_creds(attrs \\ %{}) do
    Map.merge(
      %{
        "app_id" => "A123",
        "client_id" => "cid",
        "client_secret" => "csecret",
        "signing_secret" => "ssecret"
      },
      attrs
    )
  end

  defp with_client(mod) do
    prev = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, mod)
    on_exit(fn -> restore_env(:bridge_for_teams_core, :salix_client, prev) end)
  end

  test "a stale dashboard cannot reconnect or enable routes after archival", %{
    org: org,
    project: project
  } do
    assert {:ok, _} = Projects.archive_project(project)

    assert {:error, :not_found} =
             ProjectIMConnects.create_project_connect(
               org.id,
               project.id,
               "feishu",
               feishu_creds()
             )

    assert {:error, :not_found} =
             ProjectIMConnects.enable_project_connect(org.id, project.id, "old-connect")
  end

  test "a cxo or privacy Project binds only Feishu or Lark", %{org: org} do
    {:ok, cxo} = Projects.create_project(org.id, %{name: "Board", slug: "board"}, kind: "cxo")

    {:ok, privacy} =
      Projects.create_project(org.id, %{name: "Private", slug: "private"}, kind: "privacy")

    drain_all()

    others = [
      {"slack", slack_creds()},
      {"telegram", %{"bot_token" => "123:abc"}},
      {"qq", %{"app_id" => "qq-app", "app_secret" => "qq-secret"}},
      {"wecom", %{"app_id" => "wecom-bot", "app_secret" => "wecom-secret"}}
    ]

    for project <- [cxo, privacy], {provider, creds} <- others do
      assert {:error, :unsupported_provider} =
               ProjectIMConnects.create_project_connect(org.id, project.id, provider, creds)

      assert {:error, :unsupported_provider} =
               ProjectIMConnects.update_project_connect(
                 org.id,
                 project.id,
                 provider,
                 "conn_any",
                 creds
               )
    end

    assert {:ok, %{"connect_id" => _}} =
             ProjectIMConnects.create_project_connect(org.id, cxo.id, "feishu", feishu_creds())
  end

  test "slack_manifest builds a paste-ready Slack App Manifest" do
    assert {:ok, payload} = ProjectIMConnects.slack_manifest("Acme Bridge Bot")

    assert payload["redirect_url"] =~ "/v1/im/slack/oauth/callback"
    assert payload["events_url"] =~ "/v1/im/slack/events"
    assert payload["interactions_url"] =~ "/v1/im/slack/interactions"

    manifest = payload["manifest"]
    assert manifest["display_information"]["name"] == "Acme Bridge Bot"

    assert get_in(manifest, ["features", "app_home"]) == %{
             "home_tab_enabled" => true,
             "messages_tab_enabled" => true,
             "messages_tab_read_only_enabled" => false
           }

    scopes = manifest["oauth_config"]["scopes"]["bot"]
    assert "chat:write" in scopes
    assert "app_mentions:read" in scopes
    assert "channels:join" in scopes
    assert "emoji:read" in scopes
    assert "files:read" in scopes
    assert "files:write" in scopes
    assert "reactions:read" in scopes

    settings = manifest["settings"]
    assert settings["event_subscriptions"]["request_url"] == payload["events_url"]

    assert settings["interactivity"] == %{
             "is_enabled" => true,
             "request_url" => payload["interactions_url"]
           }

    assert "app_mention" in settings["event_subscriptions"]["bot_events"]
    assert "channel_created" in settings["event_subscriptions"]["bot_events"]
  end

  test "create failure logs redact credential-shaped provider details", %{
    org: org,
    project: project
  } do
    drain_all()
    with_client(SecretBearingErrorSalixClient)

    log =
      capture_log(fn ->
        assert {:error, {:provider_error, _reason}} =
                 ProjectIMConnects.create_project_connect(
                   org.id,
                   project.id,
                   "feishu",
                   feishu_creds()
                 )
      end)

    assert log =~ "project_im_connect_failed"
    assert log =~ "[REDACTED]"
    refute log =~ "fake-app-value"
    refute log =~ "fake-verification-value"
    refute log =~ "fake-encryption-value"
    refute log =~ "fake-provider-string-value"
  end

  test "creates and lists safe public Feishu connect metadata", %{org: org, project: project} do
    drain_all()

    assert {:ok, connect} =
             ProjectIMConnects.create_project_connect(
               org.id,
               project.id,
               "feishu",
               feishu_creds()
             )

    assert connect["provider"] == "feishu"
    assert connect["group_id"] == project.salix_group_id
    assert connect["webhook_url"] =~ "/v1/im/feishu/events"
    assert connect["app_secret_configured"] == true
    assert connect["verification_token_configured"] == true
    assert connect["encrypt_key_configured"] == true
    refute Map.has_key?(connect, "app_secret")
    refute Map.has_key?(connect, "verification_token")
    refute Map.has_key?(connect, "encrypt_key")

    assert {:ok, [listed]} =
             ProjectIMConnects.list_project_connects(org.id, project.id, "feishu")

    assert listed["connect_id"] == connect["connect_id"]
    refute Map.has_key?(listed, "app_secret")
  end

  test "successful project IM connect writes audit without secrets", %{org: org, project: project} do
    drain_all()

    assert {:ok, connect} =
             ProjectIMConnects.create_project_connect(
               org.id,
               project.id,
               "feishu",
               feishu_creds(),
               actor_label: "project-admin@example.com",
               request_id: "req_project_im_create"
             )

    assert [audit] =
             Observability.list_audit_logs(org.id, action: "integration.feishu.created")

    assert audit.result == "ok"
    assert audit.request_id == "req_project_im_create"
    assert audit.resource_type == "project_im_connect"
    assert audit.resource_id == connect["connect_id"]
    assert audit.metadata["project_id"] == project.id
    assert audit.metadata["provider"] == "feishu"
    assert audit.metadata["connect_id"] == connect["connect_id"]
    assert audit.metadata["app_id_configured"] == "true"
    assert audit.metadata["app_secret_configured"] == "true"
    refute inspect(audit) =~ "fake-app-value"
    refute inspect(audit) =~ "fake-verification-value"
    refute inspect(audit) =~ "fake-encryption-value"

    assert [event] = Observability.list_events(org.id, audit_log_id: audit.id)
    assert event.domain == "audit"
    assert event.event_type == "audit.integration.feishu.created"
    assert event.correlation_id == "req_project_im_create"
  end

  test "creates a Slack connect with an install URL and safe metadata", %{
    org: org,
    project: project
  } do
    drain_all()
    [router] = Agents.list_agents(project.id)

    assert {:ok, connect} =
             ProjectIMConnects.create_project_connect(
               org.id,
               project.id,
               "slack",
               slack_creds(%{"inbound_agent_id" => router.salix_agent_id})
             )

    assert connect["provider"] == "slack"
    assert connect["group_id"] == project.salix_group_id
    assert connect["inbound_agent_id"] == router.salix_agent_id
    assert connect["client_secret_configured"] == true
    assert connect["signing_secret_configured"] == true
    assert is_binary(connect["oauth_url"])

    oauth_scopes =
      connect["oauth_url"]
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()
      |> Map.fetch!("scope")
      |> String.split(",")

    assert "files:read" in oauth_scopes
    assert "files:write" in oauth_scopes
    assert "channels:join" in oauth_scopes

    refute Map.has_key?(connect, "client_secret")
    refute Map.has_key?(connect, "signing_secret")

    assert {:ok, [listed]} = ProjectIMConnects.list_project_connects(org.id, project.id, "slack")
    assert listed["connect_id"] == connect["connect_id"]
    assert listed["inbound_agent_id"] == router.salix_agent_id
  end

  test "an Operator's new Slack connect does not auto-join public channels", %{
    org: org,
    project: project
  } do
    {:ok, plain} = Projects.create_project(org.id, %{name: "Plain", slug: "plain"})
    drain_all()

    operator =
      project
      |> Ecto.Changeset.change(operator_role_template: "customer_support")
      |> BridgeForTeams.Repo.update!()

    assert {:ok, %{"auto_join_public_channels" => true}} =
             ProjectIMConnects.create_project_connect(
               org.id,
               plain.id,
               "slack",
               slack_creds(%{"app_id" => "A_PLAIN"})
             )

    assert {:ok, %{"connect_id" => connect_id, "auto_join_public_channels" => false}} =
             ProjectIMConnects.create_project_connect(org.id, operator.id, "slack", slack_creds())

    # The admin's later choice survives a resubmit of the same app.
    assert {:ok, _} =
             ProjectIMConnects.update_project_slack_auto_join(
               org.id,
               operator.id,
               connect_id,
               true
             )

    assert {:ok, %{"action" => "resynced", "auto_join_public_channels" => true}} =
             ProjectIMConnects.create_project_connect(org.id, operator.id, "slack", slack_creds())
  end

  test "rejects a Slack inbound agent outside the project", %{org: org, project: project} do
    drain_all()

    assert {:error, :invalid_inbound_agent} =
             ProjectIMConnects.create_project_connect(
               org.id,
               project.id,
               "slack",
               slack_creds(%{"inbound_agent_id" => "agent_missing"})
             )
  end

  test "duplicate create for the same app_id resyncs instead of silently dropping (RFC §5)", %{
    org: org,
    project: project
  } do
    drain_all()

    assert {:ok, first} =
             ProjectIMConnects.create_project_connect(
               org.id,
               project.id,
               "feishu",
               feishu_creds()
             )

    # A fresh route is tagged "created" so the caller can flash an honest message.
    assert first["action"] == "created"

    # Resubmitting the same app_id is NOT silently dropped: it routes through the
    # update path and is tagged "resynced" so the admin is told it was a refresh,
    # never claimed as a brand-new create.
    assert {:ok, second} =
             ProjectIMConnects.create_project_connect(
               org.id,
               project.id,
               "feishu",
               feishu_creds()
             )

    assert second["action"] == "resynced"
    assert second["connect_id"] == first["connect_id"]

    # The project still has exactly one connect against that app_id.
    assert {:ok, [listed]} = ProjectIMConnects.list_project_connects(org.id, project.id, "feishu")
    assert listed["connect_id"] == first["connect_id"]
  end

  test "a Feishu connect made, given new credentials or enabled syncs the inbound principals; a Slack one does not",
       %{org: org, project: project} do
    drain_all()

    sync_rows = fn status ->
      from(r in BridgeForTeams.Schema.ReconcileOutbox,
        where:
          r.op == "sync_inbound_principals" and r.aggregate_id == ^project.id and
            r.status == ^status
      )
      |> BridgeForTeams.Repo.aggregate(:count)
    end

    assert {:ok, _slack} =
             ProjectIMConnects.create_project_connect(org.id, project.id, "slack", slack_creds())

    assert sync_rows.("pending") == 0

    assert {:ok, %{"connect_id" => connect_id}} =
             ProjectIMConnects.create_project_connect(
               org.id,
               project.id,
               "feishu",
               feishu_creds()
             )

    assert sync_rows.("pending") == 1
    drain_all()
    assert sync_rows.("done") == 1

    assert {:ok, _} =
             ProjectIMConnects.update_project_connect(
               org.id,
               project.id,
               "feishu",
               connect_id,
               feishu_creds()
             )

    assert sync_rows.("pending") == 1
    drain_all()

    assert {:ok, _} = ProjectIMConnects.disable_project_connect(org.id, project.id, connect_id)
    assert sync_rows.("pending") == 0
    assert {:ok, _} = ProjectIMConnects.enable_project_connect(org.id, project.id, connect_id)
    assert sync_rows.("pending") == 1
    drain_all()
    assert sync_rows.("done") == 3
  end

  test "a tenant Feishu app cannot be connected to two projects", %{org: org, project: project} do
    drain_all()
    {:ok, other_project} = Projects.create_project(org.id, %{name: "Other", slug: "other"})
    drain_all()

    assert {:ok, first} =
             ProjectIMConnects.create_project_connect(
               org.id,
               project.id,
               "feishu",
               feishu_creds()
             )

    assert {:error, :provider_app_in_use} =
             ProjectIMConnects.create_project_connect(
               org.id,
               other_project.id,
               "feishu",
               feishu_creds()
             )

    assert first["group_id"] == project.salix_group_id
  end

  test "disable, enable and delete drive the connect lifecycle", %{org: org, project: project} do
    drain_all()

    assert {:error, :connect_not_found} =
             ProjectIMConnects.disable_project_connect(org.id, project.id, "conn_missing")

    assert {:ok, connect} =
             ProjectIMConnects.create_project_connect(org.id, project.id, "slack", slack_creds())

    connect_id = connect["connect_id"]

    audit_opts = [
      actor_label: "project-admin@example.com",
      request_id: "req_project_im_lifecycle"
    ]

    assert {:ok, _} =
             ProjectIMConnects.disable_project_connect(org.id, project.id, connect_id, audit_opts)

    assert {:ok, [disabled]} =
             ProjectIMConnects.list_project_connects(org.id, project.id, "slack")

    assert disabled["disabled_at"]

    assert {:ok, _} =
             ProjectIMConnects.enable_project_connect(org.id, project.id, connect_id, audit_opts)

    assert {:ok, [enabled]} = ProjectIMConnects.list_project_connects(org.id, project.id, "slack")
    refute enabled["disabled_at"]

    assert {:ok, _} =
             ProjectIMConnects.delete_project_connect(org.id, project.id, connect_id, audit_opts)

    assert {:ok, []} = ProjectIMConnects.list_project_connects(org.id, project.id, "slack")

    actions =
      org.id
      |> Observability.list_audit_logs(limit: 20)
      |> Enum.map(& &1.action)

    assert "integration.slack.disabled" in actions
    assert "integration.slack.enabled" in actions
    assert "integration.slack.deleted" in actions
  end

  test "project org mismatch is rejected", %{project: project} do
    {:ok, other_org} = Orgs.create_org(%{name: "Other", slug: "other"})

    assert {:error, :not_found} =
             ProjectIMConnects.create_project_connect(
               other_org.id,
               project.id,
               "feishu",
               %{}
             )

    assert {:error, :not_found} =
             ProjectIMConnects.list_project_connects(other_org.id, project.id, "feishu")
  end
end
