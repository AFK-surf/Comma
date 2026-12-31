defmodule CommaWeb.PluginConnectionsTest do
  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  alias CommaWeb.PluginConnections

  defmodule StubComposio do
    @moduledoc false

    def get(_tenant_id), do: {:ok, %{"api_key" => "ck_test"}}

    def list_connected_accounts(_settings, group_id) do
      accounts = SystemsRuntime.get_env(:comma_web, :plugin_connection_accounts, [])

      case SystemsRuntime.get_env(:comma_web, :plugin_connection_results, []) do
        [result | rest] ->
          SystemsRuntime.put_env(:comma_web, :plugin_connection_results, rest)
          if is_function(result, 0), do: result.(), else: result

        [] ->
          {:ok, Enum.filter(accounts, &(&1["user_id"] == group_id))}
      end
    end

    def list_connected_accounts_all(settings, group_id, _opts \\ []),
      do: list_connected_accounts(settings, group_id)

    def ensure_auth_config(_settings, toolkit), do: {:ok, "auth-#{toolkit}"}

    def create_connect_link(_settings, "auth-" <> toolkit, group_id, opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.self(),
        {:connect_link, toolkit, group_id, opts}
      )

      {:ok,
       %{
         "redirect_url" => "https://connect.composio.dev/link/#{toolkit}",
         "connected_account_id" =>
           SystemsRuntime.get_env(:comma_web, :plugin_connection_link_id, "ca_#{toolkit}")
       }}
    end

    def create_proxy_session(_settings, _group_id, id, _toolkit, _opts) do
      {:ok, "session-#{id}"}
    end

    def proxy_execute(
          _settings,
          "session-" <> id,
          %{"endpoint" => "https://www.googleapis.com/drive/v3/about?fields=user"},
          _opts
        ) do
      SystemsRuntime.Proc.send(caller(), {:identity_checked, id})

      {:ok,
       %{
         "status" => 200,
         "data" => %{
           "user" => %{"permissionId" => "drive-user", "emailAddress" => "member@example.com"}
         }
       }}
    end

    def proxy_execute(
          _settings,
          "session-" <> id,
          %{"endpoint" => "https://www.googleapis.com/calendar/v3/calendars/primary"},
          _opts
        ) do
      SystemsRuntime.Proc.send(caller(), {:identity_checked, id})
      {:ok, %{"status" => 200, "data" => %{"id" => "member@example.com"}}}
    end

    def proxy_execute(
          _settings,
          "session-" <> id,
          %{
            "endpoint" => "https://graph.microsoft.com/v1.0/me?$select=id,mail,userPrincipalName"
          },
          _opts
        ) do
      mailboxes = SystemsRuntime.get_env(:comma_web, :plugin_connection_mailboxes, %{})
      SystemsRuntime.Proc.send(caller(), {:identity_checked, id})

      case mailboxes[id] do
        :unauthorized ->
          {:ok, %{"status" => 401, "data" => %{"error" => "invalid_grant"}}}

        {oid, email} ->
          {:ok, %{"status" => 200, "data" => %{"id" => oid, "mail" => email}}}

        email when is_binary(email) ->
          {:ok, %{"status" => 200, "data" => %{"id" => "oid-#{id}", "mail" => email}}}

        _ ->
          {:ok,
           %{
             "status" => 200,
             "data" => %{"id" => "oid-#{id}", "mail" => "#{id}@outlook.test"}
           }}
      end
    end

    def proxy_execute(
          _settings,
          "session-" <> id,
          %{"endpoint" => "https://gmail.googleapis.com/gmail/v1/users/me/profile"},
          _opts
        ) do
      mailboxes = SystemsRuntime.get_env(:comma_web, :plugin_connection_mailboxes, %{})
      reads = SystemsRuntime.get_env(:comma_web, :plugin_connection_mailbox_reads, [])
      SystemsRuntime.put_env(:comma_web, :plugin_connection_mailbox_reads, reads ++ [id])

      case mailboxes[id] do
        :unauthorized ->
          {:ok, %{"status" => 401, "data" => %{"error" => "invalid_grant"}}}

        email ->
          {:ok, %{"status" => 200, "data" => %{"emailAddress" => email || "member@example.com"}}}
      end
    end

    def proxy_execute(_settings, "session-" <> id, _request, _opts) do
      SystemsRuntime.Proc.send(caller(), {:identity_checked, id})

      {:ok,
       %{
         "status" => 200,
         "data" =>
           SystemsRuntime.get_env(:comma_web, :plugin_connection_identity, %{
             "ok" => true,
             "user_id" => "U123456",
             "team_id" => "T123456",
             "user" => "member",
             "team" => "team"
           })
       }}
    end

    def delete_proxy_session(_settings, _session), do: :ok

    # Member requests run in a task; the test process started the chain.
    defp caller, do: List.last(Process.get(:"$callers", [SystemsRuntime.Proc.self()]))

    def get_connected_account(_settings, id, _opts \\ []) do
      case Enum.find(
             SystemsRuntime.get_env(:comma_web, :plugin_connection_accounts, []),
             &(&1["id"] == id)
           ) do
        nil -> {:error, :not_found}
        account -> {:ok, account}
      end
    end

    def delete_connected_account(_settings, id) do
      accounts = SystemsRuntime.get_env(:comma_web, :plugin_connection_accounts, [])

      SystemsRuntime.put_env(
        :comma_web,
        :plugin_connection_accounts,
        Enum.reject(accounts, &(&1["id"] == id))
      )

      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:deleted_connected_account, id})
      :ok
    end

    def manage_trigger(_settings, _group_id, trigger_id, action) do
      SystemsRuntime.Proc.send(caller(), {:managed_trigger, trigger_id, action})
      {:ok, %{"trigger_id" => trigger_id, "status" => action}}
    end
  end

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo) do
      start_supervised!(BillingCore.Repo)
    end

    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    previous_settings = SystemsRuntime.get_env(:salix_web, :composio_settings_mod)
    previous_client = SystemsRuntime.get_env(:salix_web, :composio_client_mod)

    SystemsRuntime.put_env(:salix_web, :composio_settings_mod, StubComposio)
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, StubComposio)
    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [])

    on_exit(fn ->
      restore_env(:salix_web, :composio_settings_mod, previous_settings)
      restore_env(:salix_web, :composio_client_mod, previous_client)
      SystemsRuntime.delete_env(:comma_web, :plugin_connection_accounts)
      SystemsRuntime.delete_env(:comma_web, :plugin_connection_results)
      SystemsRuntime.delete_env(:comma_web, :plugin_connection_link_id)
      SystemsRuntime.delete_env(:comma_web, :plugin_connection_identity)
      SystemsRuntime.delete_env(:comma_web, :plugin_connection_mailboxes)
      SystemsRuntime.delete_env(:comma_web, :plugin_connection_mailbox_reads)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)
  end

  test "every system product plugin has Chinese and English copy, independent of Router and custom plugins" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "catalog-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(user)
    viewer = Map.put(user, "locale", "zh-CN")
    {:ok, localized} = Comma.Plugins.list(viewer, %{}, workspace["id"])
    {:ok, english} = Comma.Plugins.list(viewer, %{}, workspace["id"], locale: "en")
    {:ok, router} = Comma.Plugins.router_catalog(workspace)
    by_id = fn plugins -> Map.new(plugins, &{&1["id"], &1}) end
    zh = by_id.(localized)
    en = by_id.(english)
    tools = by_id.(router)

    ids =
      for raw <- Salix.Control.Plugins.system_plugins(),
          definition = Map.put(raw, "owner_scope", "system"),
          Comma.Plugins.product_plugin?(definition),
          do: definition["plugin_id"]

    assert "feishu" in ids
    assert zh["stillfail"]["credentialSetup"]["label"] == "连接命令"
    assert zh["feishu"]["name"] == "飞书"
    assert zh["lark"]["name"] == "Lark"

    for id <- ids, field <- ~w(summary description) do
      assert zh[id][field] =~ ~r/\p{Han}/u, "#{id} needs Chinese #{field}"
      assert en[id][field] =~ ~r/[A-Za-z]/, "#{id} needs English #{field}"
      refute en[id][field] =~ ~r/\p{Han}/u, "#{id} has Chinese in English #{field}"
      assert tools[id][field] =~ ~r/[A-Za-z]/
      refute tools[id][field] == zh[id][field]
    end

    for id <- ids do
      refute en[id]["category"] =~ ~r/\p{Han}/u, "#{id} has Chinese in English category"
      assert zh[id]["category"] == tools[id]["category"]

      if tools[id]["credentialSetup"] do
        label = en[id]["credentialSetup"]["label"]
        assert label =~ ~r/[A-Za-z]/, "#{id} needs an English credential label"
        refute label =~ ~r/\p{Han}/u, "#{id} has Chinese in English credential label"

        assert zh[id]["credentialSetup"]["label"] =~ ~r/\p{Han}/u,
               "#{id} needs a Chinese credential label"
      end
    end

    for id <- ~w(feishu amap gitee wecom-msg) do
      assert en[id]["category"] == "China Services"
      assert tools[id]["category"] == "中国服务"
    end

    assert en["gitee"]["credentialSetup"]["label"] == "Personal Access Token"
    assert zh["gitee"]["credentialSetup"]["label"] == "私人令牌"
    assert tools["gitee"]["credentialSetup"]["label"] == "私人令牌"

    custom = composio_plugin_id()
    assert zh[custom] == en[custom]
    assert zh[custom]["description"] == "Custom messaging integration."

    for scope <- ~w(group tenant) do
      definition = %{"owner_scope" => scope, "plugin_id" => "github"}
      assert Comma.Plugins.Localization.project(en[custom], definition, "zh-CN") == en[custom]

      definition = %{"owner_scope" => scope, "plugin_id" => "gitee"}
      plugin = %{"category" => "中国服务", "credentialSetup" => %{"label" => "自定义"}}
      assert Comma.Plugins.Localization.project(plugin, definition, "en") == plugin

      assert Comma.Plugins.Localization.project_credential_setup(
               plugin["credentialSetup"],
               definition,
               "en"
             ) == plugin["credentialSetup"]
    end

    assert {:ok, installed} =
             Comma.Plugins.install(user, %{}, workspace["id"], "github", locale: "zh-CN")

    assert installed["summary"] == zh["github"]["summary"]
  end

  test "credential prompts follow the viewer locale for hosted services and X" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "credentials-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(user)

    for {id, en, zh} <- [
          {"gitee", "Personal Access Token", "私人令牌"},
          {"x-twitter", "App-only Bearer Token", "应用访问令牌"}
        ],
        {locale, label} <- [{"en", en}, {"zh-CN", zh}] do
      viewer = Map.put(user, "locale", locale)
      assert {:ok, result} = PluginConnections.install(viewer, %{}, workspace["id"], id)
      assert result["configuration"]["label"] == label
      assert result["plugin"]["credentialSetup"]["label"] == label
    end
  end

  test "Colab install and reauthorization prompts use the viewer's language" do
    alias CommaWeb.TestSupport.ColabOAuth

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "colab-label-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    {:ok, session} = Comma.Accounts.create_session(user["id"])
    workspace = create_ready_workspace!(user)
    id = workspace["id"]
    previous = SystemsRuntime.get_env(:salix_agent, :colab_oauth)

    on_exit(fn ->
      restore_env(:salix_agent, :colab_oauth, previous)
      ColabOAuth.cleanup_colab_tables(workspace["salix_tenant_id"], workspace["default_group_id"])
    end)

    ColabOAuth.configure_colab_oauth(
      ColabOAuth.default_plug(scope: "openid https://www.googleapis.com/auth/userinfo.email")
    )

    viewers = [
      {Map.put(user, "locale", "en"), "Authorization code",
       "Google Colab permission was not granted. Sign in again and approve the requested permissions.",
       "Sign in with lin@example.com to reconnect this Google Colab account, or remove the plugin first to switch accounts."},
      {Map.put(user, "locale", "zh-CN"), "授权码", "未授予 Google Colab 权限，请重新登录并同意请求的权限。",
       "请使用 lin@example.com 登录以重新连接此 Google Colab 账号，或先移除该插件后再切换账号。"}
    ]

    attempts =
      for {viewer, label, missing_scope, _} <- viewers do
        assert {:ok, result} = PluginConnections.install(viewer, session, id, "google-colab")
        assert result["configuration"]["label"] == label
        assert result["plugin"]["credentialSetup"] == nil

        assert {:ok, retry} =
                 PluginConnections.install(
                   viewer,
                   session,
                   id,
                   "google-colab",
                   colab_submission(result)
                 )

        assert %{"label" => ^label, "error" => ^missing_scope} = retry["configuration"]
        retry
      end

    ColabOAuth.configure_colab_oauth(ColabOAuth.default_plug(email: "lin@example.com"))

    assert {:ok, _} =
             PluginConnections.install(
               user,
               session,
               id,
               "google-colab",
               colab_submission(List.last(attempts))
             )

    ColabOAuth.configure_colab_oauth(
      ColabOAuth.default_plug(sub: "sub-other", email: "other@example.com")
    )

    for {viewer, label, _, wrong_account} <- viewers do
      assert {:ok, result} =
               PluginConnections.reauthorize(viewer, session, id, "google-colab", %{})

      assert result["configuration"]["label"] == label

      assert {:ok, retry} =
               PluginConnections.reauthorize(
                 viewer,
                 session,
                 id,
                 "google-colab",
                 colab_submission(result)
               )

      assert %{"label" => ^label, "error" => ^wrong_account} = retry["configuration"]
    end
  end

  defp colab_submission(%{"configuration" => config}) do
    state = URI.decode_query(URI.parse(config["helpUrl"]).query)["state"]

    redirect =
      "https://sdk.cloud.google.com/applicationdefaultauthcode.html?code=4/test&state=#{state}"

    %{
      "attempt_id" => config["attemptId"],
      "config_values" => %{"GOOGLE_COLAB_AUTH_CODE" => redirect}
    }
  end

  test "a sole owner's every connected mailbox is read once, also one the Router connected" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "plugin-accounts-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(user, "gmail")
    assert {:ok, _} = Comma.Plugins.install(user, %{}, workspace["id"], composio_plugin_id())
    group_id = workspace["default_group_id"]

    account = fn id, created_at ->
      %{
        "id" => id,
        "user_id" => group_id,
        "toolkit" => %{"slug" => "gmail"},
        "status" => "ACTIVE",
        "created_at" => created_at
      }
    end

    # The work mailbox was installed through Comma. The personal one was
    # connected later, twice: Composio kept the older connection.
    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      account.("ca_work", "2026-11-01T00:00:00Z"),
      account.("ca_personal_old", "2026-11-02T00:00:00Z"),
      account.("ca_personal", "2026-11-03T00:00:00Z")
    ])

    SystemsRuntime.put_env(:comma_web, :plugin_connection_mailboxes, %{
      "ca_work" => "me@work.test",
      "ca_personal_old" => "me@home.test",
      "ca_personal" => "me@home.test"
    })

    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", "ca_work")
    # The personal mailbox was consented on its older connection.
    {:ok, :ok} =
      Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", "ca_personal_old")

    gmail = fn sources ->
      sources
      |> Enum.filter(&(&1["appId"] == "gmail"))
      |> Enum.map(& &1["connectionId"])
      |> Enum.sort()
    end

    # Each mailbox is read once, on its newest connection.
    assert {:ok, sources} =
             CommaWeb.RecommendationSources.discover(workspace, user["id"], "member")

    assert gmail.(sources) == ["ca_personal", "ca_work"]

    assert Comma.MemberSourceConsents.bindings(workspace["id"], user["id"])
           |> Map.get("gmail")
           |> Enum.sort() == ["ca_personal", "ca_work"]

    # The consented identities are stored: a second discovery reads only the
    # connection without a receipt.
    SystemsRuntime.put_env(:comma_web, :plugin_connection_mailbox_reads, [])

    assert {:ok, sources} =
             CommaWeb.RecommendationSources.discover(workspace, user["id"], "member")

    assert gmail.(sources) == ["ca_personal", "ca_work"]

    assert SystemsRuntime.get_env(:comma_web, :plugin_connection_mailbox_reads) == [
             "ca_personal_old"
           ]

    # A sole owner's accounts are all read: Plugins offers nothing to choose.
    assert {:ok, %{"sources" => [personal]}} =
             PluginConnections.personal_sources(user, %{}, workspace["id"], composio_plugin_id())

    assert personal["state"] == "ready"
    assert Enum.sort(personal["selectedAccountIds"]) == ["ca_personal", "ca_work"]
    assert personal["candidates"] == []
  end

  test "Dropbox, Canva and HubSpot install through their Composio toolkits" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "plugin-connection-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)
    group_id = workspace["default_group_id"]

    assert {:ok, plugins} = Comma.Plugins.list(user, %{}, workspace["id"])

    for toolkit <- ~w(dropbox canva hubspot) do
      assert %{"brand" => ^toolkit, "installed" => false, "credentialSetup" => nil} =
               Enum.find(plugins, &(&1["id"] == toolkit))

      assert {:ok, started} = PluginConnections.install(user, %{}, workspace["id"], toolkit)

      assert started["plugin"]["installed"] == false

      assert started["authorization"]["authorizationUrl"] ==
               "https://connect.composio.dev/link/#{toolkit}"

      assert_received {:connect_link, ^toolkit, ^group_id, []}

      SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
        %{
          "id" => "ca_#{toolkit}",
          "user_id" => group_id,
          "toolkit" => %{"slug" => toolkit},
          "status" => "ACTIVE"
        }
      ])

      assert {:ok, finished} =
               PluginConnections.install(user, %{}, workspace["id"], toolkit, %{
                 "authorization_state" => started["authorization"]["state"],
                 "verify_only" => true
               })

      assert finished["plugin"]["installed"] == true
      assert finished["authorization"] == nil

      # Not a personal source: nothing joins Routine.
      assert consented_id(workspace["id"], user["id"], toolkit) == nil

      assert {:ok, %{"sources" => []}} =
               PluginConnections.personal_sources(user, %{}, workspace["id"], toolkit)

      assert {:ok, _} = PluginConnections.uninstall(user, %{}, workspace["id"], toolkit)
      assert_received {:deleted_connected_account, _}

      SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [])
    end
  end

  test "pending verification reads only the authorized workspace without locking the attempt" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "pending-#{SystemsRuntime.Proc.uuid()}@example.com"
      })

    workspace = create_composio_workspace!(user)
    id = workspace["id"]
    plugin = composio_plugin_id()
    assert {:ok, install} = PluginConnections.install(user, %{}, id, plugin)
    state = install["authorization"]["state"]
    opts = %{"verify_only" => true, "authorization_state" => state}
    stranger = Map.put(user, "id", SystemsRuntime.Proc.uuid())
    assert {:error, :forbidden} = PluginConnections.install(stranger, %{}, id, plugin, opts)

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      %{
        "id" => "ca_slack",
        "user_id" => workspace["default_group_id"],
        "toolkit" => %{"slug" => "slack"},
        "status" => "INITIATED"
      }
    ])

    test = SystemsRuntime.Proc.self()

    handler = fn _, _, meta, _ ->
      if SystemsRuntime.Proc.self() == test and
           String.contains?(meta.query, "plugin_install_attempts") do
        SystemsRuntime.Proc.send(test, {:attempt_query, meta.query})
      end
    end

    key = {__MODULE__, test}
    :ok = :telemetry.attach(key, [:comma, :repo, :query], handler, nil)

    try do
      assert {:ok, %{"authorization" => %{"state" => ^state}}} =
               PluginConnections.install(user, %{}, id, plugin, opts)

      assert_received {:attempt_query, "SELECT " <> sql}
      refute sql =~ "FOR UPDATE"
      refute_received {:attempt_query, _}
    after
      :telemetry.detach(key)
    end
  end

  test "a provider reply after cancellation cannot install or record consent" do
    {:ok, user} =
      Comma.Accounts.create_user(%{"email" => "race-#{SystemsRuntime.Proc.uuid()}@example.com"})

    workspace = create_composio_workspace!(user)
    id = workspace["id"]
    plugin = composio_plugin_id()
    assert {:ok, install} = PluginConnections.install(user, %{}, id, plugin)
    state = install["authorization"]["state"]

    # Cancel between the snapshot and the provider response.
    SystemsRuntime.put_env(:comma_web, :plugin_connection_results, [
      fn ->
        {:ok, _} =
          Comma.PluginInstallAttempts.with_lock(
            id,
            plugin,
            &Comma.PluginInstallAttempts.invalidate_locked/1
          )

        {:ok,
         [
           %{
             "id" => "ca_slack",
             "user_id" => workspace["default_group_id"],
             "toolkit" => %{"slug" => "slack"},
             "status" => "ACTIVE"
           }
         ]}
      end
    ])

    assert {:ok, %{"authorization" => nil, "plugin" => %{"installed" => false}}} =
             PluginConnections.install(user, %{}, id, plugin, %{
               "verify_only" => true,
               "authorization_state" => state
             })

    assert consented_id(id, user["id"], "slack") == nil
  end

  test "Composio installation stays disabled until its group-scoped authorization completes" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "plugin-connection-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(user)

    assert {:ok, status} = PluginConnections.get(user, %{}, workspace["id"], composio_plugin_id())

    assert status == %{
             "pluginId" => composio_plugin_id(),
             "connection" => %{
               "id" => "slack-composio",
               "kind" => "composio",
               "label" => "Slack via Composio",
               "state" => "not_connected"
             },
             "configuration" => %{
               "provider" => "composio",
               "requiredFields" => ["apiKey"],
               "status" => "ready",
               "url" =>
                 String.trim_trailing(SalixWeb.Application.public_base_url(), "/") <>
                   "/dash/composio"
             }
           }

    assert {:ok, install} =
             PluginConnections.install(user, %{}, workspace["id"], composio_plugin_id())

    assert install["plugin"]["installed"] == false

    assert install["authorization"]["authorizationUrl"] ==
             "https://connect.composio.dev/link/slack"

    initial_state = install["authorization"]["state"]
    assert {:ok, _uuid} = Ecto.UUID.cast(initial_state)

    assert_received {:connect_link, "slack", group_id, []}
    assert group_id == workspace["default_group_id"]

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      %{
        "id" => "ca_unrelated",
        "user_id" => workspace["default_group_id"],
        "toolkit" => %{"slug" => "gmail"},
        "status" => "INITIATED"
      }
    ])

    assert {:ok, unrelated_retry} =
             PluginConnections.install(user, %{}, workspace["id"], composio_plugin_id(), %{
               "authorization_state" => "ca_unrelated",
               "verify_only" => true
             })

    assert unrelated_retry["plugin"]["installed"] == false
    assert unrelated_retry["authorization"] == nil

    assert {:error, :not_found} =
             Comma.Recommendations.get_runtime_profile(workspace["id"], user["id"])

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [])

    assert {:ok, cancelled} =
             PluginConnections.install(user, %{}, workspace["id"], composio_plugin_id(), %{
               "authorization_state" => initial_state,
               "verify_only" => true
             })

    assert cancelled["plugin"]["installed"] == false
    assert cancelled["authorization"] == nil
    refute_received {:connect_link, "slack", _, _}

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      %{
        "id" => "ca_slack",
        "user_id" => workspace["default_group_id"],
        "toolkit" => %{"slug" => "slack"},
        "status" => "ACTIVE"
      }
    ])

    assert {:ok, stale_cancelled_attempt} =
             PluginConnections.install(user, %{}, workspace["id"], composio_plugin_id(), %{
               "authorization_state" => initial_state,
               "verify_only" => true
             })

    assert stale_cancelled_attempt["authorization"] == nil
    assert stale_cancelled_attempt["plugin"]["installed"] == false

    assert {:ok, restarted} =
             PluginConnections.install(user, %{}, workspace["id"], composio_plugin_id())

    assert restarted["authorization"]["state"] != install["authorization"]["state"]

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      %{
        "id" => "ca_slack",
        "user_id" => workspace["default_group_id"],
        "toolkit" => %{"slug" => "slack"},
        "status" => "ACTIVE"
      }
    ])

    assert {:ok, completed} =
             PluginConnections.install(user, %{}, workspace["id"], composio_plugin_id(), %{
               "authorization_state" => restarted["authorization"]["state"],
               "verify_only" => true
             })

    assert completed["authorization"] == nil
    assert completed["plugin"]["installed"] == true

    assert consented_id(workspace["id"], user["id"], "slack") ==
             "ca_slack"

    # Consent must not create a default-UTC Routine before its first client read.
    assert {:error, :not_found} =
             Comma.Recommendations.get_runtime_profile(workspace["id"], user["id"])

    assert Comma.Repo.get_by!(Comma.Data.PluginInstallAttempt,
             workspace_id: workspace["id"],
             plugin_id: composio_plugin_id()
           ).provider_state == nil

    assert {:ok, removed} =
             PluginConnections.uninstall(user, %{}, workspace["id"], composio_plugin_id())

    assert removed["installed"] == false
    assert_received {:deleted_connected_account, "ca_slack"}
    assert consented_id(workspace["id"], user["id"], "slack") == nil

    # A duplicate verification from the completed pre-uninstall attempt is
    # fenced by the persisted server attempt generation, even if provider
    # deletion remains stale and the old account becomes visible again.
    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      %{
        "id" => "ca_slack",
        "user_id" => workspace["default_group_id"],
        "toolkit" => %{"slug" => "slack"},
        "status" => "ACTIVE"
      }
    ])

    assert {:ok, delayed_retry} =
             PluginConnections.install(user, %{}, workspace["id"], composio_plugin_id(), %{
               "authorization_state" => restarted["authorization"]["state"],
               "verify_only" => true
             })

    assert delayed_retry["plugin"]["installed"] == false
    assert delayed_retry["authorization"] == nil

    assert {:ok, plugins_after_delayed_retry} =
             Comma.Plugins.list(user, %{}, workspace["id"])

    assert Enum.find(plugins_after_delayed_retry, &(&1["id"] == composio_plugin_id()))[
             "installed"
           ] ==
             false

    # Provider deletion is not assumed to be immediately consistent. Even if
    # the old account remains visible, reinstall must issue a fresh link and
    # cannot use it as completion evidence for the new installation attempt.
    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      %{
        "id" => "ca_old_slack",
        "user_id" => workspace["default_group_id"],
        "toolkit" => %{"slug" => "slack"},
        "status" => "ACTIVE"
      }
    ])

    assert {:ok, reinstall} =
             PluginConnections.install(user, %{}, workspace["id"], composio_plugin_id())

    assert reinstall["plugin"]["installed"] == false
    assert reinstall["authorization"]["authorizationUrl"] =~ "/slack"

    assert {:ok, not_completed_by_old_account} =
             PluginConnections.install(user, %{}, workspace["id"], composio_plugin_id(), %{
               "authorization_state" => reinstall["authorization"]["state"],
               "verify_only" => true
             })

    assert not_completed_by_old_account["plugin"]["installed"] == false
  end

  test "a completed fresh authorization retires the toolkit's other active accounts" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "retire-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(user)
    group_id = workspace["default_group_id"]

    older_slack = %{
      "id" => "ca_slack_older",
      "user_id" => group_id,
      "toolkit" => %{"slug" => "slack"},
      "status" => "ACTIVE",
      "created_at" => "2026-09-01T08:00:00.000Z"
    }

    abandoned_slack = %{
      "id" => "ca_slack_abandoned",
      "user_id" => group_id,
      "toolkit" => %{"slug" => "slack"},
      "status" => "INITIATED"
    }

    gmail = %{
      "id" => "ca_gmail",
      "user_id" => group_id,
      "toolkit" => %{"slug" => "gmail"},
      "status" => "ACTIVE"
    }

    # A Slack account that another completion minted after this one started
    # is not this completion's to retire.
    newer_slack = %{
      "id" => "ca_slack_newer",
      "user_id" => group_id,
      "toolkit" => %{"slug" => "slack"},
      "status" => "ACTIVE",
      "created_at" => "2026-09-11T09:00:00.000Z"
    }

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      older_slack,
      abandoned_slack,
      gmail
    ])

    # A fresh Add obtains fresh consent and preserves the older account. The
    # client holds the opaque attempt state; the attempt records the account.
    assert {:ok, install} =
             PluginConnections.install(user, %{}, workspace["id"], composio_plugin_id())

    state = install["authorization"]["state"]
    assert is_binary(state)
    assert_received {:connect_link, "slack", ^group_id, _opts}
    refute_received {:deleted_connected_account, _}

    completed = %{
      "id" => "ca_slack",
      "user_id" => group_id,
      "toolkit" => %{"slug" => "slack"},
      "status" => "ACTIVE",
      "created_at" => "2026-09-11T08:00:00.000Z"
    }

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      newer_slack,
      completed,
      older_slack,
      abandoned_slack,
      gmail
    ])

    assert {:ok, result} =
             PluginConnections.install(user, %{}, workspace["id"], composio_plugin_id(), %{
               "authorization_state" => state,
               "verify_only" => true
             })

    assert result["plugin"]["installed"] == true

    # Only the toolkit's older active account goes; the completed one, a newer
    # one, an abandoned attempt of the same toolkit, and other toolkits stay.
    assert_received {:deleted_connected_account, "ca_slack_older"}
    refute_received {:deleted_connected_account, "ca_slack"}
    refute_received {:deleted_connected_account, "ca_slack_newer"}
    refute_received {:deleted_connected_account, "ca_slack_abandoned"}
    refute_received {:deleted_connected_account, "ca_gmail"}

    remaining = SystemsRuntime.get_env(:comma_web, :plugin_connection_accounts)

    assert Enum.map(remaining, & &1["id"]) == [
             "ca_slack_newer",
             "ca_slack",
             "ca_slack_abandoned",
             "ca_gmail"
           ]
  end

  test "a plugin with multiple Composio toolkits connects each missing toolkit" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "plugin-google-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(user)

    assert {:ok, status} = PluginConnections.get(user, %{}, workspace["id"], "google")
    assert status["connection"]["label"] == "Google Workspace via Composio"
    assert status["connection"]["state"] == "not_connected"

    assert {:ok, first_install} =
             PluginConnections.install(user, %{}, workspace["id"], "google")

    assert first_install["plugin"]["installed"] == false
    assert first_install["authorization"]["authorizationUrl"] =~ "/gmail"
    assert_received {:connect_link, "gmail", _, _}

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      %{
        "id" => "ca_gmail",
        "user_id" => workspace["default_group_id"],
        "toolkit" => %{"slug" => "gmail"},
        "status" => "ACTIVE"
      }
    ])

    assert {:ok, install} =
             PluginConnections.install(user, %{}, workspace["id"], "google", %{
               "authorization_state" => first_install["authorization"]["state"],
               "verify_only" => true
             })

    assert install["plugin"]["installed"] == false
    assert install["authorization"]["authorizationUrl"] =~ "/googlecalendar"
    assert_received {:connect_link, "googlecalendar", _, _}
  end

  test "an installed Slack account requires explicit owner confirmation before member use" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "legacy-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(user)
    assert {:ok, _} = Comma.Plugins.install(user, %{}, workspace["id"], composio_plugin_id())

    accounts = [
      %{
        "id" => "ca_old",
        "user_id" => workspace["default_group_id"],
        "toolkit" => %{"slug" => "slack"},
        "status" => "ACTIVE",
        "created_at" => "2026-09-01T00:00:00Z"
      },
      %{
        "id" => "ca_new",
        "user_id" => workspace["default_group_id"],
        "toolkit" => %{"slug" => "slack"},
        "status" => "ACTIVE",
        "created_at" => "2026-09-02T00:00:00Z"
      }
    ]

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, accounts)
    assert {:ok, _} = Comma.Recommendations.get(user, %{}, workspace["id"])
    assert {:ok, profile} = Comma.Recommendations.get_runtime_profile(workspace["id"], user["id"])

    assert {:ok, %{"sources" => [%{"state" => "needs_confirmation", "candidates" => candidates}]}} =
             PluginConnections.personal_sources(user, %{}, workspace["id"], composio_plugin_id())

    assert Enum.map(candidates, & &1["id"]) == ~w(ca_old ca_new)
    assert consented_id(workspace["id"], user["id"], "slack") == nil

    assert {:ok, prepared} =
             PluginConnections.prepare_existing(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               "slack",
               "ca_old"
             )

    assert prepared["identity"] == "member · team"
    assert_received {:identity_checked, "ca_old"}

    assert {:ok, %{"state" => "ready"}} =
             PluginConnections.confirm_existing(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               prepared["state"]
             )

    assert_received {:identity_checked, "ca_old"}

    assert consented_id(workspace["id"], user["id"], "slack") ==
             "ca_old"

    assert Enum.any?(Comma.Repo.all(Oban.Job), fn job ->
             job.worker == "Comma.Workers.RecommendationSourceSync" and
               job.args["profile_id"] == profile.id
           end)

    # The consent receipt is a plugin fact. Routine discovery never lists a
    # Composio Slack account: Slack reads use the managed binding only.
    assert :ok = CommaWeb.RecommendationRuntime.sync_sources(profile.id)
    assert {:ok, updated} = Comma.Recommendations.get_runtime_profile(workspace["id"], user["id"])
    assert Enum.find(updated.sources, &(&1["toolkit"] == "slack")) == nil

    assert {:error, _} =
             PluginConnections.confirm_existing(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               prepared["state"]
             )

    assert {:ok, %{"sources" => [%{"state" => "ready", "selectedAccountId" => "ca_old"}]}} =
             PluginConnections.personal_sources(user, %{}, workspace["id"], composio_plugin_id())

    assert {:ok, discovered} =
             CommaWeb.RecommendationSources.discover(workspace, user["id"], "member")

    assert Enum.find(discovered, &(&1["toolkit"] == "slack")) == nil
  end

  test "confirmation rejects changed identity, foreign accounts and cancelled attempts" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "confirm-boundary-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(user)
    assert {:ok, _} = Comma.Plugins.install(user, %{}, workspace["id"], composio_plugin_id())

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      %{
        "id" => "ca_foreign",
        "user_id" => "other-group",
        "toolkit" => %{"slug" => "slack"},
        "status" => "ACTIVE"
      },
      %{
        "id" => "ca_owned",
        "user_id" => workspace["default_group_id"],
        "toolkit" => %{"slug" => "slack"},
        "status" => "ACTIVE"
      }
    ])

    assert {:error, :not_found} =
             PluginConnections.prepare_existing(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               "slack",
               "ca_foreign"
             )

    assert {:error, :not_found} =
             PluginConnections.prepare_existing(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               "gmail",
               "ca_owned"
             )

    assert {:ok, prepared} =
             PluginConnections.prepare_existing(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               "slack",
               "ca_owned"
             )

    SystemsRuntime.put_env(:comma_web, :plugin_connection_identity, %{
      "ok" => true,
      "user_id" => "U999999",
      "team_id" => "T123456"
    })

    assert {:error, {:conflict, _}} =
             PluginConnections.confirm_existing(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               prepared["state"]
             )

    assert consented_id(workspace["id"], user["id"], "slack") == nil

    SystemsRuntime.delete_env(:comma_web, :plugin_connection_identity)

    assert {:ok, prepared_again} =
             PluginConnections.prepare_existing(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               "slack",
               "ca_owned"
             )

    assert {:ok, :ok} =
             PluginConnections.cancel_operation(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               prepared_again["state"]
             )

    assert {:error, _} =
             PluginConnections.confirm_existing(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               prepared_again["state"]
             )

    assert consented_id(workspace["id"], user["id"], "slack") == nil
  end

  test "targeted reauthorization preserves the old account until the new grant completes" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "reauthorize-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(user)
    group = workspace["default_group_id"]

    old = %{
      "id" => "ca_old",
      "user_id" => group,
      "toolkit" => %{"slug" => "slack"},
      "status" => "ACTIVE",
      "created_at" => "2026-09-01T00:00:00Z"
    }

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [old])
    SystemsRuntime.put_env(:comma_web, :plugin_connection_link_id, "ca_new")
    assert {:ok, _} = Comma.Plugins.install(user, %{}, workspace["id"], composio_plugin_id())

    assert {:ok, :ok} =
             Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "slack", "ca_old")

    assert {:ok, started} =
             PluginConnections.reauthorize(user, %{}, workspace["id"], composio_plugin_id(), %{
               "connection_id" => "slack-composio"
             })

    assert started["plugin"]["installed"] == true
    assert started["authorization"]["authorizationUrl"] =~ "/slack"

    assert consented_id(workspace["id"], user["id"], "slack") ==
             "ca_old"

    refute_received {:deleted_connected_account, "ca_old"}

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      old,
      %{
        "id" => "ca_new",
        "user_id" => group,
        "toolkit" => %{"slug" => "slack"},
        "status" => "ACTIVE",
        "created_at" => "2026-09-02T00:00:00Z"
      }
    ])

    SystemsRuntime.put_env(:comma_web, :plugin_connection_identity, %{
      "ok" => true,
      "user_id" => "U123456",
      "team_id" => "T123456",
      "bot_id" => "B123456"
    })

    assert {:error, :member_account_not_personal} =
             PluginConnections.reauthorize(user, %{}, workspace["id"], composio_plugin_id(), %{
               "verify_only" => true,
               "authorization_state" => started["authorization"]["state"]
             })

    assert consented_id(workspace["id"], user["id"], "slack") ==
             "ca_old"

    refute_received {:deleted_connected_account, "ca_old"}
    SystemsRuntime.delete_env(:comma_web, :plugin_connection_identity)

    assert {:ok, finished} =
             PluginConnections.reauthorize(user, %{}, workspace["id"], composio_plugin_id(), %{
               "verify_only" => true,
               "authorization_state" => started["authorization"]["state"]
             })

    assert finished["plugin"]["installed"] == true
    assert finished["authorization"] == nil
    assert finished["reauthorized"] == true

    assert consented_id(workspace["id"], user["id"], "slack") ==
             "ca_new"

    assert_received {:deleted_connected_account, "ca_old"}
  end

  test "reauthorization replaces an expired grant via stored subject and exposes account labels" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "reauthorize-subject-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(user, "gmail")
    group = workspace["default_group_id"]

    expired = %{
      "id" => "ca_expired",
      "user_id" => group,
      "toolkit" => %{"slug" => "gmail"},
      "status" => "ACTIVE",
      "created_at" => "2026-09-01T00:00:00Z"
    }

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [expired])
    SystemsRuntime.put_env(:comma_web, :plugin_connection_link_id, "ca_fresh")

    SystemsRuntime.put_env(:comma_web, :plugin_connection_mailboxes, %{
      "ca_expired" => :unauthorized,
      "ca_fresh" => "lin@example.com"
    })

    SystemsRuntime.put_env(:comma_web, :plugin_connection_mailbox_reads, [])
    assert {:ok, _} = Comma.Plugins.install(user, %{}, workspace["id"], composio_plugin_id())

    assert {:ok, :ok} =
             Comma.MemberSourceConsents.record(
               user,
               %{},
               workspace["id"],
               "gmail",
               "ca_expired",
               %{"provider_mailbox" => "lin@example.com"}
             )

    assert {:ok, started} =
             PluginConnections.reauthorize(user, %{}, workspace["id"], composio_plugin_id(), %{
               "connection_id" => "gmail-composio"
             })

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      expired,
      %{
        "id" => "ca_fresh",
        "user_id" => group,
        "toolkit" => %{"slug" => "gmail"},
        "status" => "ACTIVE",
        "created_at" => "2026-09-02T00:00:00Z"
      }
    ])

    assert {:ok, finished} =
             PluginConnections.reauthorize(user, %{}, workspace["id"], composio_plugin_id(), %{
               "verify_only" => true,
               "authorization_state" => started["authorization"]["state"]
             })

    assert finished["reauthorized"] == true
    assert_received {:deleted_connected_account, "ca_expired"}

    # Retrying verify_only with the same completed state (e.g. if the first response
    # was lost on the wire) still reports reauthorized: true for the initiator.
    assert {:ok, retried} =
             PluginConnections.reauthorize(user, %{}, workspace["id"], composio_plugin_id(), %{
               "verify_only" => true,
               "authorization_state" => started["authorization"]["state"]
             })

    assert retried["authorization"] == nil
    assert retried["reauthorized"] == true

    # Stored subject matched the expired grant without a live identify call against it,
    # and the new receipt kept the provider subject for future reconnections and display.
    assert SystemsRuntime.get_env(:comma_web, :plugin_connection_mailbox_reads) == ["ca_fresh"]

    assert Comma.MemberSourceConsents.toolkit_subjects(workspace["id"], user["id"], "gmail") == [
             {"ca_fresh", %{"provider_mailbox" => "lin@example.com"}}
           ]

    assert {:ok, %{"sources" => [source]}} =
             PluginConnections.personal_sources(user, %{}, workspace["id"], composio_plugin_id())

    assert source["state"] == "ready"
    assert source["selectedAccountId"] == "ca_fresh"
    assert source["accountLabels"] == ["lin@example.com"]

    # Starting a new reauthorization supersedes the completed receipt so the old state
    # no longer reports reauthorized, and cancelling the new attempt also omits it.
    assert {:ok, next} =
             PluginConnections.reauthorize(user, %{}, workspace["id"], composio_plugin_id(), %{
               "connection_id" => "gmail-composio"
             })

    assert {:ok, superseded} =
             PluginConnections.reauthorize(user, %{}, workspace["id"], composio_plugin_id(), %{
               "verify_only" => true,
               "authorization_state" => started["authorization"]["state"]
             })

    assert superseded["authorization"] == nil
    refute Map.has_key?(superseded, "reauthorized")

    assert {:ok, :ok} =
             PluginConnections.cancel_operation(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               next["authorization"]["state"]
             )

    assert {:ok, cancelled} =
             PluginConnections.reauthorize(user, %{}, workspace["id"], composio_plugin_id(), %{
               "verify_only" => true,
               "authorization_state" => next["authorization"]["state"]
             })

    assert cancelled["authorization"] == nil
    refute Map.has_key?(cancelled, "reauthorized")
  end

  test "personal_sources projects per-account state and Outlook email labels" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "outlook-labels-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(user, "outlook")
    group = workspace["default_group_id"]

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      %{
        "id" => "ca_out_1",
        "user_id" => group,
        "toolkit" => %{"slug" => "outlook"},
        "status" => "ACTIVE",
        "created_at" => "2026-09-01T00:00:00Z"
      },
      %{
        "id" => "ca_out_2",
        "user_id" => group,
        "toolkit" => %{"slug" => "outlook"},
        "status" => "EXPIRED",
        "created_at" => "2026-09-02T00:00:00Z"
      }
    ])

    SystemsRuntime.put_env(:comma_web, :plugin_connection_mailboxes, %{
      "ca_out_1" => {"oid-work", "work@outlook.test"},
      "ca_out_2" => :unauthorized
    })

    assert {:ok, _} = Comma.Plugins.install(user, %{}, workspace["id"], composio_plugin_id())

    # Pre-existing Outlook receipt with only provider_user_id gets display backfilled on adoption.
    assert {:ok, :ok} =
             Comma.MemberSourceConsents.record(
               user,
               %{},
               workspace["id"],
               "outlook",
               "ca_out_1",
               %{"provider_user_id" => "oid-work"}
             )

    assert {:ok, :ok} =
             Comma.MemberSourceConsents.record(
               user,
               %{},
               workspace["id"],
               "outlook",
               "ca_out_2",
               %{"provider_user_id" => "oid-personal", "display" => "personal@outlook.test"}
             )

    assert {:ok, _} = CommaWeb.RecommendationSources.discover(workspace, user["id"], "member")

    assert {:ok, %{"sources" => [source]}} =
             PluginConnections.personal_sources(user, %{}, workspace["id"], composio_plugin_id())

    assert source["state"] == "ready"
    assert source["accountLabels"] == ["work@outlook.test"]

    assert source["accounts"] == [
             %{"id" => "ca_out_1", "label" => "work@outlook.test", "state" => "ready"},
             %{
               "id" => "ca_out_2",
               "label" => "personal@outlook.test",
               "state" => "needs_reauthorization"
             }
           ]
  end

  test "shared workspace prepare/confirm with mode add keeps existing consents and removal keeps remote account" do
    {:ok, owner} =
      Comma.Accounts.create_user(%{
        "email" => "shared-owner-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    {:ok, member} =
      Comma.Accounts.create_user(%{
        "email" => "shared-member-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(owner, "gmail")
    group = workspace["default_group_id"]

    Comma.Repo.insert!(%Comma.Data.WorkspaceMembership{
      workspace_id: workspace["id"],
      user_id: member["id"],
      role: "member",
      status: "active"
    })

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      %{
        "id" => "ca_work",
        "user_id" => group,
        "toolkit" => %{"slug" => "gmail"},
        "status" => "ACTIVE",
        "created_at" => "2026-09-01T00:00:00Z"
      },
      %{
        "id" => "ca_personal",
        "user_id" => group,
        "toolkit" => %{"slug" => "gmail"},
        "status" => "ACTIVE",
        "created_at" => "2026-09-02T00:00:00Z"
      }
    ])

    SystemsRuntime.put_env(:comma_web, :plugin_connection_mailboxes, %{
      "ca_work" => "work@example.com",
      "ca_personal" => "personal@example.com"
    })

    assert {:ok, _} = Comma.Plugins.install(owner, %{}, workspace["id"], composio_plugin_id())

    assert {:ok, :ok} =
             Comma.MemberSourceConsents.record(
               owner,
               %{},
               workspace["id"],
               "gmail",
               "ca_work",
               %{"provider_mailbox" => "work@example.com"}
             )

    assert {:ok, prepared} =
             PluginConnections.prepare_existing(
               owner,
               %{},
               workspace["id"],
               composio_plugin_id(),
               "gmail",
               "ca_personal",
               %{"mode" => "add"}
             )

    assert {:ok, %{"state" => "ready"}} =
             PluginConnections.confirm_existing(
               owner,
               %{},
               workspace["id"],
               composio_plugin_id(),
               prepared["state"]
             )

    assert Enum.sort(Comma.MemberSourceConsents.bindings(workspace["id"], owner["id"])["gmail"]) ==
             ["ca_personal", "ca_work"]

    # Removing one account in a shared workspace only revokes caller's personal consent
    # and keeps the group's remote Composio account intact.
    assert {:ok, %{"removed" => true, "remoteDeleted" => false}} =
             PluginConnections.remove_personal_source_account(
               owner,
               %{},
               workspace["id"],
               composio_plugin_id(),
               "ca_personal"
             )

    refute_received {:deleted_connected_account, "ca_personal"}

    assert Comma.MemberSourceConsents.bindings(workspace["id"], owner["id"])["gmail"] ==
             ["ca_work"]
  end

  test "solo removal deletes unshared remote account and trigger, while Loop-bound account opts out without resurrection" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "solo-remove-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(user, "gmail")
    group = workspace["default_group_id"]

    SystemsRuntime.put_env(:comma_web, :plugin_connection_accounts, [
      %{
        "id" => "ca_free",
        "user_id" => group,
        "toolkit" => %{"slug" => "gmail"},
        "status" => "ACTIVE",
        "created_at" => "2026-09-01T00:00:00Z"
      },
      %{
        "id" => "ca_loop",
        "user_id" => group,
        "toolkit" => %{"slug" => "gmail"},
        "status" => "ACTIVE",
        "created_at" => "2026-09-02T00:00:00Z"
      }
    ])

    SystemsRuntime.put_env(:comma_web, :plugin_connection_mailboxes, %{
      "ca_free" => "free@example.com",
      "ca_loop" => "loop@example.com"
    })

    assert {:ok, _} = Comma.Plugins.install(user, %{}, workspace["id"], composio_plugin_id())
    assert {:ok, _} = Comma.Recommendations.get(user, %{}, workspace["id"])
    assert {:ok, profile} = Comma.Recommendations.get_runtime_profile(workspace["id"], user["id"])

    assert {:ok, :ok} =
             Comma.MemberSourceConsents.record(
               user,
               %{},
               workspace["id"],
               "gmail",
               "ca_free",
               %{"provider_mailbox" => "free@example.com"}
             )

    assert {:ok, :ok} =
             Comma.MemberSourceConsents.record(
               user,
               %{},
               workspace["id"],
               "gmail",
               "ca_loop",
               %{"provider_mailbox" => "loop@example.com"}
             )

    now = SystemsClock.utc_now()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: "ca_free",
      toolkit: "gmail",
      app: "Gmail",
      trigger_id: "trg_free",
      attempted_at: now
    })

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: "ca_loop",
      toolkit: "gmail",
      app: "Gmail",
      trigger_id: "trg_loop",
      attempted_at: now
    })

    # Create an active Loop bound to ca_loop + trg_loop.
    now_ms = SystemsClock.system_time(:millisecond)

    assert {:ok, _loop} =
             SalixStore.Loops.create(%{
               "id" => "loop-#{SystemsRuntime.Proc.unique_integer([:positive])}",
               "tenant_id" => workspace["salix_tenant_id"],
               "group_id" => group,
               "agent_id" => workspace["router_agent_id"],
               "session_id" => "ses-loop-test",
               "name" => "Mail watch loop",
               "trigger" => %{"type" => "event"},
               "status" => "active",
               "elf_sha256" => String.duplicate("a", 64),
               "elf_path" => "/loops/mail.elf",
               "config" => %{},
               "run_count" => 0,
               "incarnation" => 0,
               "restart_count" => 0,
               "notify_window_count" => 0,
               "created_at" => now_ms,
               "updated_at" => now_ms,
               "composio_trigger" => %{
                 "trigger_id" => "trg_loop",
                 "connected_account_id" => "ca_loop",
                 "trigger_slug" => "GMAIL_NEW_GMAIL_MESSAGE"
               }
             })

    # Removing ca_free deletes both its unshared trigger and remote Composio account.
    assert {:ok, %{"removed" => true, "remoteDeleted" => true}} =
             PluginConnections.remove_personal_source_account(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               "ca_free"
             )

    assert_received {:managed_trigger, "trg_free", "delete"}
    assert_received {:deleted_connected_account, "ca_free"}

    # Removing ca_loop preserves remote Composio account & Loop-shared trigger,
    # and opts out so solo adoption/discovery never resurrects it.
    assert {:ok, %{"removed" => true, "remoteDeleted" => false}} =
             PluginConnections.remove_personal_source_account(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               "ca_loop"
             )

    refute_received {:managed_trigger, "trg_loop", "delete"}
    refute_received {:deleted_connected_account, "ca_loop"}

    assert {:ok, discovered} =
             CommaWeb.RecommendationSources.discover(workspace, user["id"], "member")

    assert Enum.find(discovered, &(&1["connectionId"] == "ca_loop")) == nil
    assert Comma.MemberSourceConsents.bindings(workspace["id"], user["id"])["gmail"] == nil

    # Personal sources exposes the opted-out Loop account as a candidate to re-enable.
    assert {:ok, %{"sources" => [source]}} =
             PluginConnections.personal_sources(user, %{}, workspace["id"], composio_plugin_id())

    assert source["accounts"] == []
    assert source["candidates"] == [%{"id" => "ca_loop"}]
    assert source["state"] == "needs_confirmation"

    # Re-confirming clears the opt-out and restores it.
    assert {:ok, prepared} =
             PluginConnections.prepare_existing(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               "gmail",
               "ca_loop",
               %{"mode" => "add"}
             )

    assert {:ok, %{"state" => "ready"}} =
             PluginConnections.confirm_existing(
               user,
               %{},
               workspace["id"],
               composio_plugin_id(),
               prepared["state"]
             )

    assert {:ok, restored} =
             CommaWeb.RecommendationSources.discover(workspace, user["id"], "member")

    assert Enum.any?(restored, &(&1["connectionId"] == "ca_loop"))
  end

  test "on_composio_connection_deleted clears stale consent receipts and pooled items" do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "ghost-clean-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_composio_workspace!(user, "gmail")
    group = workspace["default_group_id"]

    assert {:ok, _} = Comma.Plugins.install(user, %{}, workspace["id"], composio_plugin_id())
    assert {:ok, _} = Comma.Recommendations.get(user, %{}, workspace["id"])
    assert {:ok, profile} = Comma.Recommendations.get_runtime_profile(workspace["id"], user["id"])

    assert {:ok, :ok} =
             Comma.MemberSourceConsents.record(
               user,
               %{},
               workspace["id"],
               "gmail",
               "ca_ghost",
               %{"provider_mailbox" => "ghost@example.com"}
             )

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: "ca_ghost",
      toolkit: "gmail",
      app: "Gmail",
      attempted_at: SystemsClock.utc_now()
    })

    assert :ok = PluginConnections.on_composio_connection_deleted(group, "ca_ghost")
    assert Comma.MemberSourceConsents.bindings(workspace["id"], user["id"])["gmail"] == nil

    assert Comma.Repo.get_by(Comma.Data.MemberSourceState,
             profile_id: profile.id,
             source_id: "ca_ghost"
           ) == nil
  end

  # A product-owned Composio plugin exercises account consent and replacement.
  # The built-in Slack plugin uses managed OAuth, and Routine discovery never
  # lists a Composio Slack account; a Gmail toolkit exercises Routine sources.
  defp create_composio_workspace!(user, toolkit \\ "slack") do
    workspace = create_ready_workspace!(user)

    {:ok, plugin} =
      Salix.Control.Plugins.create_definition(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        %{
          "name" => "Test messaging",
          "description" => "Custom messaging integration.",
          "owner_scope" => "group",
          "setup" => %{
            "type" => "integration",
            "default_connection" => "#{toolkit}-composio",
            "connections" => [
              %{
                "id" => "#{toolkit}-composio",
                "kind" => "composio",
                "label" => "#{String.capitalize(toolkit)} via Composio",
                "toolkit" => toolkit
              }
            ]
          }
        }
      )

    Process.put(:composio_test_plugin_id, plugin["plugin_id"])
    workspace
  end

  defp composio_plugin_id, do: Process.get(:composio_test_plugin_id)

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  # The toolkit's one consented account, or nil.
  defp consented_id(workspace_id, user_id, toolkit) do
    case Comma.MemberSourceConsents.toolkit_bindings(workspace_id, user_id, toolkit) do
      [] -> nil
      [%{"connection_id" => id}] -> id
    end
  end
end
