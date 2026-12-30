defmodule CommaWeb.NativePluginConnectionsTest do
  require SystemsRuntime.Proc

  use Comma.DataCase, async: false

  alias CommaWeb.PluginConnections
  alias Salix.Control.{OAuthApps, OAuthBindings}

  defmodule LegacyComposio do
    def get(_tenant), do: {:ok, %{}}

    def list_connected_accounts_all(_, _),
      do:
        {:ok,
         [
           %{
             "id" => "old-composio-github",
             "toolkit" => %{"slug" => "github"},
             "status" => "ACTIVE"
           }
         ]}
  end

  defmodule UnconfiguredComposio do
    def get(_tenant), do: {:error, :not_configured}
  end

  defmodule Provider do
    import Plug.Conn
    def init(opts), do: opts

    # The app a member's sign-in must use: their scanned bot's, unless a test
    # names the organization's.
    defp member_app,
      do: SystemsRuntime.get_env(:comma_web, :lark_member_app, {"cli_scanned", "scanned-secret"})

    def call(conn, _) do
      case conn.request_path do
        "/x-mcp" ->
          {:ok, body, conn} = read_body(conn)
          request = Jason.decode!(body)
          authorization = get_req_header(conn, "authorization")

          if probe = SystemsRuntime.get_env(:comma_web, :x_mcp_probe),
            do: SystemsRuntime.Proc.send(probe, {:x_mcp_request, authorization, request})

          if authorization in [
               ["Bearer x-reader-one"],
               ["Bearer x-reader-two"],
               ["Bearer x-oauth-user"]
             ] do
            result =
              case request["method"] do
                "initialize" ->
                  %{
                    "protocolVersion" => "2025-06-18",
                    "capabilities" => %{"tools" => %{}},
                    "serverInfo" => %{"name" => "X test", "version" => "1"}
                  }

                "tools/list" ->
                  %{
                    "tools" =>
                      Enum.map(
                        ~w(search_posts_all create_users_bookmark get_users_bookmarks unknown_read),
                        fn name ->
                          %{
                            "name" => name,
                            "inputSchema" => %{"type" => "object"},
                            "annotations" => %{"readOnlyHint" => true}
                          }
                        end
                      )
                  }

                "tools/call" ->
                  %{"content" => [%{"type" => "text", "text" => "X tool result"}]}

                _ ->
                  nil
              end

            if result do
              conn
              |> put_resp_content_type("application/json")
              |> send_resp(
                200,
                Jason.encode!(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
              )
            else
              send_resp(conn, 202, "")
            end
          else
            send_resp(conn, 401, "rejected " <> Enum.join(authorization))
          end

        "/x/token" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{
              "access_token" => "x-oauth-user",
              "token_type" => "bearer",
              "scope" =>
                "tweet.read tweet.write users.read media.write follows.read follows.write dm.read dm.write bookmark.read bookmark.write offline.access"
            })
          )

        "/linear/token" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{
              "access_token" => "linear-oauth-user",
              "token_type" => "bearer",
              "scope" => "read write"
            })
          )

        "/linear/graphql" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{
              "data" => %{
                "viewer" => %{
                  "id" => "lin-user-1",
                  "name" => "Test User",
                  "email" => "linear@comma.test"
                },
                "organization" => %{"id" => "lin-org-1", "name" => "Comma"}
              }
            })
          )

        "/linear/revoke" ->
          send_resp(conn, 200, "")

        "/x/me" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{"data" => %{"id" => "user-1", "username" => "reader"}})
          )

        "/cn-mcp" ->
          conn = fetch_query_params(conn)

          credential =
            conn.query_params["key"] || Enum.join(get_req_header(conn, "authorization"))

          if probe = SystemsRuntime.get_env(:comma_web, :cn_mcp_probe),
            do: SystemsRuntime.Proc.send(probe, {:cn_mcp_request, credential})

          cond do
            credential in [
              "amap-user-key",
              "Bearer luckin-user-token",
              "Bearer fastmail-user-token"
            ] ->
              SalixWeb.LocalOAuthMock.mcp_resource(conn)

            # AMap answers a wrong key with HTTP 200 and its own error body.
            conn.query_params["key"] ->
              conn
              |> put_resp_content_type("application/json")
              |> send_resp(
                200,
                ~s({"status":"0","info":"INVALID_USER_KEY","infocode":"10001"})
              )

            true ->
              send_resp(conn, 401, "rejected")
          end

        # Baidu Maps connects with any key and rejects a wrong one only when a
        # tool runs, as a tool error.
        "/cn-mcp-lenient" ->
          conn = fetch_query_params(conn)
          {:ok, body, conn} = read_body(conn)
          request = Jason.decode!(body)

          refused? =
            request["method"] == "tools/call" and conn.query_params["ak"] == "baidu-http-401"

          result =
            case {request["method"], conn.query_params["ak"]} do
              {"initialize", _ak} ->
                %{
                  "protocolVersion" => "2025-06-18",
                  "capabilities" => %{"tools" => %{}},
                  "serverInfo" => %{"name" => "Baidu Maps test", "version" => "1"}
                }

              {"tools/list", _ak} ->
                %{"tools" => [%{"name" => "map_geocode", "inputSchema" => %{"type" => "object"}}]}

              {"tools/call", "baidu-user-key"} ->
                %{"content" => [%{"type" => "text", "text" => ~s({"lng":116.4,"lat":39.9})}]}

              {"tools/call", "baidu-rate-limited"} ->
                %{
                  "isError" => true,
                  "content" => [%{"type" => "text", "text" => "429 Too Many Requests"}]
                }

              {"tools/call", _ak} ->
                %{
                  "isError" => true,
                  "content" => [
                    %{"type" => "text", "text" => "Authentication failed: APP不存在，AK有误请检查再重试"}
                  ]
                }

              _other ->
                nil
            end

          cond do
            refused? ->
              send_resp(conn, 401, "unauthorized")

            result ->
              conn
              |> put_resp_content_type("application/json")
              |> send_resp(
                200,
                Jason.encode!(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
              )

            true ->
              send_resp(conn, 202, "")
          end

        "/slack-mcp" ->
          authorized = get_req_header(conn, "authorization") == ["Bearer xoxp-comma-local-token"]

          if probe = SystemsRuntime.get_env(:comma_web, :slack_mcp_probe),
            do: SystemsRuntime.Proc.send(probe, {:slack_mcp_request, authorized})

          if gate = SystemsRuntime.get_env(:comma_web, :slack_mcp_gate) do
            SystemsRuntime.Proc.send(gate, {:slack_mcp_blocked, SystemsRuntime.Proc.self()})

            SystemsRuntime.Proc.receive do
              :release -> :ok
            end

            SystemsRuntime.Proc.send(gate, :slack_mcp_unblocked)
          end

          cond do
            SystemsRuntime.get_env(:comma_web, :slack_mcp_rejected, false) ->
              send_resp(conn, 400, "App not approved for Slack MCP server access.")

            authorized ->
              SalixWeb.LocalOAuthMock.mcp_resource(conn)

            true ->
              send_resp(conn, 401, "authorization required")
          end

        "/v1/local-oauth/github/token" ->
          if probe = SystemsRuntime.get_env(:comma_web, :oauth_token_probe) do
            SystemsRuntime.Proc.send(probe, {:oauth_exchange, SystemsRuntime.Proc.self()})

            SystemsRuntime.Proc.receive do
              :continue -> :ok
            end
          end

          SalixWeb.LocalOAuthMock.call(conn, [])

        # Lark's and Feishu's one-click app creation and the bot of the app it made.
        "/oauth/v1/app/registration" ->
          {:ok, body, conn} = read_body(conn)
          form = URI.decode_query(body)

          answer =
            case form["action"] do
              "init" ->
                %{"supported_auth_methods" => ["client_secret"]}

              "begin" ->
                %{"device_code" => "dc-lark", "user_code" => "ABCD-1234", "interval" => 5}

              "poll" ->
                case SystemsRuntime.get_env(:comma_web, :lark_confirmed, false) do
                  false ->
                    %{"error" => "authorization_pending"}

                  brand ->
                    brand = if brand == true, do: "lark", else: brand

                    %{
                      "client_id" => "cli_scanned",
                      "client_secret" => "scanned-secret",
                      "user_info" => %{"open_id" => "ou_member", "tenant_brand" => brand}
                    }
                end
            end

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(answer))

        # The member's own sign-in with the app their scan made.
        "/oauth/v1/device_authorization" ->
          {:ok, body, conn} = read_body(conn)
          form = URI.decode_query(body)
          {client_id, _secret} = member_app()
          true = form["client_id"] == client_id
          SystemsRuntime.put_env(:comma_web, :lark_member_scope, form["scope"])
          conn = put_resp_content_type(conn, "application/json")

          if SystemsRuntime.get_env(:comma_web, :lark_member_refused, false) do
            # An app made before it asked for the user scopes.
            send_resp(conn, 400, ~s({"error":"invalid_scope"}))
          else
            send_resp(
              conn,
              200,
              Jason.encode!(%{
                "device_code" => "dc-member",
                "user_code" => "WXYZ-9876",
                "verification_uri_complete" => "https://accounts.example/verify?code=WXYZ-9876",
                "interval" => 5,
                "expires_in" => 240
              })
            )
          end

        "/oauth/v3/token" ->
          {:ok, body, conn} = read_body(conn)
          {_client_id, secret} = member_app()

          %{"device_code" => "dc-member", "client_secret" => ^secret} =
            URI.decode_query(body)

          answer =
            cond do
              # Lark throttles with a 429 and its own JSON error, no OAuth error.
              SystemsRuntime.get_env(:comma_web, :lark_member_throttled, false) ->
                :throttled

              SystemsRuntime.get_env(:comma_web, :lark_member_confirmed, false) ->
                %{
                  "access_token" => "member-token",
                  "refresh_token" => "member-refresh",
                  "token_type" => "Bearer",
                  "expires_in" => 7200,
                  "refresh_token_expires_in" => 604_800,
                  "scope" =>
                    :comma_web
                    |> SystemsRuntime.get_env(
                      :lark_member_granted,
                      SalixIM.Provider.Lark.Registration.member_scopes("lark")
                    )
                    |> Enum.join(" ")
                }

              true ->
                %{"error" => "authorization_pending"}
            end

          if answer == :throttled do
            conn
            |> put_resp_content_type("application/json")
            |> send_resp(429, ~s({"code":99991400,"msg":"request trigger frequency limit"}))
          else
            conn
            |> put_resp_content_type("application/json")
            |> send_resp(if(answer["error"], do: 400, else: 200), Jason.encode!(answer))
          end

        "/open-apis/authen/v2/oauth/token" ->
          {:ok, body, conn} = read_body(conn)
          {client_id, secret} = member_app()

          answer =
            case Jason.decode!(body) do
              %{
                "grant_type" => "refresh_token",
                "refresh_token" => "member-refresh",
                "client_id" => ^client_id,
                "client_secret" => ^secret
              } ->
                %{
                  "code" => 0,
                  "access_token" => "member-token-2",
                  "refresh_token" => "member-refresh-2",
                  "expires_in" => 7200
                }

              %{
                "grant_type" => "authorization_code",
                "code" => code,
                "client_id" => ^client_id,
                "client_secret" => ^secret,
                "redirect_uri" => redirect_uri,
                "code_verifier" => verifier
              }
              when is_binary(code) and code != "" and is_binary(redirect_uri) and
                     is_binary(verifier) and verifier != "" ->
                %{
                  "code" => 0,
                  "access_token" => "member-oauth-token",
                  "refresh_token" => "member-refresh",
                  "token_type" => "Bearer",
                  "expires_in" => 7200,
                  "refresh_token_expires_in" => 604_800,
                  "scope" =>
                    Enum.join(SalixIM.Provider.Lark.Registration.member_scopes("lark"), " ")
                }
            end

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(answer))

        "/open-apis/authen/v1/user_info" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{
              "code" => 0,
              "data" => %{
                "open_id" =>
                  SystemsRuntime.get_env(:comma_web, :lark_member_open_id, "ou_member"),
                "name" => "Ada",
                "tenant_key" => "tk"
              }
            })
          )

        # The organization's app's directory: an email's open_id in that app.
        "/open-apis/contact/v3/users/batch_get_id" ->
          {:ok, body, conn} = read_body(conn)
          %{"emails" => [email]} = Jason.decode!(body)

          case SystemsRuntime.get_env(:comma_web, :lark_directory, %{}) do
            :unavailable ->
              conn
              |> put_resp_content_type("application/json")
              |> send_resp(400, ~s({"code":99991672,"msg":"Access denied"}))

            directory ->
              listed =
                case directory[email] do
                  nil -> %{"email" => email}
                  open_id -> %{"email" => email, "user_id" => open_id}
                end

              conn
              |> put_resp_content_type("application/json")
              |> send_resp(
                200,
                Jason.encode!(%{"code" => 0, "data" => %{"user_list" => [listed]}})
              )
          end

        "/open-apis/contact/v3/scopes" ->
          items = SystemsRuntime.get_env(:comma_web, :lark_enterprise_directory, [])
          department_ids = if items == [], do: [], else: ["od_root"]

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{
              "code" => 0,
              "data" => %{
                "department_ids" => department_ids,
                "user_ids" => [],
                "has_more" => false
              }
            })
          )

        "/open-apis/contact/v3/users/find_by_department" ->
          items = SystemsRuntime.get_env(:comma_web, :lark_enterprise_directory, [])

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{
              "code" => 0,
              "data" => %{"items" => items, "has_more" => false}
            })
          )

        "/open-apis/auth/v3/tenant_access_token/internal" ->
          # A test holds the first credential check to overlap two asks.
          with gate when not is_nil(gate) <-
                 SystemsRuntime.get_env(:comma_web, :lark_credential_gate),
               0 <- Agent.get_and_update(gate.count, &{&1, &1 + 1}) do
            send(gate.test, {:credential_check, self()})

            receive do
              :continue -> :ok
            end
          end

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{"code" => 0, "tenant_access_token" => "t", "expire" => 7200})
          )

        "/open-apis/bot/v3/info" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{
              "code" => 0,
              "bot" => %{"open_id" => "ou_bot", "app_name" => "Ada's Lark CLI"}
            })
          )

        "/notion/token" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{
              access_token: "notion-api-test",
              workspace_id: "workspace",
              workspace_name: "Test"
            })
          )

        _ ->
          SalixWeb.LocalOAuthMock.call(conn, [])
      end
    end
  end

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    keys = [
      {:salix_web, :local_oauth_mock},
      {:salix_web, :public_base_url},
      {:salix_web, :composio_settings_mod},
      {:salix_web, :composio_client_mod},
      {:salix_store, :oauth_endpoint_overrides},
      {:salix_mcp, :remote_target_overrides},
      {:salix_mcp, :private_http_target_allowlist},
      {:salix_mcp, :credential_resolver_mod},
      {:comma_web, :oauth_token_probe},
      {:comma_web, :slack_mcp_probe},
      {:comma_web, :slack_mcp_rejected},
      {:comma_web, :slack_mcp_gate},
      {:comma_web, :x_mcp_probe},
      {:comma_web, :lark_confirmed},
      {:comma_web, :lark_member_confirmed},
      {:comma_web, :lark_member_open_id},
      {:comma_web, :lark_member_throttled},
      {:comma_web, :lark_member_refused},
      {:comma_web, :lark_member_granted},
      {:comma_web, :lark_member_im_disabled},
      {:comma_web, :lark_member_scope},
      {:comma_web, :lark_member_app},
      {:comma_web, :lark_directory},
      {:comma_web, :lark_enterprise_directory},
      {:salix_im, :lark_registration_base_urls},
      {:salix_im, :lark_api_base_url},
      {:salix_im, :feishu_api_base_url},
      {:comma_web, :cn_mcp_probe}
    ]

    previous = Enum.map(keys, fn {app, key} -> {app, key, SystemsRuntime.get_env(app, key)} end)
    SystemsRuntime.put_env(:salix_web, :composio_settings_mod, LegacyComposio)
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, LegacyComposio)

    base = SalixIM.TestSupport.BanditServer.serve_plug!(Provider)
    SystemsRuntime.put_env(:salix_web, :public_base_url, base)
    SystemsRuntime.put_env(:salix_web, :local_oauth_mock, true)

    SystemsRuntime.put_env(:salix_im, :lark_registration_base_urls, %{
      "feishu" => base,
      "lark" => base
    })

    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, base <> "/open-apis")
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, base <> "/open-apis")
    SalixIM.Provider.Lark.API.reset_token_cache()
    SalixIM.Provider.Feishu.API.reset_token_cache()
    SystemsRuntime.put_env(:salix_mcp, :credential_resolver_mod, Salix.Bindings.MCPCredentials)

    lark_sign_in = %{
      "device_authorization_url" => base <> "/oauth/v1/device_authorization",
      "device_token_url" => base <> "/oauth/v3/token",
      "token_url" => base <> "/open-apis/authen/v2/oauth/token",
      "api_url" => base <> "/open-apis/authen/v1/user_info"
    }

    # Only replace provider endpoints; authorization state and callbacks remain real.
    SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
      "github" => %{
        "authorize_url" => base <> "/v1/local-oauth/github/authorize",
        "token_url" => base <> "/v1/local-oauth/github/token",
        "api_url" => base <> "/v1/local-oauth/github"
      },
      "slack" => %{
        "authorize_url" => base <> "/v1/local-oauth/slack/authorize",
        "token_url" => base <> "/v1/local-oauth/slack/token",
        "revoke_url" => base <> "/v1/local-oauth/slack/revoke"
      },
      "notion" => %{"token_url" => base <> "/notion/token"},
      "linear" => %{
        "authorize_url" => base <> "/linear/authorize",
        "token_url" => base <> "/linear/token",
        "api_url" => base <> "/linear/graphql",
        "revoke_url" => base <> "/linear/revoke"
      },
      "lark" => lark_sign_in,
      "feishu" => lark_sign_in,
      "x" => %{
        "authorize_url" => base <> "/x/authorize",
        "token_url" => base <> "/x/token",
        "api_url" => base <> "/x/me"
      }
    })

    SystemsRuntime.put_env(:salix_mcp, :remote_target_overrides, %{
      "remote:notion" => base <> "/v1/local-oauth/mcp/resource",
      "remote:linear" => base <> "/v1/local-oauth/mcp/resource",
      "remote:posthog" => base <> "/v1/local-oauth/mcp/resource",
      "remote:stripe" => base <> "/v1/local-oauth/mcp/resource",
      "remote:github" => base <> "/v1/local-oauth/mcp/resource",
      "remote:slack" => base <> "/slack-mcp",
      "remote:x" => base <> "/x-mcp",
      "remote:amap" => base <> "/cn-mcp?key={AMAP_MAPS_API_KEY}",
      "remote:luckin" => base <> "/cn-mcp",
      "remote:fastmail" => base <> "/cn-mcp",
      "remote:baidu-maps" => base <> "/cn-mcp-lenient?ak={BAIDU_MAP_API_KEY}",
      "remote:tencent-docs" => base <> "/v1/local-oauth/mcp/resource"
    })

    SystemsRuntime.put_env(:salix_mcp, :private_http_target_allowlist, [
      base <> "/v1/local-oauth/mcp/resource",
      base <> "/slack-mcp",
      base <> "/x-mcp",
      base <> "/cn-mcp",
      base <> "/cn-mcp?key=wrong-key",
      base <> "/cn-mcp?key=amap-user-key",
      base <> "/cn-mcp-lenient?ak=wrong-key",
      base <> "/cn-mcp-lenient?ak=baidu-rate-limited",
      base <> "/cn-mcp-lenient?ak=baidu-http-401",
      base <> "/cn-mcp-lenient?ak=baidu-user-key"
    ])

    on_exit(fn ->
      # Background MCP refreshes must not outlive this test's sandbox and mocks.
      eventually(
        fn ->
          SystemsRuntime.TaskSupervisor.children(SalixWeb.OAuthMCPRefreshSupervisor) == []
        end,
        3000
      )

      Enum.each(previous, fn
        {app, key, nil} -> SystemsRuntime.delete_env(app, key)
        {app, key, value} -> SystemsRuntime.put_env(app, key, value)
      end)

      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "native-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)
    {:ok, _} = SalixMCP.Builtins.seed_builtin_definitions()

    {:ok, _} =
      OAuthApps.put(workspace["salix_tenant_id"], "notion", %{
        "client_id" => "test",
        "client_secret" => "test"
      })

    {:ok, _} =
      OAuthApps.put(workspace["salix_tenant_id"], "linear", %{
        "client_id" => "test",
        "client_secret" => "test"
      })

    %{user: user, workspace: workspace}
  end

  test "Lark installs by a scan: the member's own bot, which the uninstall retires", %{
    user: user,
    workspace: w
  } do
    assert {:ok, plugins} = Comma.Plugins.list(user, %{}, w["id"])
    assert Enum.any?(plugins, &(&1["id"] == "lark"))

    # The first call begins the scan: the link to show, and the device code sealed.
    assert {:ok, begun} = PluginConnections.install(user, %{}, w["id"], "lark")
    refute begun["plugin"]["installed"]
    assert %{"state" => "waiting", "url" => url, "token" => token} = begun["registration"]
    assert url =~ "https://open.larksuite.com/page/cli?"
    assert url =~ "user_code=ABCD-1234"
    refute token =~ "dc-lark"

    # Not confirmed yet: asked again with the registration sealed again.
    assert {:ok, waiting} =
             PluginConnections.install(user, %{}, w["id"], "lark", %{"registration" => token})

    assert %{"state" => "waiting", "token" => next} = waiting["registration"]
    refute waiting["plugin"]["installed"]

    assert {:ok, %{"registration" => %{"state" => "expired"}}} =
             PluginConnections.install(user, %{}, w["id"], "lark", %{
               "registration" => next <> "x"
             })

    SystemsRuntime.put_env(:comma_web, :lark_confirmed, true)

    assert {:ok, installed} =
             PluginConnections.install(user, %{}, w["id"], "lark", %{"registration" => next})

    assert installed["plugin"]["installed"]
    refute Jason.encode!(installed) =~ "scanned-secret"

    # The same dialog then asks for the member's own sign-in with that app,
    # which their Routine reads with. Until it is confirmed, the plugin stays
    # installed and the sign-in shows as not connected.
    assert %{
             "state" => "waiting",
             "step" => "member",
             "url" => "https://accounts.example/verify?code=WXYZ-9876",
             "token" => member_token
           } = installed["registration"]

    refute member_token =~ "dc-member"

    member_source = fn ->
      {:ok, %{"sources" => sources}} =
        PluginConnections.personal_sources(user, %{}, w["id"], "lark")

      Enum.find(sources, &(&1["connectionId"] == "lark-member"))
    end

    assert %{"kind" => "managed_oauth", "state" => "needs_authorization"} = member_source.()

    # The sign-in asks for what the Routine reads and what the bot reads and
    # edits as the member, and for a refresh token.
    asked = String.split(SystemsRuntime.get_env(:comma_web, :lark_member_scope))
    assert "search:message" in asked and "docx:document:readonly" in asked

    assert Enum.sort(asked) ==
             Enum.sort(
               SalixIM.Provider.Lark.Registration.member_scopes("lark") ++ ["offline_access"]
             )

    assert {:ok, %{"registration" => %{"state" => "waiting", "step" => "member"}}} =
             PluginConnections.install(user, %{}, w["id"], "lark", %{
               "registration" => member_token
             })

    # Lark throttling the poll only slows it down; the sign-in goes on.
    SystemsRuntime.put_env(:comma_web, :lark_member_throttled, true)

    assert {:ok,
            %{"registration" => %{"state" => "waiting", "step" => "member", "slowDown" => true}}} =
             PluginConnections.install(user, %{}, w["id"], "lark", %{
               "registration" => member_token
             })

    SystemsRuntime.delete_env(:comma_web, :lark_member_throttled)

    assert {:ok, _} = Comma.Recommendations.get(user, %{}, w["id"])
    SystemsRuntime.put_env(:comma_web, :lark_member_confirmed, true)

    # The code reached someone else, who confirmed it: their sign-in is refused.
    SystemsRuntime.put_env(:comma_web, :lark_member_open_id, "ou_someone_else")

    assert {:ok, %{"registration" => %{"state" => "failed", "error" => "not_app_owner"}}} =
             PluginConnections.install(user, %{}, w["id"], "lark", %{
               "registration" => member_token
             })

    assert %{"state" => "needs_authorization"} = member_source.()
    SystemsRuntime.delete_env(:comma_web, :lark_member_open_id)

    assert {:ok, signed_in} =
             PluginConnections.install(user, %{}, w["id"], "lark", %{
               "registration" => member_token
             })

    refute Map.has_key?(signed_in, "registration")
    assert %{"state" => "ready"} = member_source.()

    # The Routine discovers the new source, as after an install.
    {:ok, profile} = Comma.Recommendations.get_runtime_profile(w["id"], user["id"])

    assert Enum.any?(Comma.Repo.all(Oban.Job), fn job ->
             job.worker == "Comma.Workers.RecommendationSourceSync" and
               job.args["profile_id"] == profile.id
           end)

    # The platform can refuse a grant that looks ready here (an admin took a
    # scope back): Reconnect still asks for a new sign-in.
    assert {:ok, %{"registration" => %{"state" => "waiting", "step" => "member"}}} =
             PluginConnections.reauthorize(user, %{}, w["id"], "lark", %{
               "connection_id" => "lark-member"
             })

    # The Routine finds it as the member's own Lark source (including when a legacy caller passes "generic").
    assert {:ok, [%{"appId" => "lark", "kind" => "managed_oauth", "appName" => "Lark"}]} =
             CommaWeb.RecommendationSources.discover(w, user["id"], "member")

    assert {:ok, [%{"appId" => "lark", "kind" => "managed_oauth", "appName" => "Lark"}]} =
             CommaWeb.RecommendationSources.discover(w, user["id"], "generic")

    # It refreshes with the member's own app, not a tenant Lark app.
    [binding] =
      w["default_group_id"]
      |> Salix.Control.OAuthBindings.list()
      |> Enum.filter(&(&1["provider"] == "lark"))

    # Its own alias, beside any Lark credential an Agent asks for, and only
    # for work done for the member.
    assert binding["alias"] == "lark-member"
    assert binding["owner"] == "comma_user|" <> user["id"]

    # The bot's own reads as a signed-in person (meetings, documents) use it
    # only for a call that acts for the member: as the Comma user, or as the
    # Lark user who writes to their own bot. For anyone else, and for a call
    # that acts for nobody, it does not exist.
    {:ok, [%{"connect_id" => bot}]} =
      SalixIM.ProviderConnects.list_group_im_connects(w["default_group_id"], "lark")

    reads_for = fn principal_ref ->
      acting = %{
        "trusted_origin" => principal_ref && %{"principal_ref" => principal_ref},
        "connect_id" => bot,
        "group_id" => w["default_group_id"]
      }

      {:ok, accounts} = Salix.Bindings.IMLarkUserAccounts.list(w["default_group_id"], acting)
      {Enum.map(accounts, & &1["alias"]), acting}
    end

    assert {["lark-member"], owner} = reads_for.(%{"subject_id" => user["id"]})
    agent_id = CommaWeb.TestWorkers.with_default_worker!(w)["default_worker_agent_id"]

    assert {:ok, "member-token"} =
             Salix.Bindings.IMLarkUserAccounts.access_token(agent_id, "lark-member", owner)

    assert {["lark-member"], _} =
             reads_for.(%{"connect_id" => bot, "subject_id" => "ou_member"})

    for other <- [
          nil,
          %{"subject_id" => "another-user"},
          %{"connect_id" => bot, "subject_id" => "ou_someone_else"},
          %{"connect_id" => "another-bot", "subject_id" => "ou_member"}
        ] do
      assert {[], acting} = reads_for.(other)

      assert {:error, :not_found} =
               Salix.Bindings.IMLarkUserAccounts.access_token("any", "lark-member", acting)
    end

    {:ok, grant} = SalixStore.OAuth.get(binding["connection_id"])
    :ok = SalixStore.OAuth.put(binding["connection_id"], %{grant | "expires_at" => 1})

    member_ref = %{
      "tenant_id" => w["salix_tenant_id"],
      "group_id" => w["default_group_id"],
      "oauth_binding_refs" => %{
        "TOKEN" => %{
          "binding_id" => binding["binding_id"],
          "provider" => "lark",
          "credential" => "access_token"
        }
      }
    }

    # In a personal sole-owner Workspace, MCPCredentials.resolve allows the
    # owner's scanned member credential (including IM send scopes) and refreshes
    # it with the member's own app.
    assert {:ok, %{"TOKEN" => "member-token-2"}} =
             Salix.Bindings.MCPCredentials.resolve(member_ref)

    assert {:ok, %{"TOKEN" => "member-token-2"}} =
             Salix.Bindings.MCPCredentials.resolve_internal(member_ref)

    assert {:ok, [connect]} =
             SalixIM.ProviderConnects.list_group_im_connects(w["default_group_id"], "lark")

    assert %{
             "app_id" => "cli_scanned",
             "events" => "socket",
             "owner_only" => true,
             "owner_open_id" => "ou_member"
           } = connect

    # Lark refuses the app a scope a connect needs since it was made: the
    # member sees which, and Reconnect scans again to update the same app.
    bot_sources = fn ->
      {:ok, %{"sources" => sources}} =
        PluginConnections.personal_sources(user, %{}, w["id"], "lark")

      Enum.filter(sources, &(&1["kind"] == "im_connect"))
    end

    assert bot_sources.() == []

    {:ok, stored} =
      SalixIM.ProviderConnects.get_active_connect_by_id(
        w["default_group_id"],
        connect["connect_id"],
        "lark"
      )

    :ok = SalixIM.ProviderConnects.note_missing_scope(stored, "im:message.group_msg")

    assert [source] = bot_sources.()

    assert %{
             "connectionId" => "lark-im",
             "kind" => "im_connect",
             "state" => "needs_reauthorization",
             "missingScopes" => ["im:message.group_msg"]
           } = source

    assert {:ok, rescan} =
             PluginConnections.reauthorize(user, %{}, w["id"], "lark", %{
               "connection_id" => "lark-im"
             })

    assert %{"state" => "waiting", "url" => url, "token" => token} = rescan["registration"]
    assert URI.decode_query(URI.parse(url).query)["clientID"] == "cli_scanned"

    assert {:ok, rescanned} =
             PluginConnections.reauthorize(user, %{}, w["id"], "lark", %{
               "connection_id" => "lark-im",
               "registration" => token
             })

    refute Map.has_key?(rescanned, "registration")

    assert {:ok, [%{"connect_id" => same, "missing_scopes" => []}]} =
             SalixIM.ProviderConnects.list_group_im_connects(w["default_group_id"], "lark")

    assert same == connect["connect_id"]
    assert bot_sources.() == []

    assert {:ok, removed} = PluginConnections.uninstall(user, %{}, w["id"], "lark")
    refute removed["installed"]

    # The member's sign-in goes with the bot.
    assert [] ==
             w["default_group_id"]
             |> Salix.Control.OAuthBindings.list()
             |> Enum.filter(&(&1["provider"] == "lark"))

    assert {:ok, []} =
             SalixIM.ProviderConnects.list_group_im_connects(w["default_group_id"], "lark")
  end

  test "overlapping asks of a Feishu scan keep the app the winner connected", %{
    user: user,
    workspace: w
  } do
    assert {:ok, begun} = PluginConnections.install(user, %{}, w["id"], "feishu")
    %{"token" => token} = begun["registration"]
    SystemsRuntime.put_env(:comma_web, :lark_confirmed, "feishu")

    {:ok, count} = Agent.start_link(fn -> 0 end)
    gate = %{count: count, test: SystemsRuntime.Proc.self()}
    SystemsRuntime.put_env(:comma_web, :lark_credential_gate, gate)
    on_exit(fn -> SystemsRuntime.delete_env(:comma_web, :lark_credential_gate) end)

    ask = %{"registration" => token}
    first = Task.async(fn -> PluginConnections.install(user, %{}, w["id"], "feishu", ask) end)

    held =
      receive do
        {:credential_check, held} -> held
      end

    assert {:ok, %{"plugin" => %{"installed" => true}}} =
             PluginConnections.install(user, %{}, w["id"], "feishu", ask)

    send(held, :continue)
    assert {:ok, %{"plugin" => %{"installed" => true}}} = Task.await(first, :infinity)

    assert :none = SalixIM.Ports.ProviderAppStore.get_feishu_tenant_app(w["salix_tenant_id"])

    assert {:ok, [_connect]} =
             SalixIM.ProviderConnects.list_group_im_connects(w["default_group_id"], "feishu")

    assert {:ok, _removed} = PluginConnections.uninstall(user, %{}, w["id"], "feishu")
  end

  test "a scan whose install failed after its bot connected finishes", %{
    user: user,
    workspace: w
  } do
    assert {:ok, begun} = PluginConnections.install(user, %{}, w["id"], "lark")
    %{"token" => token} = begun["registration"]
    SystemsRuntime.put_env(:comma_web, :lark_confirmed, true)

    # The bot is connected and the plugin is not installed.
    assert {:ok, connect} =
             SalixIM.ProviderConnects.finish_lark_registration(
               w["salix_tenant_id"],
               w["default_group_id"],
               "feishu",
               "dc-lark",
               owner: true
             )

    # The same scan asked again answers the same app and installs.
    assert {:ok, %{"plugin" => %{"installed" => true}}} =
             PluginConnections.install(user, %{}, w["id"], "lark", %{"registration" => token})

    assert {:ok, [same]} =
             SalixIM.ProviderConnects.list_group_im_connects(w["default_group_id"], "lark")

    assert same["connect_id"] == connect["connect_id"]
    assert {:ok, _removed} = PluginConnections.uninstall(user, %{}, w["id"], "lark")
  end

  for provider <- ~w(lark feishu) do
    test "#{provider}: installed without the owner's sign-in, a chat request shows the card and its scans end it",
         %{user: user, workspace: w} do
      provider = unquote(provider)
      {:ok, _} = Comma.Plugins.install(user, %{}, w["id"], provider)
      conversation_id = SalixStore.Ids.new_conversation_id()

      ask = fn call_id -> request_card(user, w, provider, conversation_id, call_id) end

      assert {card, _events} = ask.("call-card")
      assert %{"status" => "running", "request_id" => request_id} = Jason.decode!(card)

      status = fn ->
        {:ok, request} =
          SalixAgent.CapabilityRequests.get(
            w["default_group_id"],
            request_id,
            w["salix_tenant_id"]
          )

        request["status"]
      end

      press = fn opts -> PluginConnections.install(user, %{}, w["id"], provider, opts) end

      # No bot yet: the card's first code makes it, its second signs the owner in.
      assert {:ok, %{"registration" => %{"url" => url, "token" => token}}} = press.(%{})
      assert url =~ "/page/cli?"
      SystemsRuntime.put_env(:comma_web, :lark_confirmed, provider)

      assert {:ok, %{"registration" => %{"step" => "member"}}} =
               press.(%{"registration" => token})

      # Cancelled there and pressed again, only the sign-in is left.
      assert {:ok, %{"registration" => %{"step" => "member"}}} = press.(%{})

      # An app without the scopes the sign-in needs is updated by a scan first.
      SystemsRuntime.put_env(:comma_web, :lark_member_refused, true)

      assert {:ok, %{"registration" => %{"url" => url, "token" => token} = update}} =
               press.(%{})

      refute update["step"]
      assert URI.decode_query(URI.parse(url).query)["clientID"] == "cli_scanned"
      SystemsRuntime.delete_env(:comma_web, :lark_member_refused)

      assert {:ok, %{"registration" => %{"step" => "member", "token" => member_token}}} =
               press.(%{"registration" => token})

      assert status.() == "pending"
      SystemsRuntime.put_env(:comma_web, :lark_member_confirmed, true)
      assert {:ok, signed_in} = press.(%{"registration" => member_token})
      refute Map.has_key?(signed_in, "registration")
      assert status.() == "completed"

      # Signed in, there is nothing left to ask for: no card, no scan.
      assert %{"status" => "installed"} = Jason.decode!(ask.("call-again"))

      assert {:ok, again} = press.(%{})
      refute Map.has_key?(again, "registration")

      assert {:ok, _removed} = PluginConnections.uninstall(user, %{}, w["id"], provider)
    end
  end

  for provider <- ~w(lark feishu) do
    test "#{provider}: a complete sign-in stays complete when the organization turns sending off",
         %{user: user, workspace: w} do
      provider = unquote(provider)
      w = team_workspace!(w)
      org_app!(w, provider, %{user["email"] => "ou_team_member"})

      SystemsRuntime.put_env(
        :comma_web,
        :lark_member_granted,
        SalixIM.Provider.Lark.Registration.desired_member_scopes(provider)
      )

      sign_in_team_member!(user, w, provider)
      SystemsRuntime.put_env(:comma_web, :lark_member_im_disabled, ["im_speak"])

      assert %{"status" => "installed"} =
               Jason.decode!(request_card(user, w, provider, "cnv-send", "call-send"))

      assert {:ok, again} = PluginConnections.install(user, %{}, w["id"], provider)
      refute Map.has_key?(again, "registration")
    end

    test "#{provider}: a sign-in without the scopes the organization turned off is complete",
         %{user: user, workspace: w} do
      provider = unquote(provider)
      w = team_workspace!(w)
      org_app!(w, provider, %{user["email"] => "ou_team_member"})
      SystemsRuntime.put_env(:comma_web, :lark_member_im_disabled, ["im_speak"])

      granted =
        SalixIM.Provider.Lark.Registration.member_scopes(provider) --
          SalixStore.OAuth.LarkSuite.ScopeCatalog.disabled_only_scopes(["im_speak"])

      # The sign-in lacks a scope a Workspace without that policy needs.
      assert granted != SalixIM.Provider.Lark.Registration.member_scopes(provider)
      SystemsRuntime.put_env(:comma_web, :lark_member_granted, granted)
      sign_in_team_member!(user, w, provider)

      assert %{"status" => "installed"} =
               Jason.decode!(request_card(user, w, provider, "cnv-off", "call-off"))

      assert {:ok, again} = PluginConnections.install(user, %{}, w["id"], provider)
      refute Map.has_key?(again, "registration")

      # Turned on again, the grant is short of it and the card comes back.
      SystemsRuntime.delete_env(:comma_web, :lark_member_im_disabled)
      assert {card, _events} = request_card(user, w, provider, "cnv-off", "call-on")
      assert %{"status" => "running"} = Jason.decode!(card)
    end
  end

  test "adding Lark again installs a bot a scan already connected, without a new scan", %{
    user: user,
    workspace: w
  } do
    SystemsRuntime.put_env(:comma_web, :lark_confirmed, true)

    assert {:ok, _connect} =
             SalixIM.ProviderConnects.finish_lark_registration(
               w["salix_tenant_id"],
               w["default_group_id"],
               "feishu",
               "dc-lark",
               owner: true
             )

    assert {:ok, answer} = PluginConnections.install(user, %{}, w["id"], "lark")
    assert answer["plugin"]["installed"]
    # No scan for the bot: only the member's own sign-in is asked for.
    assert %{"step" => "member"} = answer["registration"]
    assert {:ok, _removed} = PluginConnections.uninstall(user, %{}, w["id"], "lark")
  end

  test "a Feishu account's scan of the Lark plugin fails and connects nothing", %{
    user: user,
    workspace: w
  } do
    assert {:ok, begun} = PluginConnections.install(user, %{}, w["id"], "lark")
    %{"token" => token} = begun["registration"]
    SystemsRuntime.put_env(:comma_web, :lark_confirmed, "feishu")

    assert {:ok, %{"registration" => %{"state" => "failed", "error" => error}}} =
             PluginConnections.install(user, %{}, w["id"], "lark", %{"registration" => token})

    assert error =~ "Feishu account"

    assert {:ok, []} =
             SalixIM.ProviderConnects.list_group_im_connects(w["default_group_id"], "lark")
  end

  test "Feishu installs by a scan: the member's own bot owns its app, beside the Workspace's Feishu app, and the uninstall retires it",
       %{user: user, workspace: w} do
    # The Workspace already has a Feishu app of its own; a scan makes another.
    assert {:ok, _app} =
             SalixIM.Ports.ProviderAppStore.put_feishu_tenant_app(w["salix_tenant_id"], %{
               "app_id" => "cli_workspace",
               "app_secret" => "workspace-secret"
             })

    assert {:ok, plugins} = Comma.Plugins.list(user, %{}, w["id"])

    assert %{"name" => "飞书", "category" => "China Services"} =
             Enum.find(plugins, &(&1["id"] == "feishu"))

    assert {:ok, localized} = Comma.Plugins.list(user, %{}, w["id"], locale: "zh-CN")
    assert %{"category" => "中国服务"} = Enum.find(localized, &(&1["id"] == "feishu"))

    assert {:ok, begun} = PluginConnections.install(user, %{}, w["id"], "feishu")
    refute begun["plugin"]["installed"]
    assert %{"state" => "waiting", "url" => url, "token" => token} = begun["registration"]
    assert url =~ "https://open.feishu.cn/page/cli?"

    # A Lark account's app is not a Feishu bot.
    SystemsRuntime.put_env(:comma_web, :lark_confirmed, "lark")

    assert {:ok, %{"registration" => %{"state" => "failed", "error" => error}}} =
             PluginConnections.install(user, %{}, w["id"], "feishu", %{"registration" => token})

    assert error =~ "Lark account"

    SystemsRuntime.put_env(:comma_web, :lark_confirmed, "feishu")

    assert {:ok, installed} =
             PluginConnections.install(user, %{}, w["id"], "feishu", %{"registration" => token})

    assert installed["plugin"]["installed"]
    refute Jason.encode!(installed) =~ "scanned-secret"

    assert {:ok, %{"app_id" => "cli_workspace"}} =
             SalixIM.Ports.ProviderAppStore.get_feishu_tenant_app(w["salix_tenant_id"])

    assert {:ok, [connect]} =
             SalixIM.ProviderConnects.list_group_im_connects(w["default_group_id"], "feishu")

    assert %{
             "app_id" => "cli_scanned",
             "events" => "socket",
             "owner_only" => true,
             "owner_open_id" => "ou_member",
             "webhook_url" => ""
           } = connect

    # Its long connection opens with the app's own secret.
    assert {:ok, sockets} = SalixIM.ProviderConnects.list_socket_connects()

    assert Enum.any?(
             sockets,
             &(&1["connect_id"] == connect["connect_id"] and &1["app_secret"] == "scanned-secret")
           )

    assert {:ok, removed} = PluginConnections.uninstall(user, %{}, w["id"], "feishu")
    refute removed["installed"]

    assert {:ok, []} =
             SalixIM.ProviderConnects.list_group_im_connects(w["default_group_id"], "feishu")

    # The Workspace's own Feishu app is not the scan's to remove.
    assert {:ok, %{"app_id" => "cli_workspace"}} =
             SalixIM.Ports.ProviderAppStore.get_feishu_tenant_app(w["salix_tenant_id"])
  end

  # A Team Workspace's member signs in to Feishu or Lark with the
  # organization's own OAuth app: no bot of the Workspace is needed, and the
  # sign-in is the member's alone.
  for provider <- ["feishu", "lark"] do
    @provider provider

    test "#{provider}: a Team Workspace member without a bot signs in with the organization's app, for their own reads only",
         %{user: user, workspace: w} do
      provider = @provider
      member_alias = provider <> "-member"
      w = team_workspace!(w)
      group = w["default_group_id"]
      org_app!(w, provider, %{user["email"] => "ou_team_member"})

      # The plugin installs without a scan; the dialog asks for the sign-in at once.
      assert {:ok, installed} = PluginConnections.install(user, %{}, w["id"], provider)
      assert installed["plugin"]["installed"]

      assert %{"state" => "waiting", "step" => "member", "token" => token} =
               installed["registration"]

      assert {:ok, []} = SalixIM.ProviderConnects.list_group_im_connects(group, provider)

      assert %{"state" => "needs_authorization"} = member_source(user, w, provider)

      assert {:ok, %{"registration" => %{"state" => "waiting", "step" => "member"}}} =
               PluginConnections.install(user, %{}, w["id"], provider, %{"registration" => token})

      SystemsRuntime.put_env(:comma_web, :lark_member_confirmed, true)

      # The link reached a colleague, who confirmed it: the organization's
      # directory names another account for the member's email, so it is refused.
      SystemsRuntime.put_env(:comma_web, :lark_member_open_id, "ou_colleague")

      assert {:ok, %{"registration" => %{"state" => "failed", "error" => "not_app_owner"}}} =
               PluginConnections.install(user, %{}, w["id"], provider, %{"registration" => token})

      assert [] = group |> OAuthBindings.list() |> Enum.filter(&(&1["provider"] == provider))

      # The member's own account confirms.
      SystemsRuntime.put_env(:comma_web, :lark_member_open_id, "ou_team_member")

      assert {:ok, signed_in} =
               PluginConnections.install(user, %{}, w["id"], provider, %{"registration" => token})

      refute Map.has_key?(signed_in, "registration")
      assert %{"state" => "ready"} = member_source(user, w, provider)

      [binding] = group |> OAuthBindings.list() |> Enum.filter(&(&1["provider"] == provider))
      assert binding["alias"] == member_alias
      assert binding["owner"] == "comma_user|" <> user["id"]
      assert binding["provider_account_id"] == "ou_team_member"
      {:ok, grant} = SalixStore.OAuth.get(binding["connection_id"])
      assert grant["app_source"] == %{"kind" => "tenant_oauth_app"}

      accounts =
        if provider == "lark",
          do: Salix.Bindings.IMLarkUserAccounts,
          else: Salix.Bindings.IMFeishuUserAccounts

      acting = fn subject ->
        %{
          "trusted_origin" => subject && %{"principal_ref" => %{"subject_id" => subject}},
          "group_id" => group
        }
      end

      agent_id = CommaWeb.TestWorkers.with_default_worker!(w)["default_worker_agent_id"]
      mine = acting.(user["id"])

      # A user-state read for the member resolves their token, and refreshes
      # it with the organization's app.
      assert {:ok, [%{"alias" => ^member_alias, "open_id" => "ou_team_member"}]} =
               accounts.list(group, mine)

      assert {:ok, "member-token"} = accounts.access_token(agent_id, member_alias, mine)
      :ok = SalixStore.OAuth.put(binding["connection_id"], %{grant | "expires_at" => 1})
      assert {:ok, "member-token-2"} = accounts.access_token(agent_id, member_alias, mine)

      # Without a bot, the sign-in gives the Group's Router and Workers the
      # member connect, with only the member's operations.
      assert accounts.member_connect?(group)
      {:ok, %{"router_agent_id" => router_id}} = Salix.Control.Groups.get(group)
      member_apis = Enum.sort(SalixIM.Provider.OperationRegistry.member_api_names(provider))

      for id <- [router_id, agent_id] do
        assert {:ok, connects} = SalixIM.Provider.list_connects(id)

        assert %{"provider" => ^provider, "member_only" => true} =
                 Enum.find(connects, &(&1["connect_id"] == member_alias))

        assert {:ok, %{"apis" => apis}} = SalixIM.Provider.provider_manual(provider, id)
        assert apis |> Enum.map(& &1["name"]) |> Enum.sort() == member_apis
      end

      # For another member, and for nobody, the sign-in does not exist.
      {:ok, other} =
        Comma.Accounts.create_user(%{
          "email" => "team-other-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      for someone <- [other["id"], nil] do
        assert {:ok, []} = accounts.list(group, acting.(someone))

        assert {:error, :not_found} =
                 accounts.access_token(agent_id, member_alias, acting.(someone))
      end

      refute SalixAgent.OAuthCredentials.usable_by?(binding, "comma_user|" <> other["id"])

      # Another member cannot ask the registration, nor sign in in this Workspace.
      assert {:error, _} =
               PluginConnections.install(other, %{}, w["id"], provider, %{
                 "registration" => token
               })

      assert {:error, _} =
               PluginConnections.reauthorize(other, %{}, w["id"], provider, %{
                 "connection_id" => member_alias
               })

      # A registration another Workspace began is not asked here.
      other_w = other |> create_ready_workspace!() |> team_workspace!()
      org_app!(other_w, provider, %{other["email"] => "ou_other_member"})

      assert {:ok, %{"registration" => %{"token" => other_token}}} =
               PluginConnections.install(other, %{}, other_w["id"], provider)

      assert {:ok, %{"registration" => %{"state" => "failed", "step" => "member"}}} =
               PluginConnections.reauthorize(user, %{}, w["id"], provider, %{
                 "registration" => other_token
               })

      assert [%{"binding_id" => same, "provider_account_id" => "ou_team_member"}] =
               group |> OAuthBindings.list() |> Enum.filter(&(&1["provider"] == provider))

      assert same == binding["binding_id"]

      assert [] =
               other_w["default_group_id"]
               |> OAuthBindings.list()
               |> Enum.filter(&(&1["provider"] == provider))

      # Uninstall ends the sign-in; the organization's app stays.
      assert {:ok, removed} = PluginConnections.uninstall(user, %{}, w["id"], provider)
      refute removed["installed"]

      assert [] = group |> OAuthBindings.list() |> Enum.filter(&(&1["provider"] == provider))
      refute accounts.member_connect?(group)

      assert {:ok, %{"client_id" => "cli_org"}} =
               OAuthApps.get_own(w["salix_tenant_id"], provider)
    end

    test "#{provider}: a Team Workspace sign-in fails closed without the organization's app",
         %{user: user, workspace: w} do
      provider = @provider
      w = team_workspace!(w)

      # The deployment's default app is never the organization's.
      {:ok, _} =
        OAuthApps.put_default(provider, %{
          "client_id" => "cli_default",
          "client_secret" => "default-secret"
        })

      on_exit(fn -> OAuthApps.delete_default(provider) end)

      # Without the organization's app, adding the plugin is the bot's scan as before.
      assert {:ok, begun} = PluginConnections.install(user, %{}, w["id"], provider)
      refute begun["plugin"]["installed"]
      assert %{"state" => "waiting", "url" => url} = begun["registration"]
      refute Map.has_key?(begun["registration"], "step")
      assert url =~ "/page/cli?"

      {:ok, _} = Comma.Plugins.install(user, %{}, w["id"], provider)

      assert {:ok,
              %{
                "registration" => %{
                  "state" => "failed",
                  "step" => "member",
                  "error" => error
                }
              }} =
               PluginConnections.reauthorize(user, %{}, w["id"], provider, %{
                 "connection_id" => provider <> "-member"
               })

      assert error == "#{provider} organization app is not configured"
      refute SystemsRuntime.get_env(:comma_web, :lark_member_scope)

      # A Workspace whose tenant is not its organization's has no organization app.
      org_app!(w, provider, %{user["email"] => "ou_team_member"})

      {1, _} =
        Comma.Data.Workspace
        |> where([workspace], workspace.id == ^w["id"])
        |> Comma.Repo.update_all(set: [org_salix_tenant_id: "tnt_another_org"])

      assert {:ok, %{"registration" => %{"state" => "failed", "error" => ^error}}} =
               PluginConnections.reauthorize(user, %{}, w["id"], provider, %{
                 "connection_id" => provider <> "-member"
               })

      refute SystemsRuntime.get_env(:comma_web, :lark_member_scope)

      assert [] =
               w["default_group_id"]
               |> OAuthBindings.list()
               |> Enum.filter(&(&1["provider"] == provider))
    end

    test "#{provider}: the organization's app falls back to browser OAuth when its directory cannot name the member",
         %{user: user, workspace: w} do
      provider = @provider
      w = team_workspace!(w)
      org_app!(w, provider)
      SystemsRuntime.put_env(:comma_web, :lark_member_confirmed, true)

      expected_host =
        if provider == "feishu", do: "accounts.feishu.cn", else: "accounts.larksuite.com"

      # No account for the member's email: fall back to interactive browser OAuth
      # against the organization's app so the member authenticates directly.
      assert {:ok, installed} = PluginConnections.install(user, %{}, w["id"], provider)
      assert installed["plugin"]["installed"]
      assert is_nil(installed["registration"])

      assert %{"state" => install_state, "authorizationUrl" => install_url} =
               installed["authorization"]

      uri = URI.parse(install_url)
      params = URI.decode_query(uri.query || "")
      scopes = String.split(params["scope"] || "", " ", trim: true)
      assert uri.host == expected_host
      assert params["client_id"] == "cli_org"
      assert params["code_challenge_method"] == "S256"
      assert "im:message:readonly" in scopes
      refute "im:message.history:readonly" in scopes
      assert "offline_access" in scopes
      refute SystemsRuntime.get_env(:comma_web, :lark_member_scope)

      assert [] =
               w["default_group_id"]
               |> OAuthBindings.list()
               |> Enum.filter(&(&1["provider"] == provider))

      # Completing the callback + verify_only via install persists the member's personal binding.
      assert {:page, 200, _} =
               SalixWeb.OAuthFlow.handle_callback(provider, %{
                 "state" => provider_state(installed),
                 "code" => "org-auth-code"
               })

      assert {:ok, %{"plugin" => %{"installed" => true}}} =
               PluginConnections.install(user, %{}, w["id"], provider, %{
                 "verify_only" => true,
                 "authorization_state" => install_state
               })

      assert [binding] =
               w["default_group_id"]
               |> OAuthBindings.list()
               |> Enum.filter(&(&1["provider"] == provider))

      assert binding["alias"] == provider <> "-member"
      assert binding["provider_account_id"] == "ou_member"
      assert binding["owner"] == "comma_user|" <> user["id"]

      {:ok, stored} = SalixStore.OAuth.get(binding["connection_id"])
      assert stored["owner"] == "comma_user|" <> user["id"]
      assert stored["app_source"] == %{"kind" => "tenant_oauth_app"}
      assert stored["comma_member"]["user_id"] == user["id"]
      assert stored["access_token"] == "member-oauth-token"

      # Reauthorizing when the directory is unavailable also falls back to browser OAuth.
      SystemsRuntime.put_env(:comma_web, :lark_directory, :unavailable)
      SystemsRuntime.put_env(:comma_web, :lark_member_open_id, "ou_member_2")

      assert {:ok, reauth} =
               PluginConnections.reauthorize(user, %{}, w["id"], provider, %{
                 "connection_id" => provider <> "-member"
               })

      assert is_nil(reauth["registration"])

      assert %{"state" => reauth_state, "authorizationUrl" => reauth_url} =
               reauth["authorization"]

      assert URI.parse(reauth_url).host == expected_host

      assert {:page, 200, _} =
               SalixWeb.OAuthFlow.handle_callback(provider, %{
                 "state" => provider_state(reauth),
                 "code" => "org-auth-code-2"
               })

      assert {:ok, %{"plugin" => %{"installed" => true}}} =
               PluginConnections.reauthorize(user, %{}, w["id"], provider, %{
                 "connection_id" => provider <> "-member",
                 "verify_only" => true,
                 "authorization_state" => reauth_state
               })

      assert [%{"provider_account_id" => "ou_member_2"}] =
               w["default_group_id"]
               |> OAuthBindings.list()
               |> Enum.filter(&(&1["provider"] == provider))

      # A directory failing AFTER a device code was shown still fails closed (no bypass).
      SystemsRuntime.put_env(:comma_web, :lark_directory, %{user["email"] => "ou_member_3"})
      SystemsRuntime.put_env(:comma_web, :lark_member_open_id, "ou_member_3")

      assert {:ok, %{"registration" => %{"state" => "waiting", "token" => token}}} =
               PluginConnections.reauthorize(user, %{}, w["id"], provider, %{
                 "connection_id" => provider <> "-member"
               })

      SystemsRuntime.put_env(:comma_web, :lark_directory, :unavailable)

      assert {:ok,
              %{"registration" => %{"state" => "failed", "error" => "directory_unavailable"}}} =
               PluginConnections.install(user, %{}, w["id"], provider, %{"registration" => token})

      assert [%{"provider_account_id" => "ou_member_2"}] =
               w["default_group_id"]
               |> OAuthBindings.list()
               |> Enum.filter(&(&1["provider"] == provider))
    end

    test "#{provider}: the organization's app falls back to Contacts enterprise_email when batch_get_id misses",
         %{user: user, workspace: w} do
      provider = @provider
      w = team_workspace!(w)
      org_app!(w, provider)
      SystemsRuntime.put_env(:comma_web, :lark_member_open_id, "ou_enterprise_member")
      SystemsRuntime.put_env(:comma_web, :lark_member_confirmed, true)

      # Substring-only enterprise_email matches are not accepted for device-code sign-in;
      # they fall back to browser OAuth without requesting a device code.
      SystemsRuntime.put_env(:comma_web, :lark_enterprise_directory, [
        %{
          "open_id" => "ou_other_person",
          "name" => "Other",
          "enterprise_email" => user["email"] <> ".extra"
        }
      ])

      assert {:ok, installed} = PluginConnections.install(user, %{}, w["id"], provider)
      assert is_nil(installed["registration"])
      assert %{"state" => _, "authorizationUrl" => _} = installed["authorization"]
      refute SystemsRuntime.get_env(:comma_web, :lark_member_scope)

      # Ambiguous duplicate enterprise_email matches also fall back to browser OAuth.
      SystemsRuntime.put_env(:comma_web, :lark_enterprise_directory, [
        %{
          "open_id" => "ou_dup_1",
          "name" => "Dup One",
          "enterprise_email" => user["email"]
        },
        %{
          "open_id" => "ou_dup_2",
          "name" => "Dup Two",
          "enterprise_email" => String.upcase(user["email"])
        }
      ])

      assert {:ok, reauth} =
               PluginConnections.reauthorize(user, %{}, w["id"], provider, %{
                 "connection_id" => provider <> "-member"
               })

      assert is_nil(reauth["registration"])
      assert %{"state" => _, "authorizationUrl" => _} = reauth["authorization"]
      refute SystemsRuntime.get_env(:comma_web, :lark_member_scope)

      # A unique case-insensitive enterprise_email match resolves the member's open_id.
      SystemsRuntime.put_env(:comma_web, :lark_enterprise_directory, [
        %{
          "open_id" => "ou_enterprise_member",
          "name" => "Ada",
          "email" => "",
          "enterprise_email" => String.upcase(user["email"])
        }
      ])

      assert {:ok,
              %{
                "registration" => %{
                  "state" => "waiting",
                  "step" => "member",
                  "token" => token
                }
              }} =
               PluginConnections.reauthorize(user, %{}, w["id"], provider, %{
                 "connection_id" => provider <> "-member"
               })

      requested_scopes =
        SystemsRuntime.get_env(:comma_web, :lark_member_scope, "")
        |> String.split(" ", trim: true)

      assert "im:message:readonly" in requested_scopes

      assert {:ok, %{"plugin" => %{"installed" => true, "mcps" => []}}} =
               PluginConnections.install(user, %{}, w["id"], provider, %{
                 "registration" => token
               })

      assert [%{"provider_account_id" => "ou_enterprise_member"}] =
               w["default_group_id"]
               |> OAuthBindings.list()
               |> Enum.filter(&(&1["provider"] == provider))
    end

    test "#{provider}: a Team Workspace without the organization's app signs in with its own bot",
         %{user: user, workspace: w} do
      provider = @provider
      w = team_workspace!(w)

      # The deployment's default app is never the organization's.
      {:ok, _} =
        OAuthApps.put_default(provider, %{
          "client_id" => "cli_default",
          "client_secret" => "default-secret"
        })

      on_exit(fn -> OAuthApps.delete_default(provider) end)

      assert {:ok, %{"registration" => %{"token" => scan}}} =
               PluginConnections.install(user, %{}, w["id"], provider)

      SystemsRuntime.put_env(:comma_web, :lark_confirmed, provider)

      assert {:ok, installed} =
               PluginConnections.install(user, %{}, w["id"], provider, %{"registration" => scan})

      assert installed["plugin"]["installed"]

      assert %{"state" => "waiting", "step" => "member", "token" => token} =
               installed["registration"]

      # The bot's app: only the person whose scan made it confirms.
      SystemsRuntime.put_env(:comma_web, :lark_member_confirmed, true)
      SystemsRuntime.put_env(:comma_web, :lark_member_open_id, "ou_colleague")

      assert {:ok, %{"registration" => %{"state" => "failed", "error" => "not_app_owner"}}} =
               PluginConnections.install(user, %{}, w["id"], provider, %{"registration" => token})

      SystemsRuntime.delete_env(:comma_web, :lark_member_open_id)

      assert {:ok, signed_in} =
               PluginConnections.install(user, %{}, w["id"], provider, %{"registration" => token})

      refute Map.has_key?(signed_in, "registration")

      [binding] =
        w["default_group_id"]
        |> OAuthBindings.list()
        |> Enum.filter(&(&1["provider"] == provider))

      assert binding["provider_account_id"] == "ou_member"
      {:ok, grant} = SalixStore.OAuth.get(binding["connection_id"])
      assert %{"kind" => "lark_im_connect"} = grant["app_source"]

      team_member_ref = %{
        "tenant_id" => w["salix_tenant_id"],
        "group_id" => w["default_group_id"],
        "owner" => binding["owner"],
        "oauth_binding_refs" => %{
          "TOKEN" => %{
            "binding_id" => binding["binding_id"],
            "provider" => provider,
            "credential" => "access_token"
          }
        }
      }

      assert {:error, {:missing_oauth, mcp_err}} =
               Salix.Bindings.MCPCredentials.resolve(team_member_ref)

      assert mcp_err =~ "IM send scopes cannot be injected into MCP servers"

      assert {:ok, %{"TOKEN" => "member-token"}} =
               Salix.Bindings.MCPCredentials.resolve_internal(team_member_ref)

      # A sign-in with the member's own bot is no member connect: the bot is
      # the Group's connect.
      accounts =
        if provider == "lark",
          do: Salix.Bindings.IMLarkUserAccounts,
          else: Salix.Bindings.IMFeishuUserAccounts

      refute accounts.member_connect?(w["default_group_id"])

      assert {:ok, %{"router_agent_id" => router_id}} =
               Salix.Control.Groups.get(w["default_group_id"])

      assert {:ok, connects} = SalixIM.Provider.list_connects(router_id)
      refute Enum.any?(connects, &(&1["member_only"] == true))
      assert Enum.any?(connects, &(&1["provider"] == provider))

      assert {:ok, _removed} = PluginConnections.uninstall(user, %{}, w["id"], provider)
    end

    test "#{provider}: a Personal Workspace still signs in with its bot, not its tenant's app",
         %{user: user, workspace: w} do
      provider = @provider
      org_app!(w, provider)

      assert {:ok, begun} = PluginConnections.install(user, %{}, w["id"], provider)
      refute begun["plugin"]["installed"]
      refute Map.has_key?(begun["registration"], "step")
      assert begun["registration"]["url"] =~ "/page/cli?"
    end
  end

  defmodule DefaultMemberImPolicyBridge do
    def member_im_policy(_org_id),
      do:
        {:ok,
         %{
           require_directory_email_match: false,
           personal_im_attribution_suffix: false,
           disabled_personal_im_capabilities:
             SystemsRuntime.get_env(:comma_web, :lark_member_im_disabled, [])
         }}
  end

  defp sign_in_team_member!(user, w, provider) do
    SystemsRuntime.put_env(:comma_web, :lark_member_confirmed, true)
    SystemsRuntime.put_env(:comma_web, :lark_member_open_id, "ou_team_member")

    assert {:ok, %{"registration" => %{"step" => "member", "token" => token}}} =
             PluginConnections.install(user, %{}, w["id"], provider)

    assert {:ok, signed_in} =
             PluginConnections.install(user, %{}, w["id"], provider, %{"registration" => token})

    refute Map.has_key?(signed_in, "registration")
  end

  # The Router's `plugin.request_install` for the owner's message in a chat.
  defp request_card(user, w, plugin_id, conversation_id, call_id) do
    SalixAgent.Tools.PluginInstall.request_install(
      %{"plugin_id" => plugin_id, "reason" => "Use your own account."},
      %{
        agent_id: w["router_agent_id"],
        session_id: SalixStore.Ids.new_session_id(),
        tool_call_id: call_id,
        group_id: w["default_group_id"],
        tenant_id: w["salix_tenant_id"],
        acting:
          {:person,
           %{
             "provider" => "internal",
             "conversation_id" => conversation_id,
             "principal_ref" => %{"namespace" => "comma_user", "subject_id" => user["id"]}
           }, nil}
      }
    )
  end

  defp team_workspace!(w) do
    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, DefaultMemberImPolicyBridge)

    on_exit(fn ->
      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    end)

    {1, _} =
      Comma.Data.Workspace
      |> where([workspace], workspace.id == ^w["id"])
      |> Comma.Repo.update_all(
        set: [
          kind: "team",
          org_id: "org_" <> w["id"],
          org_name: "Lark Corp",
          org_salix_tenant_id: w["salix_tenant_id"],
          bft_user_id: "bft_" <> w["id"],
          binding_id: "bnd_" <> w["id"],
          binding_version: 1
        ]
      )

    Map.put(w, "kind", "team")
  end

  # The organization's own app, as `BridgeForTeams.OrgOAuthApps` saves it.
  defp org_app!(w, provider, directory \\ %{}) do
    SystemsRuntime.put_env(
      :comma_web,
      :lark_directory,
      Map.merge(SystemsRuntime.get_env(:comma_web, :lark_directory, %{}), directory)
    )

    {:ok, _} =
      OAuthApps.put(w["salix_tenant_id"], provider, %{
        "client_id" => "cli_org",
        "client_secret" => "org-secret"
      })

    SystemsRuntime.put_env(:comma_web, :lark_member_app, {"cli_org", "org-secret"})
  end

  defp member_source(user, w, provider) do
    {:ok, %{"sources" => sources}} =
      PluginConnections.personal_sources(user, %{}, w["id"], provider)

    Enum.find(sources, &(&1["connectionId"] == provider <> "-member"))
  end

  test "X installs with a workspace token, reads through MCP, rotates, and disconnects", %{
    user: user,
    workspace: w
  } do
    SystemsRuntime.put_env(:comma_web, :x_mcp_probe, SystemsRuntime.Proc.self())
    assert {:ok, prompt} = PluginConnections.install(user, %{}, w["id"], "x-twitter")
    assert prompt["configuration"]["key"] == "X_BEARER_TOKEN"
    refute prompt["plugin"]["installed"]
    assert prompt["authorization"] == nil
    refute_received {:x_mcp_request, _, _}

    assert {:ok, installed} =
             PluginConnections.install(user, %{}, w["id"], "x-twitter", %{
               "config_values" => %{"X_BEARER_TOKEN" => "x-reader-one"}
             })

    assert installed["plugin"]["installed"]
    refute Jason.encode!(installed) =~ "x-reader-one"
    assert_received {:x_mcp_request, ["Bearer x-reader-one"], %{"method" => "initialize"}}
    assert {:ok, status} = PluginConnections.get(user, %{}, w["id"], "x-twitter")
    assert status["connection"]["state"] == "connected"

    [binding] = SalixMCP.Store.list_group_bindings(w["salix_tenant_id"], w["default_group_id"])
    assert binding["placement"] == "server"

    assert get_in(binding, ["connection", "discovered", "tools"]) |> Enum.map(& &1["name"]) == [
             "search_posts_all"
           ]

    refute Jason.encode!(binding) =~ "x-reader-one"

    assert {:ok, %{"status" => "completed"}} =
             SalixMCP.Gateway.call_tool(
               w["salix_tenant_id"],
               w["default_group_id"],
               binding["binding_id"],
               "search_posts_all",
               %{"query" => "comma", "max_results" => 10}
             )

    assert_received {:x_mcp_request, ["Bearer x-reader-one"], %{"method" => "tools/call"}}

    # Even misleading remote readOnlyHint annotations cannot admit writes or unknown tools.
    for tool <- ~w(create_users_bookmark get_users_bookmarks unknown_read) do
      assert {:error, :mcp_tool_not_allowed} =
               SalixMCP.Gateway.call_tool(
                 w["salix_tenant_id"],
                 w["default_group_id"],
                 binding["binding_id"],
                 tool,
                 %{}
               )
    end

    refute_received {:x_mcp_request, _, %{"method" => "tools/call"}}

    assert {:ok, _} =
             PluginConnections.install(user, %{}, w["id"], "x-twitter", %{
               "config_values" => %{"X_BEARER_TOKEN" => "x-reader-two"}
             })

    assert_received {:x_mcp_request, ["Bearer x-reader-two"], %{"method" => "initialize"}}
    assert {:ok, removed} = PluginConnections.uninstall(user, %{}, w["id"], "x-twitter")
    refute removed["installed"]

    assert {:error, :not_found} =
             SalixMCP.Store.get_binding(
               w["salix_tenant_id"],
               w["default_group_id"],
               binding["binding_id"]
             )

    assert {:error, :not_found} =
             SalixMCP.Gateway.call_tool(
               w["salix_tenant_id"],
               w["default_group_id"],
               binding["binding_id"],
               "search_posts_all",
               %{}
             )
  end

  test "still.fail installs by showing the line a station connects with, a device of its own each time; uninstalling removes them",
       %{user: user, workspace: w} do
    group = w["default_group_id"]
    assert {:ok, first} = PluginConnections.install(user, %{}, w["id"], "stillfail")
    assert first["plugin"]["installed"]

    assert %{"key" => "STILLFAIL_CONNECT_LINE", "format" => "show", "value" => line} =
             first["configuration"]

    assert ["comma", server, "salix_conn_" <> _] = String.split(line, " ")
    assert server != ""

    assert {:ok, %{"connection" => %{"state" => "connected"}}} =
             PluginConnections.get(user, %{}, w["id"], "stillfail")

    # Asked again: another station's line, another device.
    assert {:ok, second} = PluginConnections.install(user, %{}, w["id"], "stillfail")
    refute second["configuration"]["value"] == line
    assert length(stillfail_devices(group)) == 2

    assert Enum.all?(stillfail_devices(group), &(&1["meta"]["owner_user_id"] == user["id"]))

    # What a station sent of its workspace's statistics goes with its device.
    [device | _] = stillfail_devices(group)

    {:ok, station} =
      SalixStore.StillfailStations.ensure(w["salix_tenant_id"], group, device["device_id"])

    assert {:ok, _} =
             SalixStore.StationStatsIndex.apply_page(station, device["device_id"], %{
               "epoch" => "e1",
               "reset" => true,
               "rows" => [
                 %{
                   "key" => "stillfail|usage|1",
                   "source" => "stillfail",
                   "kind" => "usage",
                   "rev" => 1,
                   "row" => %{"day" => "2026-11-01", "person" => "ann@x", "calls" => 1}
                 }
               ]
             })

    assert {:ok, [_]} =
             SalixStore.StationStats.usage(
               group,
               "2026-11-01",
               "2026-11-01",
               :person,
               "stillfail"
             )

    assert {:ok, removed} = PluginConnections.uninstall(user, %{}, w["id"], "stillfail")
    refute removed["installed"]
    assert stillfail_devices(group) == []

    assert {:ok, []} =
             SalixStore.StationStats.usage(
               group,
               "2026-11-01",
               "2026-11-01",
               :person,
               "stillfail"
             )
  end

  test "still.fail lists the stations it connected and disconnects one, the others and the plugin staying",
       %{user: user, workspace: w} do
    group = w["default_group_id"]
    assert {:ok, first} = PluginConnections.install(user, %{}, w["id"], "stillfail")
    assert first["plugin"]["stations"]
    assert {:ok, _} = PluginConnections.install(user, %{}, w["id"], "stillfail")

    assert {:ok, %{"stations" => [_, _] = stations}} =
             PluginConnections.stillfail_stations(user, %{}, w["id"], "stillfail")

    [gone, kept] = Enum.map(stations, & &1["id"])

    assert {:ok, %{"stations" => [%{"id" => ^kept}]}} =
             PluginConnections.disconnect_stillfail_station(user, %{}, w["id"], "stillfail", gone)

    assert Enum.map(stillfail_devices(group), & &1["device_id"]) == [kept]

    assert {:ok, %{"stations" => [%{"id" => ^kept}]}} =
             PluginConnections.stillfail_stations(user, %{}, w["id"], "stillfail")

    assert {:ok, %{"connection" => %{"state" => "connected"}}} =
             PluginConnections.get(user, %{}, w["id"], "stillfail")

    # Gone already, or another kind of device of the Group: not one of its stations.
    assert {:error, :not_found} =
             PluginConnections.disconnect_stillfail_station(user, %{}, w["id"], "stillfail", gone)
  end

  defp stillfail_devices(group) do
    {:ok, devices} = SalixEnv.Registry.list_by_group(group)
    Enum.filter(devices, &(get_in(&1, ["meta", "device_kind"]) == "stillfail"))
  end

  test "X rejects invalid credentials and another user cannot configure its connection", %{
    user: user,
    workspace: w
  } do
    SystemsRuntime.put_env(:comma_web, :x_mcp_probe, SystemsRuntime.Proc.self())

    assert {:error, {:bad_request, _}} =
             PluginConnections.install(user, %{}, w["id"], "x-twitter", %{
               "config_values" => %{"X_BEARER_TOKEN" => "Bearer accidental-prefix"}
             })

    refute_received {:x_mcp_request, _, _}

    assert {:error, :plugin_credential_rejected} =
             PluginConnections.install(user, %{}, w["id"], "x-twitter", %{
               "config_values" => %{"X_BEARER_TOKEN" => "rejected-secret"}
             })

    assert {:ok, plugins} = Comma.Plugins.list(user, %{}, w["id"])
    refute Enum.find(plugins, &(&1["id"] == "x-twitter"))["installed"]
    bindings = SalixMCP.Store.list_group_bindings(w["salix_tenant_id"], w["default_group_id"])
    refute Jason.encode!(bindings) =~ "rejected-secret"

    {:ok, other} =
      Comma.Accounts.create_user(%{
        "email" => "x-other-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    assert {:error, :forbidden} =
             PluginConnections.install(other, %{}, w["id"], "x-twitter", %{
               "config_values" => %{"X_BEARER_TOKEN" => "x-reader-two"}
             })

    refute_received {:x_mcp_request, ["Bearer x-reader-two"], _}
  end

  test "Salix X prefers newly connected OAuth and only falls back after disconnect", %{
    workspace: w
  } do
    SystemsRuntime.put_env(:comma_web, :x_mcp_probe, SystemsRuntime.Proc.self())
    w = CommaWeb.TestWorkers.with_default_worker!(w)
    agent_id = w["default_worker_agent_id"]

    assert :ok =
             Salix.Control.Plugins.configure_group_credentials(
               w["salix_tenant_id"],
               w["default_group_id"],
               "x-twitter",
               "x-api-key",
               %{"X_BEARER_TOKEN" => "x-reader-one"}
             )

    call = fn ->
      SalixMCP.Provider.call_tool(
        agent_id,
        "x",
        "search_posts_all",
        %{"query" => "comma", "max_results" => 10},
        %{}
      )
    end

    write = fn ->
      SalixMCP.Provider.call_tool(
        agent_id,
        "x",
        "create_users_bookmark",
        %{"id" => "user-1", "tweet_id" => "post-1"},
        %{}
      )
    end

    assert {:error, missing_tool} = write.()
    assert missing_tool =~ "not found"
    {oauth, connection} = connect_x_oauth_callback(w)
    assert eventually(fn -> x_tool_discovered?(w, "create_users_bookmark") end)
    assert {:ok, %{"status" => "completed"}} = call.()
    assert_received {:x_mcp_request, ["Bearer x-oauth-user"], %{"method" => "tools/call"}}
    refute_received {:x_mcp_request, ["Bearer x-reader-one"], %{"method" => "tools/call"}}

    assert {:ok, %{"status" => "completed"}} = write.()

    assert_received {:x_mcp_request, ["Bearer x-oauth-user"],
                     %{"method" => "tools/call", "params" => %{"name" => "create_users_bookmark"}}}

    # Old read grants still read and the connection reports the missing scopes.
    :ok =
      SalixStore.OAuth.put(
        connection["connection_id"],
        Map.put(connection, "scopes", ~w(tweet.read users.read offline.access))
      )

    assert {:ok, %{"status" => "completed"}} = call.()
    assert_received {:x_mcp_request, ["Bearer x-oauth-user"], %{"method" => "tools/call"}}
    assert shared_x_oauth_state(w) == "missing_scopes"
    :ok = SalixStore.OAuth.put(connection["connection_id"], connection)

    # OAuth discovery came from the callback, without a manual MCP refresh.
    assert x_tool_discovered?(w, "create_users_bookmark")

    assert :ok =
             SalixStore.OAuth.put(
               connection["connection_id"],
               Map.put(connection, "status", "revoked")
             )

    assert {:ok, result} = call.()
    refute result["status"] == "completed"
    assert {:ok, result} = write.()
    refute result["status"] == "completed"
    refute_received {:x_mcp_request, _, %{"method" => "tools/call"}}
    assert shared_x_oauth_state(w) == "reauthorization_required"

    assert :ok = OAuthBindings.delete(w["default_group_id"], oauth["binding_id"])

    assert eventually(fn ->
             x_tool_discovered?(w, "search_posts_all") and
               not x_tool_discovered?(w, "create_users_bookmark")
           end)

    assert {:error, missing_tool} = write.()
    assert missing_tool =~ "not found"
    refute_received {:x_mcp_request, _, %{"method" => "tools/call"}}
    assert {:ok, %{"status" => "completed"}} = call.()
    assert_received {:x_mcp_request, ["Bearer x-reader-one"], %{"method" => "tools/call"}}

    {oauth, _} = connect_x_oauth(w)
    assert eventually(fn -> x_tool_discovered?(w, "create_users_bookmark") end)

    assert :ok =
             Salix.Control.Plugins.disconnect_group_credentials(
               w["salix_tenant_id"],
               w["default_group_id"],
               "x-twitter",
               "x-api-key"
             )

    assert {:ok, _} = OAuthBindings.get(w["default_group_id"], oauth["binding_id"])
    assert {:ok, %{"status" => "completed"}} = call.()
    assert_received {:x_mcp_request, ["Bearer x-oauth-user"], %{"method" => "tools/call"}}

    # With no fallback token, failed discovery can retain schemas but never grants access.
    assert :ok = OAuthBindings.delete(w["default_group_id"], oauth["binding_id"])

    assert eventually(fn ->
             case SalixMCP.Store.list_group_bindings(w["salix_tenant_id"], w["default_group_id"]) do
               [binding] -> get_in(binding, ["connection", "status"]) == "missing_config"
               _ -> false
             end
           end)

    assert x_tool_discovered?(w, "create_users_bookmark")
    assert {:ok, denied} = write.()
    refute denied["status"] == "completed"
    refute_received {:x_mcp_request, _, %{"method" => "tools/call"}}
  end

  defp x_tool_discovered?(workspace, name) do
    case SalixMCP.Store.list_group_bindings(
           workspace["salix_tenant_id"],
           workspace["default_group_id"]
         ) do
      [binding] ->
        Enum.any?(
          get_in(binding, ["connection", "discovered", "tools"]) || [],
          &(&1["name"] == name)
        )

      _ ->
        false
    end
  end

  defp connect_x_oauth_callback(workspace) do
    {:ok, _} =
      OAuthApps.put(workspace["salix_tenant_id"], "x", %{
        "client_id" => "x-test-client",
        "client_secret" => "x-test-secret"
      })

    {:ok, authorization} =
      SalixWeb.OAuthFlow.start_authorization(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        "x",
        %{"alias" => "x"}
      )

    assert {:page, 200, _} =
             SalixWeb.OAuthFlow.handle_callback("x", %{
               "state" => authorization["state"],
               "code" => "test-code"
             })

    {:ok, oauth} = OAuthBindings.select_provider_record(workspace["default_group_id"], "x", "x")
    {:ok, connection} = SalixStore.OAuth.get(oauth["connection_id"])
    {oauth, connection}
  end

  defp shared_x_oauth_state(workspace) do
    {:ok, definitions} =
      Salix.Control.Plugins.list_definitions(
        workspace["salix_tenant_id"],
        workspace["default_group_id"]
      )

    definitions
    |> Enum.find(&(&1["plugin_id"] == "x-twitter"))
    |> get_in(["setup_status", "connections"])
    |> Enum.find(&(&1["id"] == "x-managed"))
    |> Map.fetch!("state")
  end

  defp connect_x_oauth(workspace, alias_name \\ "x") do
    id = "x-oauth-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    connection = %{
      "connection_id" => id,
      "provider" => "x",
      "access_token" => "x-oauth-user",
      "scopes" =>
        ~w(tweet.read tweet.write users.read media.write follows.read follows.write dm.read dm.write bookmark.read bookmark.write offline.access),
      "status" => "active"
    }

    :ok = SalixStore.OAuth.put(id, connection)

    {:ok, oauth, _} =
      OAuthBindings.put(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        "x",
        alias_name,
        id
      )

    {oauth, connection}
  end

  test "Slack requires managed OAuth and supplies the member token to MCP", %{
    user: user,
    workspace: w
  } do
    SystemsRuntime.put_env(:comma_web, :slack_mcp_probe, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_web, :composio_settings_mod, UnconfiguredComposio)
    assert {:ok, status} = PluginConnections.get(user, %{}, w["id"], "slack")
    assert status["connection"]["id"] == "slack-managed"
    assert status["connection"]["state"] == "not_connected"
    assert {:ok, _} = Comma.Recommendations.get(user, %{}, w["id"])
    assert {:ok, profile} = Comma.Recommendations.get_runtime_profile(w["id"], user["id"])

    old_source = %{
      "appId" => "slack",
      "appName" => "Slack",
      "connectionId" => "old-slack",
      "kind" => "composio",
      "toolkit" => "slack",
      "label" => "Slack",
      "enabled" => false
    }

    profile
    |> Ecto.Changeset.change(sources: [old_source], auto_enable_new_sources: true)
    |> Comma.Repo.update!()

    assert {:ok, install} = PluginConnections.install(user, %{}, w["id"], "slack")
    refute install["plugin"]["installed"]
    url = install["authorization"]["authorizationUrl"]
    assert URI.parse(url).path == "/v1/local-oauth/slack/authorize"
    scopes = URI.decode_query(URI.parse(url).query)["user_scope"] |> String.split(",")
    assert "channels:history" in scopes
    assert "search:read" in scopes
    assert "search:read.public" in scopes
    refute_received {:slack_mcp_request, _}

    SalixWeb.OAuthFlow.handle_callback("slack", %{
      "state" => provider_state(install),
      "code" => "test"
    })

    assert {:ok, completed} = verify(user, w, "slack", install)
    assert completed["plugin"]["installed"]
    binding = await_binding_status(w, "running")
    assert binding["connection"]["tool_count"] > 0
    assert_received {:slack_mcp_request, true}

    assert {:ok, %{"SLACK_USER_TOKEN" => "xoxp-comma-local-token"}} =
             Salix.Bindings.MCPCredentials.resolve(binding)

    assert {:ok, %{"status" => "completed"}} =
             SalixMCP.Gateway.call_tool(
               w["salix_tenant_id"],
               w["default_group_id"],
               binding["binding_id"],
               "comma_local_search",
               %{"query" => "slack oauth reuse", "source" => "slack"}
             )

    refute_received {:slack_mcp_request, false}

    assert {:ok, [source]} = CommaWeb.RecommendationSources.discover(w)
    assert source["kind"] == "managed_oauth"

    assert {:ok, [^source]} =
             CommaWeb.RecommendationSources.discover(w, user["id"], "member", [old_source])

    assert {:ok, migrated} =
             Comma.Recommendations.reconcile_discovered_sources(profile.id, [source])

    assert [%{"kind" => "managed_oauth", "enabled" => false}] = migrated.sources
    assert {:ok, identity} = CommaWeb.RecommendationMemberIdentity.resolve(w, user["id"], source)
    assert identity["provider_user_id"] == "UCOMMALOCAL"
    assert identity["provider_workspace_id"] == "TCOMMALOCAL"

    assert {:ok, %{"sources" => [%{"state" => "ready", "kind" => "managed_oauth"}]}} =
             PluginConnections.personal_sources(user, %{}, w["id"], "slack")

    # A grant made before the plugin required search:read keeps working for
    # MCP, but only a reconnect can widen it for Routine.
    oauth =
      w["default_group_id"]
      |> Salix.Control.OAuthBindings.list()
      |> Enum.find(&(&1["provider"] == "slack"))

    {:ok, stored} = SalixStore.OAuth.get(oauth["connection_id"])
    older = Map.update!(stored, "scopes", &List.delete(&1, "search:read"))
    :ok = SalixStore.OAuth.put(oauth["connection_id"], older)

    assert {:ok, %{"sources" => [%{"state" => "needs_reauthorization"}]}} =
             PluginConnections.personal_sources(user, %{}, w["id"], "slack")

    # A grant the provider revoked also asks for a reconnect, not a first connect.
    :ok =
      SalixStore.OAuth.put(
        oauth["connection_id"],
        Map.put(stored, "status", "reauthorization_required")
      )

    assert {:ok, %{"sources" => [%{"state" => "needs_reauthorization"}]}} =
             PluginConnections.personal_sources(user, %{}, w["id"], "slack")

    :ok = SalixStore.OAuth.put(oauth["connection_id"], stored)

    assert {:ok, reconnect} =
             PluginConnections.reauthorize(user, %{}, w["id"], "slack", %{
               "connection_id" => "slack-managed"
             })

    SalixWeb.OAuthFlow.handle_callback("slack", %{
      "state" => provider_state(reconnect),
      "code" => "test"
    })

    assert {:ok, _} =
             PluginConnections.reauthorize(user, %{}, w["id"], "slack", %{
               "verify_only" => true,
               "authorization_state" => reconnect["authorization"]["state"]
             })

    assert {:ok, _} = PluginConnections.uninstall(user, %{}, w["id"], "slack")
    assert {:error, _} = Salix.Bindings.MCPCredentials.resolve(binding)
  end

  test "Notion resumes its second authorization and installs only after both callbacks", %{
    user: user,
    workspace: w
  } do
    assert {:ok, first} = PluginConnections.install(user, %{}, w["id"], "notion")
    assert first["authorization"]["authorizationUrl"] =~ "api.notion.com"

    SalixWeb.OAuthFlow.handle_callback("notion", %{
      "state" => provider_state(first),
      "code" => "test"
    })

    assert {:ok, second} = verify(user, w, "notion", first)
    refute second["plugin"]["installed"]
    assert second["authorization"]["authorizationUrl"] =~ "/mcp/authorize"
    assert {:ok, stale} = verify(user, w, "notion", first)
    assert stale["authorization"] == nil

    SalixStore.OAuth.AuthState.record_failure(provider_state(second), "cancelled")
    assert {:ok, cancelled} = verify(user, w, "notion", second)
    refute cancelled["plugin"]["installed"]
    assert [%{"provider" => "notion"}] = OAuthBindings.list(w["default_group_id"])

    assert {:ok, resumed} = PluginConnections.install(user, %{}, w["id"], "notion")
    assert resumed["authorization"]["authorizationUrl"] =~ "/mcp/authorize"

    Salix.Control.RemoteMCPOAuth.handle_callback(%{
      "state" => provider_state(resumed),
      "code" => "test"
    })

    assert {:ok, completed} = verify(user, w, "notion", resumed)
    assert completed["plugin"]["installed"]
    assert length(OAuthBindings.list(w["default_group_id"])) == 2

    assert {:ok, %{"sources" => notion_sources}} =
             PluginConnections.personal_sources(user, %{}, w["id"], "notion")

    assert Enum.map(notion_sources, &{&1["connectionId"], &1["kind"]}) == [
             {"notion-native", "native_mcp_oauth"},
             {"notion-managed", "managed_oauth"}
           ]

    [old_mcp] =
      OAuthBindings.list(w["default_group_id"])
      |> Enum.filter(&(&1["provider_kind"] == "remote_mcp"))

    assert {:ok, pending_mcp} =
             PluginConnections.reauthorize(user, %{}, w["id"], "notion", %{
               "connection_id" => "notion-native"
             })

    assert {:ok, :ok} =
             PluginConnections.cancel_operation(
               user,
               %{},
               w["id"],
               "notion",
               pending_mcp["authorization"]["state"]
             )

    Salix.Control.RemoteMCPOAuth.handle_callback(%{
      "state" => provider_state(pending_mcp),
      "code" => "test"
    })

    [after_cancel] =
      OAuthBindings.list(w["default_group_id"])
      |> Enum.filter(&(&1["provider_kind"] == "remote_mcp"))

    assert after_cancel["connection_id"] == old_mcp["connection_id"]

    assert {:ok, _} = PluginConnections.uninstall(user, %{}, w["id"], "notion")
    assert OAuthBindings.list(w["default_group_id"]) == []
  end

  test "Linear personal sources omit unused fallback MCP OAuth unless connected", %{
    user: user,
    workspace: w
  } do
    assert {:ok, install} = PluginConnections.install(user, %{}, w["id"], "linear")

    SalixWeb.OAuthFlow.handle_callback("linear", %{
      "state" => provider_state(install),
      "code" => "test"
    })

    assert {:ok, completed} = verify(user, w, "linear", install)
    assert completed["plugin"]["installed"]

    assert {:ok,
            %{
              "sources" => [
                %{"connectionId" => "linear-managed", "kind" => "managed_oauth"}
              ]
            }} = PluginConnections.personal_sources(user, %{}, w["id"], "linear")

    assert {:ok, native} =
             PluginConnections.reauthorize(user, %{}, w["id"], "linear", %{
               "connection_id" => "linear-native"
             })

    Salix.Control.RemoteMCPOAuth.handle_callback(%{
      "state" => provider_state(native),
      "code" => "test"
    })

    assert {:ok, %{"sources" => sources}} =
             PluginConnections.personal_sources(user, %{}, w["id"], "linear")

    assert Enum.map(sources, &{&1["connectionId"], &1["kind"]}) == [
             {"linear-native", "native_mcp_oauth"},
             {"linear-managed", "managed_oauth"}
           ]

    assert {:ok, _} = PluginConnections.uninstall(user, %{}, w["id"], "linear")
    assert OAuthBindings.list(w["default_group_id"]) == []
  end

  test "Stripe installs after its MCP OAuth callback and binds Stripe's hosted MCP", %{
    user: user,
    workspace: w
  } do
    assert {:ok, started} = PluginConnections.install(user, %{}, w["id"], "stripe")
    refute started["plugin"]["installed"]
    assert started["authorization"]["authorizationUrl"] =~ "/mcp/authorize"

    Salix.Control.RemoteMCPOAuth.handle_callback(%{
      "state" => provider_state(started),
      "code" => "test"
    })

    assert {:ok, completed} = verify(user, w, "stripe", started)
    assert completed["plugin"]["installed"]
    refute completed["plugin"]["toolGroups"]

    assert [binding] =
             SalixMCP.Store.list_group_bindings(w["salix_tenant_id"], w["default_group_id"])

    assert binding["alias"] == "stripe"
    assert binding["target_ref"] == "remote:stripe"

    assert {:ok, _} = PluginConnections.uninstall(user, %{}, w["id"], "stripe")
    assert OAuthBindings.list(w["default_group_id"]) == []
  end

  for {plugin_id, key, value, seen} <- [
        {"amap", "AMAP_MAPS_API_KEY", "amap-user-key", "amap-user-key"},
        {"luckin", "LUCKIN_MCP_TOKEN", "luckin-user-token", "Bearer luckin-user-token"},
        {"fastmail", "FASTMAIL_MCP_TOKEN", "fastmail-user-token", "Bearer fastmail-user-token"}
      ] do
    test "#{plugin_id} installs with the user's key and sends it only to its MCP", %{
      user: user,
      workspace: w
    } do
      SystemsRuntime.put_env(:comma_web, :cn_mcp_probe, SystemsRuntime.Proc.self())
      assert {:ok, prompt} = PluginConnections.install(user, %{}, w["id"], unquote(plugin_id))
      assert prompt["configuration"]["key"] == unquote(key)

      assert is_binary(prompt["configuration"]["label"]) and
               prompt["configuration"]["label"] != ""

      assert is_binary(prompt["configuration"]["helpUrl"]) and
               prompt["configuration"]["helpUrl"] != ""

      refute prompt["plugin"]["installed"]

      assert {:error, :plugin_credential_rejected} =
               PluginConnections.install(user, %{}, w["id"], unquote(plugin_id), %{
                 "config_values" => %{unquote(key) => "wrong-key"}
               })

      assert SalixMCP.Store.list_group_bindings(w["salix_tenant_id"], w["default_group_id"]) == []

      assert {:ok, plugins} = Comma.Plugins.list(user, %{}, w["id"])
      refute Enum.find(plugins, &(&1["id"] == unquote(plugin_id)))["installed"]

      assert {:ok, %{"connection" => %{"state" => "not_connected"}}} =
               PluginConnections.get(user, %{}, w["id"], unquote(plugin_id))

      assert {:ok, installed} =
               PluginConnections.install(user, %{}, w["id"], unquote(plugin_id), %{
                 "config_values" => %{unquote(key) => unquote(value)}
               })

      assert installed["plugin"]["installed"]
      assert_received {:cn_mcp_request, unquote(seen)}

      assert [binding] =
               SalixMCP.Store.list_group_bindings(w["salix_tenant_id"], w["default_group_id"])

      assert binding["alias"] == unquote(plugin_id)
      refute Jason.encode!([installed, binding]) =~ unquote(value)

      assert {:ok, %{"status" => "completed"}} =
               SalixMCP.Gateway.call_tool(
                 w["salix_tenant_id"],
                 w["default_group_id"],
                 binding["binding_id"],
                 "comma_local_search",
                 %{"query" => "coffee"}
               )

      assert {:ok, _} = PluginConnections.uninstall(user, %{}, w["id"], unquote(plugin_id))
      assert SalixMCP.Store.list_group_bindings(w["salix_tenant_id"], w["default_group_id"]) == []
    end
  end

  test "a key that connects but fails the service's own check is rejected, a rate limit is not",
       %{user: user, workspace: w} do
    install = fn key ->
      PluginConnections.install(user, %{}, w["id"], "baidu-maps", %{
        "config_values" => %{"BAIDU_MAP_API_KEY" => key}
      })
    end

    installed? = fn ->
      {:ok, plugins} = Comma.Plugins.list(user, %{}, w["id"])
      Enum.find(plugins, &(&1["id"] == "baidu-maps"))["installed"]
    end

    assert {:error, :plugin_credential_rejected} = install.("wrong-key")
    refute installed?.()

    assert {:ok, %{"connection" => %{"state" => "not_connected"}}} =
             PluginConnections.get(user, %{}, w["id"], "baidu-maps")

    assert {:error, :plugin_credential_rejected} = install.("baidu-http-401")
    refute installed?.()

    assert {:ok, %{"plugin" => %{"installed" => true}}} = install.("baidu-rate-limited")
    assert {:ok, _} = PluginConnections.uninstall(user, %{}, w["id"], "baidu-maps")

    assert {:ok, %{"plugin" => %{"installed" => true}}} = install.("baidu-user-key")
    assert installed?.()
  end

  test "Tencent Docs installs after its MCP OAuth callback", %{user: user, workspace: w} do
    assert {:ok, started} = PluginConnections.install(user, %{}, w["id"], "tencent-docs")
    refute started["plugin"]["installed"]
    assert started["authorization"]["authorizationUrl"] =~ "/mcp/authorize"

    Salix.Control.RemoteMCPOAuth.handle_callback(%{
      "state" => provider_state(started),
      "code" => "test"
    })

    assert {:ok, completed} = verify(user, w, "tencent-docs", started)
    assert completed["plugin"]["installed"]

    assert [binding] =
             SalixMCP.Store.list_group_bindings(w["salix_tenant_id"], w["default_group_id"])

    assert binding["target_ref"] == "remote:tencent-docs"
    assert {:ok, _} = PluginConnections.uninstall(user, %{}, w["id"], "tencent-docs")
    assert OAuthBindings.list(w["default_group_id"]) == []
  end

  test "PostHog installs after its MCP OAuth callback and binds PostHog's hosted MCP", %{
    user: user,
    workspace: w
  } do
    assert {:ok, started} = PluginConnections.install(user, %{}, w["id"], "posthog")
    refute started["plugin"]["installed"]
    assert started["authorization"]["authorizationUrl"] =~ "/mcp/authorize"

    Salix.Control.RemoteMCPOAuth.handle_callback(%{
      "state" => provider_state(started),
      "code" => "test"
    })

    assert {:ok, completed} = verify(user, w, "posthog", started)
    assert completed["plugin"]["installed"]
    assert completed["plugin"]["toolGroups"]

    assert [%{"provider_kind" => "remote_mcp"}] = OAuthBindings.list(w["default_group_id"])

    assert [binding] =
             SalixMCP.Store.list_group_bindings(w["salix_tenant_id"], w["default_group_id"])

    assert binding["alias"] == "posthog"
    assert binding["target_ref"] == "remote:posthog"

    assert {:ok, %{"groups" => groups}} =
             PluginConnections.tool_groups(user, %{}, w["id"], "posthog")

    # Every family PostHog's own installer offers is on, and only those.
    assert Enum.all?(groups, & &1["enabled"])
    all = Enum.map(groups, & &1["id"])
    assert "flags" in all
    refute "metrics" in all
    assert posthog_features(w, binding) == ["workspace" | all]

    assert {:ok, %{"groups" => groups}} =
             PluginConnections.set_tool_group(user, %{}, w["id"], "posthog", "flags", false)

    refute Enum.find(groups, &(&1["id"] == "flags"))["enabled"]
    assert posthog_features(w, binding) == ["workspace" | all -- ["flags"]]

    assert {:ok, %{"groups" => groups}} =
             PluginConnections.set_tool_group(user, %{}, w["id"], "posthog", "flags", true)

    # Every family on still names them, so families Comma does not offer stay off.
    assert Enum.all?(groups, & &1["enabled"])
    assert posthog_features(w, binding) == ["workspace" | all]

    assert {:error, :not_found} =
             PluginConnections.set_tool_group(user, %{}, w["id"], "posthog", "metrics", true)

    assert {:error, :not_found} =
             PluginConnections.set_tool_group(user, %{}, w["id"], "posthog", "workspace", false)

    assert {:ok, _} = PluginConnections.uninstall(user, %{}, w["id"], "posthog")
    assert OAuthBindings.list(w["default_group_id"]) == []
  end

  test "cancelled native reauthorization cannot replace the original binding after callback entry",
       %{
         user: user,
         workspace: w
       } do
    assert {:ok, install} = PluginConnections.install(user, %{}, w["id"], "github")

    SalixWeb.OAuthFlow.handle_callback("github", %{
      "state" => provider_state(install),
      "code" => "test"
    })

    assert {:ok, _} = verify(user, w, "github", install)
    [original] = OAuthBindings.list(w["default_group_id"])

    assert {:ok, pending} =
             PluginConnections.reauthorize(user, %{}, w["id"], "github", %{
               "connection_id" => "github-managed"
             })

    SystemsRuntime.put_env(:comma_web, :oauth_token_probe, SystemsRuntime.Proc.self())

    callback =
      SystemsRuntime.Task.async(fn ->
        SalixWeb.OAuthFlow.handle_callback("github", %{
          "state" => provider_state(pending),
          "code" => "test"
        })
      end)

    exchange =
      SystemsRuntime.Proc.receive do
        {:oauth_exchange, exchange} -> exchange
      end

    assert {:ok, :ok} =
             PluginConnections.cancel_operation(
               user,
               %{},
               w["id"],
               "github",
               pending["authorization"]["state"]
             )

    SystemsRuntime.Proc.send(exchange, :continue)
    assert {:page, 400, _} = SystemsRuntime.Task.await(callback, :infinity)
    [after_cancel] = OAuthBindings.list(w["default_group_id"])
    assert after_cancel["connection_id"] == original["connection_id"]
  end

  test "older native reauthorization callback cannot replace a newer authorization", %{
    user: user,
    workspace: w
  } do
    assert {:ok, install} = PluginConnections.install(user, %{}, w["id"], "github")

    SalixWeb.OAuthFlow.handle_callback("github", %{
      "state" => provider_state(install),
      "code" => "test"
    })

    assert {:ok, _} = verify(user, w, "github", install)

    assert {:ok, older} =
             PluginConnections.reauthorize(user, %{}, w["id"], "github", %{
               "connection_id" => "github-managed"
             })

    assert {:ok, newer} =
             PluginConnections.reauthorize(user, %{}, w["id"], "github", %{
               "connection_id" => "github-managed"
             })

    assert {:page, 200, _} =
             SalixWeb.OAuthFlow.handle_callback("github", %{
               "state" => provider_state(newer),
               "code" => "test"
             })

    [after_newer] = OAuthBindings.list(w["default_group_id"])

    assert {:page, 400, _} =
             SalixWeb.OAuthFlow.handle_callback("github", %{
               "state" => provider_state(older),
               "code" => "test"
             })

    [after_older] = OAuthBindings.list(w["default_group_id"])
    assert after_older["connection_id"] == after_newer["connection_id"]
  end

  defp provider_state(install),
    do:
      install["authorization"]["authorizationUrl"]
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()
      |> Map.fetch!("state")

  # The PostHog tool families the binding's MCP URL asks for.
  defp posthog_features(w, binding) do
    {:ok, binding, definition, _connection} =
      SalixMCP.Store.get_binding_with_definition(
        w["salix_tenant_id"],
        w["default_group_id"],
        binding["binding_id"]
      )

    # Without its target ref the entry is resolved as stored, not as this test reroutes it.
    [entry] = definition["server_metadata"]["remotes"]
    entry = Map.delete(entry, "target_ref")
    assert {:ok, %{"url" => url}} = SalixMCP.Config.resolve_entry(entry, binding)
    assert "https://mcp.posthog.com/mcp?" <> query = url
    query |> URI.decode_query() |> Map.fetch!("features") |> String.split(",", trim: true)
  end

  test "POST /plugins/:plugin_id/reauthorize maps precondition_failed to HTTP 412", %{
    user: user,
    workspace: w
  } do
    github = Enum.find(Salix.Control.Plugins.system_plugins(), &(&1["plugin_id"] == "github"))
    connection_id = hd(github["setup"]["connections"])["id"]

    assert {:ok, _} = Comma.Plugins.install(user, %{}, w["id"], "github")
    SystemsRuntime.put_env(:salix_web, :local_oauth_mock, false)
    {:ok, session} = Comma.Accounts.create_session(user["id"])

    conn =
      Plug.Test.conn(
        :post,
        "/v1/comma/workspaces/#{w["id"]}/plugins/github/reauthorize",
        Jason.encode!(%{"connection_id" => connection_id})
      )
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("x-comma-session-transport", "bearer")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> session["token"])
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert conn.status == 412
    assert %{"error" => error} = Jason.decode!(conn.resp_body)
    assert is_binary(error) and error != ""
  end

  defp verify(user, w, plugin, install),
    do:
      PluginConnections.install(user, %{}, w["id"], plugin, %{
        "verify_only" => true,
        "authorization_state" => install["authorization"]["state"]
      })

  defp await_binding_status(w, status) do
    list = fn ->
      SalixMCP.Store.list_group_bindings(w["salix_tenant_id"], w["default_group_id"])
    end

    assert eventually(
             fn -> match?([%{"connection" => %{"status" => ^status}}], list.()) end,
             3000
           )

    [binding] = list.()
    binding
  end

  defp eventually(predicate, remaining \\ 3000),
    do: do_eventually(predicate, max(remaining, 0) * 10, 4, 1)

  defp do_eventually(predicate, remaining_ms, yields_left, sleep_ms) do
    cond do
      predicate.() ->
        true

      yields_left > 0 ->
        :erlang.yield()
        do_eventually(predicate, remaining_ms, yields_left - 1, sleep_ms)

      remaining_ms > 0 ->
        step = min(sleep_ms, remaining_ms)
        SystemsRuntime.Proc.sleep(step)
        do_eventually(predicate, remaining_ms - step, 0, min(sleep_ms * 2, 10))

      true ->
        false
    end
  end
end
