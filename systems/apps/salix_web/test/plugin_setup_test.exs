defmodule Salix.Control.PluginSetupTest do
  use SystemsClock.Case, async: false

  alias Salix.Control.{OAuthBindings, Plugins, PluginSetup, RemoteMCPOAuth, Tenants}
  alias SalixMCP.Gateway
  alias SalixMCP.Store, as: MCPStore

  defmodule MockLinearMCP do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    def base_url(pid) do
      case GenServer.call(pid, :base_url) do
        nil ->
          url = SalixIM.TestSupport.BanditServer.serve_plug!(__MODULE__.Plug, pid)
          GenServer.call(pid, {:set_base_url, url})
          url

        url ->
          url
      end
    end

    def calls(pid), do: GenServer.call(pid, :calls)
    def clear_calls(pid), do: GenServer.call(pid, :clear_calls)

    def expect_authorization(pid, authorization),
      do: GenServer.call(pid, {:expect_authorization, authorization})

    @impl true
    def init(opts) do
      {:ok,
       %{
         base_url: nil,
         expected_authorization: Keyword.fetch!(opts, :expected_authorization),
         calls: []
       }}
    end

    @impl true
    def handle_call(:base_url, _from, state), do: {:reply, state.base_url, state}

    def handle_call({:set_base_url, url}, _from, state),
      do: {:reply, :ok, %{state | base_url: url}}

    def handle_call(:calls, _from, state), do: {:reply, Enum.reverse(state.calls), state}
    def handle_call(:clear_calls, _from, state), do: {:reply, :ok, %{state | calls: []}}

    def handle_call({:expect_authorization, authorization}, _from, state),
      do: {:reply, :ok, %{state | expected_authorization: authorization}}

    def handle_call({:authorize, authorization, method}, _from, state) do
      authorized = authorization == state.expected_authorization
      call = %{method: method, authorized: authorized}
      {:reply, authorized, %{state | calls: [call | state.calls]}}
    end

    defmodule Plug do
      @behaviour Elixir.Plug
      import Elixir.Plug.Conn

      @impl true
      def init(owner), do: owner

      @impl true
      def call(conn, owner) do
        {:ok, body, conn} = read_body(conn)
        request = Jason.decode!(body)
        authorization = conn |> get_req_header("authorization") |> List.first()

        if GenServer.call(owner, {:authorize, authorization, request["method"]}) do
          respond(conn, request)
        else
          send_resp(conn, 401, "authorization required")
        end
      end

      defp respond(conn, %{"id" => id, "method" => "initialize"}) do
        json(conn, %{
          "jsonrpc" => "2.0",
          "id" => id,
          "result" => %{
            "protocolVersion" => "2025-06-18",
            "capabilities" => %{"tools" => %{}},
            "serverInfo" => %{"name" => "Linear Test MCP", "version" => "1.0.0"}
          }
        })
      end

      defp respond(conn, %{"id" => id, "method" => "tools/list"}) do
        json(conn, %{
          "jsonrpc" => "2.0",
          "id" => id,
          "result" => %{
            "tools" => [
              %{
                "name" => "echo",
                "description" => "Echo a marker.",
                "inputSchema" => %{
                  "type" => "object",
                  "properties" => %{"marker" => %{"type" => "string"}},
                  "required" => ["marker"]
                }
              }
            ]
          }
        })
      end

      defp respond(conn, %{"id" => id, "method" => "tools/call", "params" => params}) do
        marker = get_in(params, ["arguments", "marker"])

        json(conn, %{
          "jsonrpc" => "2.0",
          "id" => id,
          "result" => %{
            "content" => [%{"type" => "text", "text" => "LINEAR_PLUGIN_E2E #{marker}"}]
          }
        })
      end

      defp respond(conn, %{"method" => _method}), do: send_resp(conn, 202, "")

      defp json(conn, body) do
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(body))
      end
    end
  end

  # WeCom's hosted MCP for one data ability: it takes any key until a tool
  # runs, then answers a key other than "good-key" with its own error object
  # (errcode 850001) inside a successful result. The tool's data may say the
  # same words, as a mail can.
  defmodule FakeWeComMCP do
    @behaviour Elixir.Plug
    import Elixir.Plug.Conn

    def start do
      SalixIM.TestSupport.BanditServer.serve_plug!(__MODULE__)
    end

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, _opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      key = conn.query_string |> URI.decode_query() |> Map.get("apikey")
      respond(conn, request, key)
    end

    defp respond(conn, %{"id" => id, "method" => "initialize"}, _key),
      do:
        json(conn, id, %{
          "protocolVersion" => "2025-06-18",
          "capabilities" => %{"tools" => %{}},
          "serverInfo" => %{"name" => "动态日程 MCP", "version" => "1.0.5"}
        })

    defp respond(conn, %{"id" => id, "method" => "tools/list"}, _key),
      do:
        json(conn, id, %{
          "tools" => [
            %{
              "name" => "meeting_rooms_buildings_list",
              "description" => "查询企业会议室楼栋信息。",
              "inputSchema" => %{"type" => "object", "properties" => %{}}
            }
          ]
        })

    defp respond(conn, %{"id" => id, "method" => "tools/call"}, key) do
      text =
        if key == "good-key",
          do: ~s({"errcode": 0, "buildings": [{"name": "invalid api key 大厦"}]}),
          else: ~s({\n  "errcode": 850001,\n  "errmsg": "invalid api key, hint: [1]"\n})

      json(conn, id, %{"content" => [%{"type" => "text", "text" => text}], "isError" => false})
    end

    defp respond(conn, _request, _key), do: send_resp(conn, 202, "")

    defp json(conn, id, result) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result}))
    end
  end

  setup do
    previous_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      SalixStore.S3.Fake.reset()
    else
      start_supervised!(SalixStore.S3.Fake)
    end

    on_exit(fn ->
      if previous_store,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, previous_store),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)
    end)

    assert {:ok, %{created: created}} = SalixMCP.Builtins.seed_builtin_definitions()
    assert created >= 8
    {:ok, tenant} = Tenants.create(%{"name" => "Linear Plugin Test"})
    {:ok, group} = Salix.Control.Groups.create(%{"name" => "Linear"}, tenant["tenant_id"])

    %{tenant_id: tenant["tenant_id"], group_id: group["group_id"]}
  end

  test "a key is taken alone or from exactly its ability's WeCom address" do
    address = "https://qyapi.weixin.qq.com/mcp/v2/bot/schedule"
    pasted = address <> "?apikey=abc-DEF_123"

    assert PluginSetup.param_value(pasted, "apikey", address) == {:ok, "abc-DEF_123"}
    assert PluginSetup.param_value("abc-DEF_123", "apikey", address) == {:ok, "abc-DEF_123"}

    # Another ability's address, another host, plain http or no key is
    # refused, and the refusal repeats nothing that was pasted.
    for other <- [
          "https://qyapi.weixin.qq.com/mcp/v2/bot/mail?apikey=abc-DEF_123",
          "https://evil.example/mcp/v2/bot/schedule?apikey=abc-DEF_123",
          "http://qyapi.weixin.qq.com/mcp/v2/bot/schedule?apikey=abc-DEF_123",
          "https://qyapi.weixin.qq.com:8443/mcp/v2/bot/schedule?apikey=abc-DEF_123",
          address <> "?key=abc-DEF_123"
        ] do
      # The refusal carries nothing that was pasted.
      assert PluginSetup.param_value(other, "apikey", address) ==
               {:error, :credential_address_mismatch}
    end

    # A connection without an address keeps its value as it is.
    assert PluginSetup.param_value(pasted, nil, nil) == {:ok, pasted}
  end

  test "a WeCom key is kept only when a tool call with it is answered", context do
    previous_private_targets = SystemsRuntime.get_env(:salix_mcp, :allow_private_http_targets)
    SystemsRuntime.put_env(:salix_mcp, :allow_private_http_targets, true)

    on_exit(fn ->
      if is_nil(previous_private_targets),
        do: SystemsRuntime.delete_env(:salix_mcp, :allow_private_http_targets),
        else:
          SystemsRuntime.put_env(
            :salix_mcp,
            :allow_private_http_targets,
            previous_private_targets
          )
    end)

    plugin =
      Plugins.system_plugins()
      |> Enum.find(&(&1["plugin_id"] == "wecom-schedule"))
      |> Map.put("owner_scope", "system")

    [%{"mcp_id" => mcp_id}] = plugin["setup"]["mcps"]
    {:ok, builtin} = MCPStore.get_definition(mcp_id)
    [remote] = builtin["server_metadata"]["remotes"]
    base = FakeWeComMCP.start()

    assert {:ok, _definition, :updated} =
             MCPStore.upsert_system_definition(
               put_in(builtin, ["server_metadata", "remotes"], [
                 %{
                   remote
                   | "url" => base <> "/mcp/v2/bot/schedule?apikey={WECOM_SCHEDULE_APIKEY}"
                 }
               ])
             )

    bindings = fn ->
      context.tenant_id
      |> MCPStore.list_group_bindings(context.group_id)
      |> Enum.filter(&(&1["mcp_id"] == mcp_id))
    end

    # A dead key: WeCom's error object in a successful result. It is refused
    # and leaves no binding behind.
    assert {:error, :plugin_credential_rejected} =
             PluginSetup.configure_credentials(context.tenant_id, context.group_id, plugin, %{
               "WECOM_SCHEDULE_APIKEY" => "dead-key"
             })

    assert bindings.() == []

    # A working key is kept, though its data says the same words.
    assert :ok =
             PluginSetup.configure_credentials(context.tenant_id, context.group_id, plugin, %{
               "WECOM_SCHEDULE_APIKEY" => "good-key"
             })

    assert [binding] = bindings.()

    assert {:ok, %{"status" => "completed", "content" => content}} =
             Gateway.call_tool(
               context.tenant_id,
               context.group_id,
               binding["binding_id"],
               "meeting_rooms_buildings_list",
               %{}
             )

    assert content =~ "invalid api key 大厦"
    refute inspect(binding) =~ "good-key"
  end

  test "each WeCom ability's credential setup names its own address" do
    for plugin <- Plugins.system_plugins(),
        String.starts_with?(plugin["plugin_id"], "wecom-") do
      ability = String.replace_prefix(plugin["plugin_id"], "wecom-", "")

      assert %{"param" => "apikey", "address" => address} =
               PluginSetup.credential_setup(plugin, nil)

      assert address == "https://qyapi.weixin.qq.com/mcp/v2/bot/" <> ability
    end
  end

  test "seeding built-in MCP definitions is idempotent" do
    assert {:ok, %{created: 0, updated: 0, unchanged: unchanged}} =
             SalixMCP.Builtins.seed_builtin_definitions()

    assert unchanged > 0
  end

  test "setup creates an MCP binding for GitHub and reuses Feishu IM", context do
    assert {:ok, %{"bindings" => [github], "connection" => %{"kind" => "managed_oauth"}}} =
             Plugins.prepare_group_setup(context.tenant_id, context.group_id, "github")

    assert github["alias"] == "github"
    assert get_in(github, ["oauth_binding_refs", "GITHUB_ACCESS_TOKEN", "provider"]) == "github"

    assert {:ok, %{"bindings" => [], "connection" => %{"kind" => "im_connect"}}} =
             Plugins.prepare_group_setup(context.tenant_id, context.group_id, "feishu")
  end

  test "Feishu and Lark expose IM setup only and do not bind hosted MCP servers", context do
    for provider <- ["feishu", "lark"] do
      assert {:ok,
              %{
                "bindings" => [],
                "connection" => %{"kind" => "im_connect", "provider" => ^provider}
              }} =
               Plugins.prepare_group_setup(context.tenant_id, context.group_id, provider)

      assert {:error, _} =
               Plugins.prepare_group_setup(
                 context.tenant_id,
                 context.group_id,
                 provider,
                 provider <> "-native"
               )

      assert %{"connections" => connections, "mcps" => []} = plugin_status(context, provider)
      assert Enum.map(connections, & &1["kind"]) == ["im_connect"]
      refute Enum.any?(connections, &(&1["id"] == provider <> "-native"))
    end
  end

  test "managed MCP OAuth requires an active credential with every declared scope", context do
    github = Enum.find(Plugins.system_plugins(), &(&1["plugin_id"] == "github"))
    connection = hd(github["setup"]["connections"])
    required_scopes = connection["scopes"]

    assert {:ok, %{"bindings" => [binding]}} =
             Plugins.prepare_group_setup(context.tenant_id, context.group_id, "github")

    assert get_in(binding, ["oauth_binding_refs", "GITHUB_ACCESS_TOKEN", "scopes"]) ==
             Enum.sort(required_scopes)

    connection_id = "conn-github-mcp-scopes"

    assert :ok =
             SalixStore.OAuth.put(connection_id, %{
               "connection_id" => connection_id,
               "provider" => "github",
               "access_token" => "github-plugin-test-token",
               "scopes" => ["repo"],
               "status" => "active"
             })

    assert {:ok, _oauth_binding, nil} =
             OAuthBindings.put(
               context.tenant_id,
               context.group_id,
               "github",
               "github",
               connection_id
             )

    assert %{"connections" => connections, "mcps" => [mcp]} =
             plugin_status(context, "github")

    assert hd(connections)["state"] == "missing_scopes"
    assert mcp["state"] == "waiting_for_oauth"

    assert {:error, {:missing_oauth, "OAuth connection is missing required scopes"}} =
             Salix.Bindings.MCPCredentials.resolve(binding)

    assert :ok =
             SalixStore.OAuth.put(connection_id, %{
               "connection_id" => connection_id,
               "provider" => "github",
               "access_token" => "github-plugin-test-token",
               "scopes" => required_scopes,
               "status" => "active"
             })

    assert %{"connections" => connections, "mcps" => [mcp]} =
             plugin_status(context, "github")

    assert hd(connections)["state"] == "connected"
    assert mcp["state"] == "ready_on_use"

    assert {:ok, %{"GITHUB_ACCESS_TOKEN" => "github-plugin-test-token"}} =
             Salix.Bindings.MCPCredentials.resolve(binding)

    # The MCP server refused that token (a 401): the grant needs a reconnect.
    assert :ok = SalixMCP.Credentials.oauth_refs_refused(binding)

    assert %{"connections" => connections, "mcps" => [mcp]} =
             plugin_status(context, "github")

    assert hd(connections)["state"] == "reauthorization_required"
    assert mcp["state"] == "waiting_for_oauth"

    assert {:error, {:missing_oauth, "OAuth connection requires reauthorization"}} =
             Salix.Bindings.MCPCredentials.resolve(binding)
  end

  test "native MCP OAuth resolves an explicit challenge scope before metadata fallback" do
    metadata = %{"scopes_supported" => ["read", "write"]}

    assert RemoteMCPOAuth.authorization_scope(%{}, metadata) == "read write"

    assert RemoteMCPOAuth.authorization_scope(%{"scope" => "read"}, metadata) == "read"
  end

  test "X does not treat an unreadable OAuth store as absence", context do
    prefix = SalixStore.Keys.ctl_oauth_group_bindings_prefix(context.group_id)
    :ok = SalixStore.S3.Fake.set_fault({:fail, 503, :list, prefix})

    assert {:error, {:missing_oauth, _}} =
             Salix.Bindings.MCPCredentials.resolve(%{
               "mcp_id" => "mcp1_0000000000000000009",
               "tenant_id" => context.tenant_id,
               "group_id" => context.group_id,
               "config_values" => %{"X_BEARER_TOKEN" => "app-only-fallback"}
             })
  end

  test "OAuthBindings paginates past 64 bindings in select_provider_record and get_by_alias",
       context do
    for index <- 1..65 do
      id = "oauth-other-#{String.pad_leading(Integer.to_string(index), 3, "0")}"

      assert {:ok, _} =
               Salix.Control.Store.put_new(
                 SalixStore.Keys.ctl_oauth_group_binding(context.group_id, id),
                 %{"binding_id" => id, "provider" => "github", "alias" => "account-#{index}"}
               )
    end

    assert {:error, :not_found} =
             OAuthBindings.select_provider_record(context.group_id, "x", "x")

    assert {:error, :not_found} =
             OAuthBindings.get_by_alias(context.group_id, "x", "x")

    assert {:ok, _} =
             Salix.Control.Store.put_new(
               SalixStore.Keys.ctl_oauth_group_binding(context.group_id, "oauth-zz-x"),
               %{"binding_id" => "oauth-zz-x", "provider" => "x", "alias" => "x"}
             )

    assert {:ok, %{"binding_id" => "oauth-zz-x"}} =
             OAuthBindings.select_provider_record(context.group_id, "x", "x")

    assert {:ok, %{"binding_id" => "oauth-zz-x"}} =
             OAuthBindings.get_by_alias(context.group_id, "x", "x")
  end

  defmodule StalledOAuthPaginationS3 do
    def list(_prefix, _opts), do: {:ok, %{objects: [], next: "stalled-cursor"}}
  end

  test "OAuthBindings returns :invalid_pagination on repeating continuation token", context do
    prev = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, StalledOAuthPaginationS3)

    on_exit(fn ->
      if is_nil(prev),
        do: SystemsRuntime.delete_env(:salix_store, :s3_backend),
        else: SystemsRuntime.put_env(:salix_store, :s3_backend, prev)
    end)

    assert {:error, :invalid_pagination} =
             OAuthBindings.select_provider_record(context.group_id, "x", "x")

    assert {:error, :invalid_pagination} =
             OAuthBindings.get_by_alias(context.group_id, "x", "x")
  end

  defp plugin_status(context, plugin_id) do
    assert {:ok, definitions} = Plugins.list_definitions(context.tenant_id, context.group_id)
    Enum.find(definitions, &(&1["plugin_id"] == plugin_id))["setup_status"]
  end

  test "native MCP OAuth returns only to a configured Comma web origin" do
    [configured_base_url | _] =
      SystemsRuntime.fetch_env!(:salix_web, :oauth_return_base_urls)

    configured_uri = URI.parse(configured_base_url)

    configured_port =
      configured_uri.port || if(configured_uri.scheme == "https", do: 443, else: 80)

    plugin_path = "/orgs/example/projects/project/plugins/linear"

    assert RemoteMCPOAuth.redirect_after_allowed?(
             URI.to_string(%{configured_uri | path: plugin_path})
           )

    assert RemoteMCPOAuth.redirect_after_allowed?(plugin_path)

    refute RemoteMCPOAuth.redirect_after_allowed?(
             URI.to_string(%{configured_uri | path: plugin_path, port: configured_port + 1})
           )

    refute RemoteMCPOAuth.redirect_after_allowed?("https://example.test/plugins/linear")

    refute RemoteMCPOAuth.redirect_after_allowed?(
             URI.to_string(%{configured_uri | path: "/plugins/linear", userinfo: "attacker"})
           )
  end

  test "native setup is idempotent and resolves status without exposing tokens", context do
    assert {:ok, %{"bindings" => [binding], "connection" => connection}} =
             Plugins.prepare_group_setup(
               context.tenant_id,
               context.group_id,
               "linear",
               "linear-native"
             )

    assert connection["kind"] == "native_mcp_oauth"
    assert binding["alias"] == "linear"
    assert binding["placement"] == "server"
    assert binding["oauth_binding_refs"] == %{}

    assert {:ok, %{"bindings" => [same_binding]}} =
             Plugins.prepare_group_setup(
               context.tenant_id,
               context.group_id,
               "linear",
               "linear-native"
             )

    assert same_binding["binding_id"] == binding["binding_id"]
    assert same_binding["revision"] == binding["revision"]

    connection_id = "conn-linear-native-status"

    assert :ok =
             SalixStore.OAuth.put(connection_id, %{
               "connection_id" => connection_id,
               "tenant" => context.tenant_id,
               "provider" => "remote_mcp",
               "provider_kind" => "remote_mcp",
               "access_token" => "linear-native-status-token",
               "status" => "active"
             })

    assert {:ok, oauth_binding, nil} =
             OAuthBindings.put_remote_mcp(
               context.tenant_id,
               context.group_id,
               "mcp_linear_native_status",
               "linear",
               connection_id,
               %{"mcp_binding_id" => binding["binding_id"]}
             )

    assert {:ok, _binding} =
             MCPStore.set_remote_oauth_binding(
               context.tenant_id,
               context.group_id,
               binding["binding_id"],
               oauth_binding["binding_id"]
             )

    assert {:ok, definitions} = Plugins.list_definitions(context.tenant_id, context.group_id)
    status = Enum.find(definitions, &(&1["plugin_id"] == "linear"))["setup_status"]
    native = Enum.find(status["connections"], &(&1["id"] == "linear-native"))
    assert native["state"] == "connected"
    assert hd(status["mcps"])["state"] == "ready_on_use"
    refute inspect(status) =~ "token"
  end

  test "native MCP OAuth satisfies a declared authorization header at runtime", context do
    previous_private_targets = SystemsRuntime.get_env(:salix_mcp, :allow_private_http_targets)
    SystemsRuntime.put_env(:salix_mcp, :allow_private_http_targets, true)

    on_exit(fn ->
      if is_nil(previous_private_targets) do
        SystemsRuntime.delete_env(:salix_mcp, :allow_private_http_targets)
      else
        SystemsRuntime.put_env(:salix_mcp, :allow_private_http_targets, previous_private_targets)
      end
    end)

    mcp =
      start_supervised!({MockLinearMCP, expected_authorization: "Bearer linear-native-token"})

    assert {:ok, _definition, :updated} =
             MCPStore.upsert_system_definition(%{
               "mcp_id" => "mcp1_0000000000000000004",
               "tenant_id" => "",
               "name" => "Linear",
               "description" => "Linear native OAuth test MCP.",
               "server_metadata" => %{
                 "name" => "Linear",
                 "remotes" => [
                   %{
                     "target_ref" => "remote:linear",
                     "transport" => "streamable-http",
                     "url" => MockLinearMCP.base_url(mcp) <> "/mcp",
                     "headers_schema" => %{
                       "Authorization" => %{
                         "isRequired" => true,
                         "isSecret" => true,
                         "value" => "Bearer ${LINEAR_ACCESS_TOKEN}"
                       }
                     }
                   }
                 ]
               },
               "supports_server" => true,
               "recommended_placement" => "server",
               "supported_placements" => ["server"],
               "auth_requirements" => %{"linear" => ["oauth"]},
               "declared_capabilities" => %{"tools" => true},
               "environment_requirements" => %{"server" => ["public_network"]},
               "trust" => %{"source" => "system_builtin"},
               "created_by" => "system"
             })

    managed_connection_id = "conn-linear-managed-runtime"

    assert :ok =
             SalixStore.OAuth.put(managed_connection_id, %{
               "connection_id" => managed_connection_id,
               "tenant" => context.tenant_id,
               "provider" => "linear",
               "access_token" => "linear-managed-token",
               "scopes" => ~w(read write),
               "status" => "active"
             })

    assert {:ok, managed_oauth_binding, nil} =
             OAuthBindings.put(
               context.tenant_id,
               context.group_id,
               "linear",
               "linear",
               managed_connection_id
             )

    assert {:ok, %{"bindings" => [managed_binding]}} =
             Plugins.prepare_group_setup(
               context.tenant_id,
               context.group_id,
               "linear",
               "linear-managed"
             )

    assert get_in(managed_binding, ["oauth_binding_refs", "LINEAR_ACCESS_TOKEN", "provider"]) ==
             "linear"

    assert {:ok, %{"bindings" => [binding]}} =
             Plugins.prepare_group_setup(
               context.tenant_id,
               context.group_id,
               "linear",
               "linear-native"
             )

    assert binding["binding_id"] == managed_binding["binding_id"]

    assert get_in(binding, ["oauth_binding_refs", "LINEAR_ACCESS_TOKEN", "alias"]) ==
             "linear"

    connection_id = "conn-linear-native-runtime"

    assert :ok =
             SalixStore.OAuth.put(connection_id, %{
               "connection_id" => connection_id,
               "tenant" => context.tenant_id,
               "provider" => "remote_mcp",
               "provider_kind" => "remote_mcp",
               "access_token" => "linear-native-token",
               "status" => "active"
             })

    assert {:ok, oauth_binding, nil} =
             OAuthBindings.put_remote_mcp(
               context.tenant_id,
               context.group_id,
               "mcp_linear_native_runtime",
               "linear",
               connection_id,
               %{"mcp_binding_id" => binding["binding_id"]}
             )

    assert {:ok, _binding} =
             MCPStore.set_remote_oauth_binding(
               context.tenant_id,
               context.group_id,
               binding["binding_id"],
               oauth_binding["binding_id"]
             )

    assert :ok = MockLinearMCP.clear_calls(mcp)

    assert {:ok, result} =
             Gateway.call_tool(
               context.tenant_id,
               context.group_id,
               binding["binding_id"],
               "echo",
               %{"marker" => "native-plugin"}
             )

    assert result["content"] == "LINEAR_PLUGIN_E2E native-plugin"
    refute inspect(result) =~ "linear-native-token"
    assert Enum.all?(MockLinearMCP.calls(mcp), & &1.authorized)

    assert :ok = OAuthBindings.delete(context.group_id, managed_oauth_binding["binding_id"])

    assert {:ok, _connection} =
             Gateway.restart_binding(
               context.tenant_id,
               context.group_id,
               binding["binding_id"]
             )

    assert {:ok, native_only_result} =
             Gateway.call_tool(
               context.tenant_id,
               context.group_id,
               binding["binding_id"],
               "echo",
               %{"marker" => "native-only"}
             )

    assert native_only_result["content"] == "LINEAR_PLUGIN_E2E native-only"
    assert Enum.all?(MockLinearMCP.calls(mcp), & &1.authorized)

    assert {:ok, _managed_oauth_binding, nil} =
             OAuthBindings.put(
               context.tenant_id,
               context.group_id,
               "linear",
               "linear",
               managed_connection_id
             )

    assert :ok = OAuthBindings.delete(context.group_id, oauth_binding["binding_id"])
    assert :ok = MockLinearMCP.expect_authorization(mcp, "Bearer linear-managed-token")

    assert {:ok, _connection} =
             Gateway.restart_binding(
               context.tenant_id,
               context.group_id,
               binding["binding_id"]
             )

    assert {:ok, managed_fallback_result} =
             Gateway.call_tool(
               context.tenant_id,
               context.group_id,
               binding["binding_id"],
               "echo",
               %{"marker" => "managed-fallback"}
             )

    assert managed_fallback_result["content"] == "LINEAR_PLUGIN_E2E managed-fallback"
    assert Enum.all?(MockLinearMCP.calls(mcp), & &1.authorized)

    assert %{"connections" => connections, "mcps" => [mcp_status]} =
             plugin_status(context, "linear")

    assert Enum.find(connections, &(&1["id"] == "linear-native"))["state"] ==
             "not_connected"

    assert Enum.find(connections, &(&1["id"] == "linear-managed"))["state"] == "connected"
    assert mcp_status["state"] == "running"

    # Linear stops taking the managed token (revoked): the tool call is
    # refused and the grant is marked for a reconnect.
    assert :ok = MockLinearMCP.expect_authorization(mcp, "Bearer a-newer-token")

    assert {:ok, _refused} =
             Gateway.call_tool(
               context.tenant_id,
               context.group_id,
               binding["binding_id"],
               "echo",
               %{"marker" => "revoked"}
             )

    assert {:ok, %{"status" => "reauthorization_required"}} =
             SalixStore.OAuth.get(managed_connection_id)

    assert %{"connections" => connections} = plugin_status(context, "linear")

    assert Enum.find(connections, &(&1["id"] == "linear-managed"))["state"] ==
             "reauthorization_required"
  end

  test "native MCP OAuth disconnect clears the dependency and revokes its connection", context do
    assert {:ok, %{"bindings" => [mcp_binding]}} =
             Plugins.prepare_group_setup(
               context.tenant_id,
               context.group_id,
               "linear",
               "linear-native"
             )

    connection_id = "conn-linear-disconnect"

    assert :ok =
             SalixStore.OAuth.put(connection_id, %{
               "connection_id" => connection_id,
               "tenant" => context.tenant_id,
               "provider" => "remote_mcp",
               "provider_kind" => "remote_mcp",
               "access_token" => "linear-native-disconnect-token",
               "status" => "active"
             })

    assert {:ok, oauth_binding, nil} =
             OAuthBindings.put_remote_mcp(
               context.tenant_id,
               context.group_id,
               "mcp_linear_disconnect",
               "linear",
               connection_id,
               %{"mcp_binding_id" => mcp_binding["binding_id"]}
             )

    assert {:ok, _binding} =
             MCPStore.set_remote_oauth_binding(
               context.tenant_id,
               context.group_id,
               mcp_binding["binding_id"],
               oauth_binding["binding_id"]
             )

    assert :ok =
             RemoteMCPOAuth.disconnect(
               context.tenant_id,
               context.group_id,
               mcp_binding["binding_id"]
             )

    assert {:ok, disconnected} =
             MCPStore.get_binding(
               context.tenant_id,
               context.group_id,
               mcp_binding["binding_id"]
             )

    assert disconnected["remote_oauth_binding_id"] == ""
    assert {:error, :not_found} = OAuthBindings.get(context.group_id, oauth_binding["binding_id"])
    assert {:ok, revoked} = SalixStore.OAuth.get(connection_id)
    assert revoked["status"] == "revoked"
    refute Map.has_key?(revoked, "access_token")
  end

  test "setup rejects an unrelated binding that occupies the linear alias", context do
    assert {:ok, _binding} =
             MCPStore.create_binding(context.tenant_id, context.group_id, %{
               "mcp_id" => "mcp1_0000000000000000001",
               "alias" => "linear",
               "target_ref" => "remote:context7",
               "placement" => "server"
             })

    assert {:error, {:conflict, message}} =
             Plugins.prepare_group_setup(
               context.tenant_id,
               context.group_id,
               "linear",
               "linear-native"
             )

    assert message =~ "alias"
  end

  test "the coordinator is declaration-driven and limited to system plugins", context do
    setup = %{
      "owner_scope" => "system",
      "setup" => %{
        "type" => "integration",
        "default_connection" => "github-oauth",
        "connections" => [
          %{
            "id" => "github-oauth",
            "kind" => "managed_oauth",
            "provider" => "github",
            "alias" => "github",
            "credential_env_var" => "GITHUB_TOKEN",
            "scopes" => ["repo"]
          },
          %{"id" => "github-composio", "kind" => "composio", "toolkit" => "github"}
        ],
        "mcps" => [
          %{
            "mcp_id" => "mcp1_0000000000000000004",
            "alias" => "github-test",
            "target_ref" => "remote:linear",
            "placement" => "server",
            "auth_ref" => "github-oauth"
          }
        ]
      }
    }

    assert {:ok, %{"bindings" => [binding], "connection" => oauth}} =
             PluginSetup.prepare(context.tenant_id, context.group_id, setup)

    assert binding["alias"] == "github-test"
    assert get_in(binding, ["oauth_binding_refs", "GITHUB_TOKEN", "provider"]) == "github"
    assert oauth["scopes"] == ["repo"]

    assert {:error, {:bad_request, message}} =
             PluginSetup.prepare(
               context.tenant_id,
               context.group_id,
               Map.put(setup, "owner_scope", "group")
             )

    assert message =~ "system plugins"

    invalid = put_in(setup, ["setup", "connections", Access.at(0), "scopes"], "repo")

    assert {:error, {:bad_request, _message}} =
             PluginSetup.prepare(context.tenant_id, context.group_id, invalid)

    duplicate_refs =
      put_in(
        setup,
        ["setup", "mcps", Access.at(0), "auth_refs"],
        ["github-oauth", "github-oauth"]
      )

    assert {:error, {:bad_request, message}} =
             PluginSetup.prepare(context.tenant_id, context.group_id, duplicate_refs)

    assert message =~ "dependencies"

    missing_ref =
      put_in(setup, ["setup", "mcps", Access.at(0), "auth_refs"], ["missing-oauth"])

    assert {:error, {:bad_request, message}} =
             PluginSetup.prepare(context.tenant_id, context.group_id, missing_ref)

    assert message =~ "dependencies"

    composio_mcp =
      put_in(setup, ["setup", "mcps", Access.at(0), "auth_refs"], ["github-composio"])

    assert {:error, {:bad_request, message}} =
             PluginSetup.prepare(context.tenant_id, context.group_id, composio_mcp)

    assert message =~ "dependencies"
  end

  test "plugin enablement gates tools without mutating the managed binding", context do
    assert {:ok, disabled} =
             Plugins.runtime_projection(%{
               "tenant_id" => context.tenant_id,
               "group_id" => context.group_id
             })

    refute "linear" in disabled["enabled_plugin_ids"]
    refute "mcp.linear." in disabled["allowed_tool_prefixes"]

    assert {:ok, %{"bindings" => [binding]}} =
             Plugins.prepare_group_setup(
               context.tenant_id,
               context.group_id,
               "linear",
               "linear-native"
             )

    assert {:ok, _enablement} =
             Plugins.enable_group(context.tenant_id, context.group_id, "linear")

    assert {:ok, enabled} =
             Plugins.runtime_projection(%{
               "tenant_id" => context.tenant_id,
               "group_id" => context.group_id
             })

    assert "linear" in enabled["enabled_plugin_ids"]
    assert "mcp.linear." in enabled["allowed_tool_prefixes"]

    assert {:ok, _enablement} =
             Plugins.disable_group(context.tenant_id, context.group_id, "linear")

    assert {:ok, same_binding} =
             MCPStore.get_binding(context.tenant_id, context.group_id, binding["binding_id"])

    assert same_binding["binding_id"] == binding["binding_id"]
  end

  test "managed OAuth can drive first-use discovery and a tool call through a declared binding",
       context do
    previous_private_targets = SystemsRuntime.get_env(:salix_mcp, :allow_private_http_targets)
    SystemsRuntime.put_env(:salix_mcp, :allow_private_http_targets, true)

    on_exit(fn ->
      if is_nil(previous_private_targets) do
        SystemsRuntime.delete_env(:salix_mcp, :allow_private_http_targets)
      else
        SystemsRuntime.put_env(:salix_mcp, :allow_private_http_targets, previous_private_targets)
      end
    end)

    mcp =
      start_supervised!(
        {MockLinearMCP, expected_authorization: "Bearer linear-plugin-test-token"}
      )

    assert {:ok, _definition, :updated} =
             MCPStore.upsert_system_definition(%{
               "mcp_id" => "mcp1_0000000000000000004",
               "tenant_id" => "",
               "name" => "Linear",
               "description" => "Linear test MCP.",
               "server_metadata" => %{
                 "name" => "Linear",
                 "remotes" => [
                   %{
                     "target_ref" => "remote:linear",
                     "transport" => "streamable-http",
                     "url" => MockLinearMCP.base_url(mcp) <> "/mcp",
                     "headers_schema" => %{
                       "Authorization" => %{
                         "isRequired" => true,
                         "isSecret" => true,
                         "value" => "Bearer ${LINEAR_ACCESS_TOKEN}"
                       }
                     }
                   }
                 ]
               },
               "supports_server" => true,
               "recommended_placement" => "server",
               "supported_placements" => ["server"],
               "auth_requirements" => %{"linear" => ["oauth"]},
               "declared_capabilities" => %{"tools" => true},
               "environment_requirements" => %{"server" => ["public_network"]},
               "trust" => %{"source" => "system_builtin"},
               "created_by" => "system"
             })

    managed_setup = %{
      "owner_scope" => "system",
      "setup" => %{
        "type" => "integration",
        "default_connection" => "linear-managed",
        "connections" => [
          %{
            "id" => "linear-native",
            "kind" => "native_mcp_oauth",
            "scopes" => ~w(read write openid email)
          },
          %{
            "id" => "linear-managed",
            "kind" => "managed_oauth",
            "provider" => "linear",
            "alias" => "linear",
            "credential_env_var" => "LINEAR_ACCESS_TOKEN",
            "scopes" => ~w(read write)
          }
        ],
        "mcps" => [
          %{
            "mcp_id" => "mcp1_0000000000000000004",
            "alias" => "linear",
            "target_ref" => "remote:linear",
            "placement" => "server",
            "auth_refs" => ["linear-native", "linear-managed"]
          }
        ]
      }
    }

    assert {:ok, %{"bindings" => [binding]}} =
             PluginSetup.prepare(context.tenant_id, context.group_id, managed_setup)

    assert get_in(binding, ["connection", "status"]) == "missing_oauth"

    connection_id = "conn-linear-first-use"

    assert :ok =
             SalixStore.OAuth.put(connection_id, %{
               "connection_id" => connection_id,
               "tenant" => context.tenant_id,
               "provider" => "linear",
               "access_token" => "linear-plugin-test-token",
               "scopes" => ~w(read write),
               "status" => "active"
             })

    assert {:ok, _oauth_binding, nil} =
             OAuthBindings.put(
               context.tenant_id,
               context.group_id,
               "linear",
               "linear",
               connection_id
             )

    assert {:ok, result} =
             Gateway.call_tool(
               context.tenant_id,
               context.group_id,
               binding["binding_id"],
               "echo",
               %{"marker" => "managed-plugin"}
             )

    assert result["status"] == "completed"
    assert result["content"] == "LINEAR_PLUGIN_E2E managed-plugin"
    refute inspect(result) =~ "linear-plugin-test-token"

    assert {:ok, _running_binding, _definition, connection} =
             MCPStore.get_binding_with_definition(
               context.tenant_id,
               context.group_id,
               binding["binding_id"]
             )

    assert connection["status"] == "running"

    assert Enum.map(MockLinearMCP.calls(mcp), & &1.method) == [
             "initialize",
             "notifications/initialized",
             "tools/list",
             "tools/call"
           ]

    assert Enum.all?(MockLinearMCP.calls(mcp), & &1.authorized)
  end
end
