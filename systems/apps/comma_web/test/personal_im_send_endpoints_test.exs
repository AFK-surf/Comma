defmodule CommaWeb.PersonalIMSendEndpointsTest do
  use Comma.DataCase, async: false

  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Comma.{Accounts, Repo}
  alias Salix.Control.OAuthBindings
  alias SalixAgent.Tools.PersonalIMSend
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.Ids
  alias SalixStore.OAuth.LarkSuite.ScopeCatalog

  defmodule FakeOpenApi do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> %{requests: [], routes: %{}} end, name: __MODULE__)

    def route(method, path, body),
      do: Agent.update(__MODULE__, &put_in(&1, [:routes, {method, path}], body))

    def requests, do: Agent.get(__MODULE__, &Enum.reverse(&1.requests))
    def reset, do: Agent.update(__MODULE__, fn _ -> %{requests: [], routes: %{}} end)

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn, length: 1_000_000)

      parsed_body =
        cond do
          raw == "" ->
            nil

          match?({:ok, _}, Jason.decode(raw)) ->
            Jason.decode!(raw)

          String.starts_with?(raw, "--") ->
            raw

          true ->
            URI.decode_query(raw)
        end

      Agent.update(__MODULE__, fn state ->
        req = %{
          method: conn.method,
          path: conn.request_path,
          query: URI.decode_query(conn.query_string),
          body: parsed_body,
          authorization: conn |> get_req_header("authorization") |> List.first()
        }

        %{state | requests: [req | state.requests]}
      end)

      body =
        Agent.get(__MODULE__, fn state ->
          Map.get(
            state.routes,
            {conn.method, conn.request_path},
            %{
              "code" => 0,
              "data" => %{"message_id" => "om_e2e_1", "chat_id" => "oc_e2e_1"}
            }
          )
        end)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(body))
    end
  end

  defmodule FakeCftBridge do
    def member_im_policy(org_id) do
      case :persistent_term.get({__MODULE__, :policies}, %{}) |> Map.get(org_id) do
        nil ->
          {:ok, %{require_directory_email_match: false, personal_im_attribution_suffix: false}}

        {:error, _} = err ->
          err

        policy ->
          {:ok, policy}
      end
    end
  end

  setup do
    start_supervised!(FakeOpenApi)
    FakeOpenApi.reset()

    port =
      BanditServer.start!(fn port ->
        {Bandit, plug: FakeOpenApi, port: port, startup_log: false}
      end)

    base_url = "http://127.0.0.1:#{port}"

    prev_feishu = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    prev_lark = SystemsRuntime.get_env(:salix_im, :lark_api_base_url)
    prev_slack = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)
    prev_port = SystemsRuntime.get_env(:salix_agent, :personal_im_send_mod)
    prev_enabled = SystemsRuntime.get_env(:salix_agent, :personal_im_send_enabled)

    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, base_url <> "/open-apis")
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, base_url <> "/open-apis")
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, base_url <> "/api")
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeCftBridge)
    SystemsRuntime.put_env(:salix_agent, :personal_im_send_mod, CommaWeb.PersonalIMSendAdapter)
    SystemsRuntime.put_env(:salix_agent, :personal_im_send_enabled, true)
    :persistent_term.put({FakeCftBridge, :policies}, %{})

    on_exit(fn ->
      :persistent_term.erase({FakeCftBridge, :policies})

      if prev_feishu,
        do: SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, prev_feishu),
        else: SystemsRuntime.delete_env(:salix_im, :feishu_api_base_url)

      if prev_lark,
        do: SystemsRuntime.put_env(:salix_im, :lark_api_base_url, prev_lark),
        else: SystemsRuntime.delete_env(:salix_im, :lark_api_base_url)

      if prev_slack,
        do: SystemsRuntime.put_env(:salix_im, :slack_api_base_url, prev_slack),
        else: SystemsRuntime.delete_env(:salix_im, :slack_api_base_url)

      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)

      if prev_port,
        do: SystemsRuntime.put_env(:salix_agent, :personal_im_send_mod, prev_port),
        else: SystemsRuntime.delete_env(:salix_agent, :personal_im_send_mod)

      if is_nil(prev_enabled),
        do: SystemsRuntime.delete_env(:salix_agent, :personal_im_send_enabled),
        else: SystemsRuntime.put_env(:salix_agent, :personal_im_send_enabled, prev_enabled)
    end)

    :ok
  end

  defp unique(prefix),
    do: "#{prefix}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

  defp setup_owner_workspace!(provider, opts \\ []) do
    kind = Keyword.get(opts, :kind, "team")

    org_id =
      if kind == "team" do
        Keyword.get_lazy(opts, :org_id, fn -> unique("org") end)
      else
        Keyword.get(opts, :org_id)
      end

    verification_method = Keyword.get(opts, :verification_method, "device_directory_email")

    {:ok, user} = Accounts.create_user(%{"email" => "#{unique("lin")}@example.com"})
    {:ok, session} = Accounts.create_session(user["id"])

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "role" => "router"
      })

    {:ok, group} =
      Salix.Control.Groups.update(group_id, %{"router_agent_id" => router["agent_id"]})

    {:ok, router_conv_id} = SalixIM.ConversationIds.group_router(group)

    session_id = Ids.new_session_id()
    ws_id = unique("ws")

    {:ok, ws} =
      %Workspace{}
      |> Workspace.changeset(%{
        id: ws_id,
        owner_user_id: user["id"],
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        group_generation: "gen1",
        salix_router_agent_id: router["agent_id"],
        billing_owner_id: user["id"],
        kind: kind,
        org_id: org_id,
        name: "Lin Workspace",
        status: "active"
      })
      |> Repo.insert()

    {:ok, _m} =
      %WorkspaceMembership{}
      |> WorkspaceMembership.changeset(%{
        workspace_id: ws.id,
        user_id: user["id"],
        role: "owner",
        status: "active"
      })
      |> Repo.insert()

    {:ok, conv} =
      SalixIM.ConversationServer.create_group_conversation_with_id(group_id, router_conv_id, %{
        "kind" => "user_chat",
        "title" => "Home"
      })

    conv_id = conv["conversation_id"]
    router_id = router["agent_id"]

    owner_principal = "comma_user|" <> user["id"]
    {:ok, im_speak_scopes} = ScopeCatalog.capability_scopes("im_speak")
    conn_id = "conn-" <> unique("m")

    :ok =
      SalixStore.OAuth.put(conn_id, %{
        "connection_id" => conn_id,
        "tenant" => tenant_id,
        "provider" => provider,
        "owner" => owner_principal,
        "comma_member" => %{"user_id" => user["id"], "workspace_id" => ws.id},
        "app_source" => %{"kind" => "tenant_oauth_app"},
        "access_token" => "u-token-#{provider}",
        "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
        "provider_account_id" => "ou_lin_#{provider}",
        "provider_account_name" => "Lin",
        "verification_method" => verification_method,
        "scopes" => ScopeCatalog.member_baseline_scopes() ++ im_speak_scopes,
        "status" => "active"
      })

    {:ok, _b, _prev} =
      OAuthBindings.put(tenant_id, group_id, provider, "#{provider}-member", conn_id)

    origin = %{
      "provider" => "internal",
      "source_actor_type" => "user",
      "conversation_kind" => "user_chat",
      "conversation_id" => conv_id,
      "source_message_id" => "msg_1",
      "owner_comma_interaction_v1" => true,
      "principal_ref" => %{"namespace" => "comma_user", "subject_id" => user["id"]}
    }

    ctx = %{
      agent_id: router_id,
      session_id: session_id,
      role: "router",
      tool_call_id: "tc_" <> unique("call"),
      acting: {:person, origin, nil},
      trusted_origins: [origin]
    }

    %{
      user: user,
      session: session,
      ws: ws,
      tenant_id: tenant_id,
      group_id: group_id,
      conv_id: conv_id,
      ctx: ctx
    }
  end

  for provider <- ["feishu", "lark"] do
    test "#{provider}: sends directly with full text, bearer token, and no confirmation card" do
      provider = unquote(provider)
      env = setup_owner_workspace!(provider)

      long_text = String.duplicate("A", 350)

      content =
        PersonalIMSend.send_message(
          %{
            "provider" => provider,
            "target_type" => "chat_id",
            "target_id" => "oc_e2e_1",
            "text" => long_text
          },
          env.ctx
        )

      decoded = Jason.decode!(content)
      assert decoded["status"] == "sent"
      assert decoded["approval_mode"] == "direct"
      assert decoded["message_id"] == "om_e2e_1"
      assert decoded["attribution_applied"] == false
      refute Map.has_key?(decoded, "content_sha256")

      assert [api_req] = Enum.filter(FakeOpenApi.requests(), &(&1.method == "POST"))
      assert api_req.path == "/open-apis/im/v1/messages"
      assert api_req.authorization == "Bearer u-token-#{provider}"
      assert Jason.decode!(api_req.body["content"])["text"] == long_text
    end

    test "#{provider}: sends a workspace image as the owner" do
      provider = unquote(provider)
      env = setup_owner_workspace!(provider)

      {:ok, _} =
        SalixIM.Ports.AgentWorkspace.write(env.ctx.agent_id, "/chart.png", "png-bytes")

      FakeOpenApi.route("POST", "/open-apis/im/v1/images", %{
        "code" => 0,
        "data" => %{"image_key" => "img_1"}
      })

      args = %{
        "provider" => provider,
        "target_type" => "chat_id",
        "target_id" => "oc_e2e_1",
        "image_path" => "/chart.png"
      }

      assert %{"status" => "sent", "message_id" => "om_e2e_1"} =
               args |> PersonalIMSend.send_message(env.ctx) |> Jason.decode!()

      assert [upload, sent] = Enum.filter(FakeOpenApi.requests(), &(&1.method == "POST"))
      assert upload.path == "/open-apis/im/v1/images"
      assert upload.body =~ "png-bytes"
      assert upload.authorization == "Bearer u-token-#{provider}"
      assert sent.authorization == "Bearer u-token-#{provider}"
      assert Jason.decode!(sent.body["content"]) == %{"image_key" => "img_1"}

      FakeOpenApi.reset()

      assert {:tool_failure, _, "invalid_image", "user_reportable", _, []} =
               PersonalIMSend.send_message(%{args | "image_path" => "/missing.png"}, env.ctx)

      refute Enum.any?(FakeOpenApi.requests(), &(&1.method == "POST"))
    end

    test "#{provider}: joins a public group as the owner, unless the organization disables im_speak" do
      provider = unquote(provider)
      org_id = unique("org")
      env = setup_owner_workspace!(provider, org_id: org_id)
      args = %{"provider" => provider, "chat_id" => "oc_public"}

      assert %{"status" => "joined", "chat_id" => "oc_public"} =
               args |> PersonalIMSend.join_chat(env.ctx) |> Jason.decode!()

      assert [joined] = Enum.filter(FakeOpenApi.requests(), &(&1.method == "PATCH"))
      assert joined.path == "/open-apis/im/v1/chats/oc_public/members/me_join"
      assert joined.authorization == "Bearer u-token-#{provider}"

      FakeOpenApi.reset()

      :persistent_term.put({FakeCftBridge, :policies}, %{
        org_id => %{
          require_directory_email_match: false,
          personal_im_attribution_suffix: false,
          disabled_personal_im_capabilities: ["im_speak"]
        }
      })

      assert {:tool_failure, _, "capability_disabled_by_org_policy", "user_reportable", _, []} =
               PersonalIMSend.join_chat(args, env.ctx)

      refute Enum.any?(FakeOpenApi.requests(), &(&1.method == "PATCH"))
    end

    test "#{provider}: reply_to_message_id rejects non-chat_id targets" do
      provider = unquote(provider)
      env = setup_owner_workspace!(provider)

      assert {:tool_failure, _, _code, "user_reportable", _, []} =
               PersonalIMSend.send_message(
                 %{
                   "provider" => provider,
                   "target_type" => "open_id",
                   "target_id" => "ou_peer_1",
                   "reply_to_message_id" => "om_123",
                   "text" => "reply attempt"
                 },
                 env.ctx
               )

      refute Enum.any?(FakeOpenApi.requests(), &(&1.method == "POST"))
    end
  end

  test "4A require_directory_email_match and org policy RPC errors fail closed at send time" do
    org_id = SystemsRuntime.Proc.uuid()

    env =
      setup_owner_workspace!("feishu",
        kind: "team",
        org_id: org_id,
        verification_method: "browser_oauth"
      )

    # Org enables require_directory_email_match: browser_oauth connection must be refused.
    :persistent_term.put({FakeCftBridge, :policies}, %{
      org_id => %{require_directory_email_match: true, personal_im_attribution_suffix: false}
    })

    assert {:tool_failure, _, "directory_email_verification_required", _, _, []} =
             PersonalIMSend.send_message(
               %{
                 "provider" => "feishu",
                 "target_type" => "open_id",
                 "target_id" => "ou_1",
                 "text" => "hi"
               },
               env.ctx
             )

    # Org policy RPC failure must fail closed with org_policy_unavailable for both
    # real :bft_subsystem_unavailable (Erpc failure) and :timeout.
    for err <- [{:error, :bft_subsystem_unavailable}, {:error, :timeout}] do
      :persistent_term.put({FakeCftBridge, :policies}, %{org_id => err})

      assert {:tool_failure, _, "org_policy_unavailable", _, _, []} =
               PersonalIMSend.send_message(
                 %{
                   "provider" => "feishu",
                   "target_type" => "open_id",
                   "target_id" => "ou_1",
                   "text" => "hi"
                 },
                 env.ctx
               )
    end
  end

  test "PluginConnections fails closed on require_directory_email_match=true and on org policy RPC error" do
    org_id = SystemsRuntime.Proc.uuid()
    {:ok, user} = Accounts.create_user(%{"email" => "#{unique("phoneonly")}@example.com"})
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    for provider <- ~w(feishu lark) do
      {:ok, _} =
        Salix.Control.OAuthApps.put(tenant_id, provider, %{
          "client_id" => "cli_strict_#{provider}",
          "client_secret" => "sec_strict_#{provider}"
        })
    end

    workspace = %{
      "id" => unique("ws_team"),
      "kind" => "team",
      "org_id" => org_id,
      "org_salix_tenant_id" => tenant_id,
      "name" => "Strict Org Workspace",
      "owner_user_id" => user["id"],
      "salix_tenant_id" => tenant_id,
      "default_group_id" => group_id
    }

    :persistent_term.put({FakeCftBridge, :policies}, %{
      org_id => %{require_directory_email_match: true, personal_im_attribution_suffix: false}
    })

    for provider <- ~w(feishu lark) do
      assert {:ok,
              %{
                "registration" => %{
                  "state" => "failed",
                  "error" => "directory_email_match_required"
                }
              }} =
               CommaWeb.PluginConnections.member_sign_in(
                 user,
                 workspace,
                 provider,
                 %{"id" => provider},
                 again: true
               )
    end

    # RPC failure (both real :bft_subsystem_unavailable and :timeout) fails closed.
    for err <- [{:error, :bft_subsystem_unavailable}, {:error, :timeout}] do
      :persistent_term.put({FakeCftBridge, :policies}, %{org_id => err})

      for provider <- ~w(feishu lark) do
        assert {:ok,
                %{
                  "registration" => %{
                    "state" => "failed",
                    "error" => "directory_policy_unavailable"
                  }
                }} =
                 CommaWeb.PluginConnections.member_sign_in(
                   user,
                   workspace,
                   provider,
                   %{"id" => provider},
                   again: true
                 )
      end
    end
  end

  describe "Phase 3C: Slack personal_im.send_message end-to-end symmetry" do
    defp setup_slack_owner_workspace!(opts) do
      kind = Keyword.get(opts, :kind, "team")

      org_id =
        if kind == "team" do
          Keyword.get_lazy(opts, :org_id, fn -> unique("org") end)
        else
          Keyword.get(opts, :org_id)
        end

      alias_name = Keyword.get(opts, :alias, "slack")
      scopes = Keyword.get(opts, :scopes, ["channels:read", "chat:write", "users:read"])
      comma_member_opt = Keyword.get(opts, :comma_member, false)
      has_owner_opt? = Keyword.has_key?(opts, :owner)
      owner_opt = Keyword.get(opts, :owner)

      {:ok, user} = Accounts.create_user(%{"email" => "#{unique("lin")}@example.com"})
      {:ok, session} = Accounts.create_session(user["id"])

      tenant_id = SalixAgent.TestSupport.new_tenant_id()
      group_id = Ids.new_group_id(tenant_id)

      router =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
          "role" => "router"
        })

      {:ok, group} =
        Salix.Control.Groups.update(group_id, %{"router_agent_id" => router["agent_id"]})

      {:ok, router_conv_id} = SalixIM.ConversationIds.group_router(group)

      session_id = Ids.new_session_id()
      ws_id = unique("ws")

      {:ok, ws} =
        %Workspace{}
        |> Workspace.changeset(%{
          id: ws_id,
          owner_user_id: user["id"],
          salix_tenant_id: tenant_id,
          salix_group_id: group_id,
          group_generation: "gen1",
          salix_router_agent_id: router["agent_id"],
          billing_owner_id: user["id"],
          kind: kind,
          org_id: org_id,
          name: "Lin Slack Workspace",
          status: "active"
        })
        |> Repo.insert()

      {:ok, _m} =
        %WorkspaceMembership{}
        |> WorkspaceMembership.changeset(%{
          workspace_id: ws.id,
          user_id: user["id"],
          role: "owner",
          status: "active"
        })
        |> Repo.insert()

      {:ok, conv} =
        SalixIM.ConversationServer.create_group_conversation_with_id(group_id, router_conv_id, %{
          "kind" => "user_chat",
          "title" => "Home"
        })

      conv_id = conv["conversation_id"]
      owner_principal = "comma_user|" <> user["id"]
      conn_id = "conn-" <> unique("slack")

      owner_value = if has_owner_opt?, do: owner_opt, else: owner_principal

      record =
        %{
          "connection_id" => conn_id,
          "tenant" => tenant_id,
          "provider" => "slack",
          "owner" => owner_value,
          "access_token" => "xoxp-lin-personal-token",
          "slack_user_token" => "xoxp-lin-personal-token",
          "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
          "provider_account_id" => "U0TEST123",
          "provider_account_name" => "Lin",
          "scopes" => scopes,
          "status" => "active"
        }
        |> then(fn r ->
          case comma_member_opt do
            true ->
              Map.put(r, "comma_member", %{"user_id" => user["id"], "workspace_id" => ws.id})

            %{} = member ->
              Map.put(r, "comma_member", member)

            _ ->
              r
          end
        end)

      :ok = SalixStore.OAuth.put(conn_id, record)
      {:ok, _b, _prev} = OAuthBindings.put(tenant_id, group_id, "slack", alias_name, conn_id)

      origin = %{
        "provider" => "internal",
        "source_actor_type" => "user",
        "conversation_kind" => "user_chat",
        "conversation_id" => conv_id,
        "source_message_id" => "msg_1",
        "owner_comma_interaction_v1" => true,
        "principal_ref" => %{"namespace" => "comma_user", "subject_id" => user["id"]}
      }

      ctx = %{
        agent_id: router["agent_id"],
        session_id: session_id,
        role: "router",
        tool_call_id: "tc_" <> unique("call"),
        acting: {:person, origin, nil},
        trusted_origins: [origin]
      }

      %{
        user: user,
        session: session,
        ws: ws,
        tenant_id: tenant_id,
        group_id: group_id,
        conv_id: conv_id,
        ctx: ctx
      }
    end

    test "Slack direct channel send, thread reply, DM open, and org attribution suffix" do
      org_id = unique("org")
      env = setup_slack_owner_workspace!(kind: "team", org_id: org_id, alias: "slack")

      assert PersonalIMSend.disclosed?(%{
               role: "router",
               tenant_id: env.tenant_id,
               group_id: env.group_id
             })

      # Org enforces attribution suffix
      :persistent_term.put({FakeCftBridge, :policies}, %{
        org_id => %{require_directory_email_match: false, personal_im_attribution_suffix: true}
      })

      FakeOpenApi.route("POST", "/api/chat.postMessage", %{
        "ok" => true,
        "channel" => "C0TEST123",
        "ts" => "1734160000.000200"
      })

      raw_json =
        PersonalIMSend.send_message(
          %{
            "provider" => "slack",
            "target_type" => "chat_id",
            "target_id" => "C0TEST123",
            "reply_to_message_id" => "1734160000.000100",
            "reply_in_thread" => true,
            "text" => "Deploying Wave 4 now."
          },
          env.ctx
        )

      resp = Jason.decode!(raw_json)
      assert resp["status"] == "sent"
      assert resp["approval_mode"] == "direct"
      assert resp["provider"] == "slack"
      assert resp["message_id"] == "1734160000.000200"
      assert resp["attribution_applied"] == true
      refute Map.has_key?(resp, "content_sha256")

      post_req =
        FakeOpenApi.requests()
        |> Enum.find(&(&1.path == "/api/chat.postMessage"))

      assert post_req.authorization == "Bearer xoxp-lin-personal-token"
      assert post_req.body["channel"] == "C0TEST123"
      assert post_req.body["thread_ts"] == "1734160000.000100"
      assert post_req.body["text"] == "Deploying Wave 4 now.\n\nSent via Comma"

      {:ok, _} = Accounts.update_user(env.user["id"], %{"locale" => "zh-CN"})

      # DM send via open_id opens channel with conversations.open
      FakeOpenApi.route("POST", "/api/conversations.open", %{
        "ok" => true,
        "channel" => %{"id" => "D0DM999"}
      })

      FakeOpenApi.route("POST", "/api/chat.postMessage", %{
        "ok" => true,
        "channel" => "D0DM999",
        "ts" => "1734160000.000300"
      })

      raw_dm =
        PersonalIMSend.send_message(
          %{
            "provider" => "slack",
            "target_type" => "open_id",
            "target_id" => "U0PEER999",
            "text" => "Quick ping"
          },
          Map.put(env.ctx, :tool_call_id, "tc_" <> unique("call"))
        )

      dm = Jason.decode!(raw_dm)
      assert dm["status"] == "sent"
      assert dm["approval_mode"] == "direct"
      assert dm["message_id"] == "1734160000.000300"

      assert Enum.any?(FakeOpenApi.requests(), fn r ->
               r.path == "/api/chat.postMessage" and r.body["text"] == "Quick ping\n\n经 Comma 发送"
             end)

      assert Enum.any?(FakeOpenApi.requests(), fn r ->
               r.path == "/api/conversations.open" and r.body["users"] == "U0PEER999"
             end)
    end

    test "Slack Team Workspace ignores Feishu/Lark 4A directory email match, but fails closed when org disables im_speak" do
      org_id = unique("org")
      env = setup_slack_owner_workspace!(kind: "team", org_id: org_id, alias: "slack-member")

      # Org enforces require_directory_email_match (Feishu/Lark only) -> Slack still allowed
      :persistent_term.put({FakeCftBridge, :policies}, %{
        org_id => %{
          require_directory_email_match: true,
          personal_im_attribution_suffix: true,
          disabled_personal_im_capabilities: []
        }
      })

      FakeOpenApi.route("POST", "/api/chat.postMessage", %{
        "ok" => true,
        "channel" => "C0TEAM1",
        "ts" => "1734160000.000250"
      })

      raw_json =
        PersonalIMSend.send_message(
          %{
            "provider" => "slack",
            "target_type" => "chat_id",
            "target_id" => "C0TEAM1",
            "text" => "Team Slack check"
          },
          env.ctx
        )

      decoded = Jason.decode!(raw_json)
      assert decoded["status"] == "sent"
      assert decoded["approval_mode"] == "direct"
      assert decoded["attribution_applied"] == true

      # Org disables im_speak -> Slack personal_im.send_message fails closed
      :persistent_term.put({FakeCftBridge, :policies}, %{
        org_id => %{
          require_directory_email_match: false,
          personal_im_attribution_suffix: false,
          disabled_personal_im_capabilities: ["im_speak"]
        }
      })

      refute PersonalIMSend.disclosed?(%{
               role: "router",
               tenant_id: env.tenant_id,
               group_id: env.group_id
             })

      assert {:tool_failure, _body, "capability_disabled_by_org_policy", "user_reportable", _msg,
              []} =
               PersonalIMSend.send_message(
                 %{
                   "provider" => "slack",
                   "target_type" => "chat_id",
                   "target_id" => "C0TEAM1",
                   "text" => "Should be blocked"
                 },
                 Map.put(env.ctx, :tool_call_id, "tc_" <> unique("call"))
               )
    end

    test "Slack account with only non-chat write scopes (reactions:write) is rejected by prepare_send with missing_im_speak_scope" do
      env =
        setup_slack_owner_workspace!(
          alias: "slack",
          scopes: ["channels:read", "reactions:write"]
        )

      assert {:tool_failure, _body, "missing_im_speak_scope", "user_reportable", msg, []} =
               PersonalIMSend.send_message(
                 %{
                   "provider" => "slack",
                   "target_type" => "chat_id",
                   "target_id" => "C0TEST123",
                   "text" => "Missing chat:write"
                 },
                 env.ctx
               )

      assert msg =~ "chat:write"
      assert msg =~ ~s(alias: "slack")
    end

    test "Plugins-UI Slack managed_oauth connection (owner: nil, comma_member set) discloses and sends directly end-to-end" do
      env = setup_slack_owner_workspace!(alias: "slack", owner: nil, comma_member: true)

      assert PersonalIMSend.disclosed?(%{
               role: "router",
               tenant_id: env.tenant_id,
               group_id: env.group_id
             })

      FakeOpenApi.route("POST", "/api/chat.postMessage", %{
        "ok" => true,
        "channel" => "C0STILL1",
        "ts" => "1734160100.000200"
      })

      raw_json =
        PersonalIMSend.send_message(
          %{
            "provider" => "slack",
            "target_type" => "chat_id",
            "target_id" => "C0STILL1",
            "reply_to_message_id" => "1734160100.000100",
            "reply_in_thread" => true,
            "text" => "Use comma style."
          },
          env.ctx
        )

      resp = Jason.decode!(raw_json)
      assert resp["status"] == "sent"
      assert resp["approval_mode"] == "direct"
      assert resp["message_id"] == "1734160100.000200"

      post_req =
        FakeOpenApi.requests()
        |> Enum.find(&(&1.path == "/api/chat.postMessage"))

      assert post_req.authorization == "Bearer xoxp-lin-personal-token"
      assert post_req.body["channel"] == "C0STILL1"
      assert post_req.body["thread_ts"] == "1734160100.000100"
      assert post_req.body["text"] == "Use comma style."
    end

    test "Slack connections without owner fail closed unless comma_member matches the sole-owner Workspace (and conflicting owner fails)" do
      # 1. Shared / unowned Slack connection (owner: nil, comma_member: nil)
      unowned = setup_slack_owner_workspace!(alias: "slack", owner: nil, comma_member: false)

      refute PersonalIMSend.disclosed?(%{
               role: "router",
               tenant_id: unowned.tenant_id,
               group_id: unowned.group_id
             })

      assert {:tool_failure, _body, "member_account_not_connected", "user_reportable", _msg, []} =
               PersonalIMSend.send_message(
                 %{
                   "provider" => "slack",
                   "target_type" => "chat_id",
                   "target_id" => "C0STILL1",
                   "text" => "Should fail"
                 },
                 unowned.ctx
               )

      # 2. Wrong workspace in comma_member
      wrong_ws =
        setup_slack_owner_workspace!(
          alias: "slack",
          owner: nil,
          comma_member: %{"user_id" => "usr_someone_else", "workspace_id" => "ws_other"}
        )

      refute PersonalIMSend.disclosed?(%{
               role: "router",
               tenant_id: wrong_ws.tenant_id,
               group_id: wrong_ws.group_id
             })

      # 3. Conflicting explicit owner even when comma_member matches
      conflicting =
        setup_slack_owner_workspace!(
          alias: "slack",
          owner: "comma_user|usr_other_owner",
          comma_member: true
        )

      refute PersonalIMSend.disclosed?(%{
               role: "router",
               tenant_id: conflicting.tenant_id,
               group_id: conflicting.group_id
             })

      # 4. Multi-member Workspace fails closed even with matching comma_member
      shared_ws = setup_slack_owner_workspace!(alias: "slack", owner: nil, comma_member: true)
      {:ok, colleague} = Accounts.create_user(%{"email" => "#{unique("alex")}@example.com"})

      {:ok, _} =
        %WorkspaceMembership{}
        |> WorkspaceMembership.changeset(%{
          workspace_id: shared_ws.ws.id,
          user_id: colleague["id"],
          role: "member",
          status: "active"
        })
        |> Repo.insert()

      refute PersonalIMSend.disclosed?(%{
               role: "router",
               tenant_id: shared_ws.tenant_id,
               group_id: shared_ws.group_id
             })
    end
  end

  describe "PR 5 Level 2 verification and fencing" do
    test "rejects inactive/suspended workspace in prepare_send" do
      env = setup_slack_owner_workspace!(alias: "slack")

      {:ok, _} =
        env.ws
        |> Ecto.Changeset.change(status: "suspended")
        |> Repo.update()

      assert {:tool_failure, _body, "workspace_inactive", "user_reportable", _msg, []} =
               PersonalIMSend.send_message(
                 %{
                   "provider" => "slack",
                   "target_type" => "chat_id",
                   "target_id" => "C0OPS1",
                   "text" => "Should not send from suspended workspace"
                 },
                 env.ctx
               )
    end
  end

  describe "personal sole-owner Workspace (standard)" do
    test "direct send across channels, blocks enforced, settings hidden, pending settled" do
      env = setup_owner_workspace!("feishu", kind: "standard")
      slack_env = setup_slack_owner_workspace!(kind: "standard", alias: "slack")
      lark_env = setup_owner_workspace!("lark", kind: "standard")

      # Seed legacy attribution_suffix_enabled: true on personal workspace; must be ignored.
      {:ok, _} =
        env.ws
        |> Ecto.Changeset.change(
          personal_im_settings: %{
            "attribution_suffix_enabled" => true,
            "attribution_locale" => "en",
            "trusted_targets" => []
          }
        )
        |> Repo.update()

      FakeOpenApi.route("GET", "/open-apis/im/v1/chats/oc_pers_1", %{
        "code" => 0,
        "data" => %{
          "chat_id" => "oc_pers_1",
          "name" => "Personal Room",
          "chat_status" => "normal"
        }
      })

      FakeOpenApi.route("POST", "/api/conversations.info", %{
        "ok" => true,
        "channel" => %{"id" => "C0PERS1", "name" => "personal-ops", "is_archived" => false}
      })

      FakeOpenApi.route("POST", "/api/chat.postMessage", %{
        "ok" => true,
        "channel" => "C0PERS1",
        "ts" => "1734169000.000100"
      })

      # 1. prepare_send returns allowlisted: true, attribution_applied: false, attribution_text: nil
      assert {:ok, prepared} =
               CommaWeb.PersonalIMSendAdapter.prepare_send(
                 env.tenant_id,
                 env.group_id,
                 "comma_user|" <> env.user["id"],
                 %{
                   "provider" => "feishu",
                   "target_type" => "chat_id",
                   "target_id" => "oc_pers_1",
                   "text" => "No card, no suffix"
                 }
               )

      assert prepared["attribution_applied"] == false
      assert is_nil(prepared["attribution_text"])

      # Helper to create real agent_task records
      prev_contracts = SystemsRuntime.get_env(:salix_im, :protected_source_ref_contracts)

      on_exit(fn ->
        if is_nil(prev_contracts),
          do: SystemsRuntime.delete_env(:salix_im, :protected_source_ref_contracts),
          else: SystemsRuntime.put_env(:salix_im, :protected_source_ref_contracts, prev_contracts)
      end)

      create_task! = fn group_id, attrs ->
        SystemsRuntime.put_env(:salix_im, :protected_source_ref_contracts, [])

        {:ok, conv} =
          SalixIM.ConversationServer.create_group_conversation(
            group_id,
            Map.merge(%{"kind" => "agent_task", "title" => "Task"}, attrs)
          )

        if is_nil(prev_contracts),
          do: SystemsRuntime.delete_env(:salix_im, :protected_source_ref_contracts),
          else: SystemsRuntime.put_env(:salix_im, :protected_source_ref_contracts, prev_contracts)

        conv["conversation_id"]
      end

      # 2. Direct send across Feishu, Lark, and Slack from App, WeChat, TG, schedule, loop, station, and WeChat-spawned Worker
      for {provider, target_env, target_id} <- [
            {"feishu", env, "oc_pers_1"},
            {"lark", lark_env, "oc_pers_1"},
            {"slack", slack_env, "C0PERS1"}
          ] do
        owner_principal = "comma_user|" <> target_env.user["id"]
        sched_origin = SalixAgent.Principal.schedule_origin("sched_#{provider}", owner_principal)
        loop_origin = SalixAgent.Principal.loop_origin("loop_#{provider}", owner_principal)

        station_origin =
          SalixAgent.Principal.station_origin("dev_1", {:comma_user, target_env.user["id"]})

        wx_connect_id = "imc1_wx_#{provider}"
        tg_connect_id = "imc1_tg_#{provider}"

        {:ok, _} =
          SalixStore.CasRecord.create(
            SalixStore.Keys.ctl_im_connect(target_env.group_id, wx_connect_id),
            %{
              "tenant_id" => target_env.tenant_id,
              "group_id" => target_env.group_id,
              "connect_id" => wx_connect_id,
              "provider" => "wechat",
              "managed_by" => "comma_product",
              "owner_user_id" => target_env.user["id"],
              "wechat_id" => "wx_owner",
              "status" => "connected"
            }
          )

        {:ok, _} =
          target_env.ws
          |> Ecto.Changeset.change(wechat_connect_id: wx_connect_id)
          |> Repo.update()

        {:ok, _} =
          SalixStore.CasRecord.create(
            SalixStore.Keys.ctl_im_connect(target_env.group_id, tg_connect_id),
            %{
              "tenant_id" => target_env.tenant_id,
              "group_id" => target_env.group_id,
              "connect_id" => tg_connect_id,
              "provider" => "telegram",
              "status" => "connected"
            }
          )

        Repo.insert!(%Comma.Data.ProviderUserLink{
          id: unique("pul"),
          provider: "telegram",
          connect_id: tg_connect_id,
          subject_id: "tg_owner",
          user_id: target_env.user["id"],
          status: "active"
        })

        wechat_origin = %{
          "provider" => "wechat",
          "source_actor_type" => "provider_user",
          "source_message_id" => "wx_#{provider}_1",
          "provider_context" => %{"wechat_id" => "wx_owner"},
          "principal_ref" => %{"connect_id" => wx_connect_id, "subject_id" => "wx_owner"}
        }

        tg_origin = %{
          "provider" => "telegram",
          "source_actor_type" => "provider_user",
          "source_message_id" => "tg_#{provider}_1",
          "provider_context" => %{"chat_type" => "private"},
          "principal_ref" => %{"connect_id" => tg_connect_id, "subject_id" => "tg_owner"}
        }

        wechat_task_id =
          create_task!.(target_env.group_id, %{
            "source_refs" => %{
              "ifc_requester" => "provider_user|#{wx_connect_id}|wx_owner",
              "origin_chat" => %{"provider" => "wechat", "scope_id" => "wx_owner"}
            }
          })

        contexts = [
          {:app, target_env.ctx},
          {:wechat,
           %{
             target_env.ctx
             | acting: {:person, wechat_origin, "wx_#{provider}_1"},
               trusted_origins: [wechat_origin]
           }},
          {:telegram,
           %{
             target_env.ctx
             | acting: {:person, tg_origin, "tg_#{provider}_1"},
               trusted_origins: [tg_origin]
           }},
          {:schedule,
           %{
             target_env.ctx
             | acting: {:person, sched_origin, nil},
               trusted_origins: [sched_origin]
           }},
          {:loop,
           %{
             target_env.ctx
             | acting: {:person, loop_origin, nil},
               trusted_origins: [loop_origin]
           }},
          {:station,
           %{
             target_env.ctx
             | acting: {:person, station_origin, nil},
               trusted_origins: [station_origin]
           }},
          {:wechat_worker,
           %{
             target_env.ctx
             | role: "worker",
               acting: {:person, wechat_origin, "wx_#{provider}_1"},
               trusted_origins: [wechat_origin]
           }
           |> Map.put(:task_conversation_id, wechat_task_id)}
        ]

        for {label, turn_ctx} <- contexts do
          resp_json =
            PersonalIMSend.send_message(
              %{
                "provider" => provider,
                "target_type" => "chat_id",
                "target_id" => target_id,
                "text" => "Personal direct #{provider} #{label}"
              },
              Map.put(turn_ctx, :tool_call_id, "tc_" <> unique("pd_#{provider}_#{label}"))
            )

          resp = Jason.decode!(resp_json)

          assert resp["status"] == "sent",
                 "expected direct sent for #{provider}/#{label}, got #{resp_json}"

          assert resp["approval_mode"] == "direct"
          assert resp["attribution_applied"] == false
        end
      end

      # 3. Still-blocked cases on personal workspace
      owner_principal = "comma_user|" <> env.user["id"]
      [owner_origin] = env.ctx.trusted_origins

      foreign_origin = %{
        owner_origin
        | "principal_ref" => %{"namespace" => "comma_user", "subject_id" => "usr_foreign"}
      }

      blocked_task_ids = [
        create_task!.(env.group_id, %{
          "source_refs" => %{"ifc_requester" => owner_principal},
          "metadata" => %{"collaboration" => %{"host" => true}}
        }),
        create_task!.(env.group_id, %{
          "source_refs" => %{"ifc_requester" => owner_principal},
          "metadata" => %{"task_request" => %{"id" => "tr_p1"}}
        }),
        create_task!.(env.group_id, %{
          "source_refs" => %{"ifc_requester" => "comma_user|usr_foreign"}
        }),
        create_task!.(env.group_id, %{"source_refs" => %{}}),
        create_task!.(env.group_id, %{
          "source_refs" => %{
            "ifc_requester" => "provider_user|imc1_tg|tg_stranger",
            "chat_type" => "supergroup"
          }
        })
      ]

      posts_before =
        Enum.count(FakeOpenApi.requests(), &(&1.path == "/open-apis/im/v1/messages"))

      blocked_ctxs =
        [
          %{env.ctx | acting: :unnamed, trusted_origins: [owner_origin]},
          %{env.ctx | acting: {:person, foreign_origin, nil}, trusted_origins: [foreign_origin]},
          %{
            env.ctx
            | acting: {:person, Map.put(owner_origin, "proactive_handoff", true), nil},
              trusted_origins: [Map.put(owner_origin, "proactive_handoff", true)]
          },
          %{
            env.ctx
            | acting:
                {:person, Map.put(owner_origin, "meeting_preparation", %{"id" => "m1"}), nil},
              trusted_origins: [Map.put(owner_origin, "meeting_preparation", %{"id" => "m1"})]
          },
          %{
            env.ctx
            | acting:
                {:person, Map.put(owner_origin, "triage_investigation", %{"id" => "t1"}), nil},
              trusted_origins: [Map.put(owner_origin, "triage_investigation", %{"id" => "t1"})]
          },
          %{
            env.ctx
            | acting: {:person, Map.put(owner_origin, "group_triage", %{"id" => "g1"}), nil},
              trusted_origins: [Map.put(owner_origin, "group_triage", %{"id" => "g1"})]
          }
        ] ++ Enum.map(blocked_task_ids, &Map.put(env.ctx, :task_conversation_id, &1))

      for bad_ctx <- blocked_ctxs do
        assert {:tool_failure, _, _code, _, _, []} =
                 PersonalIMSend.send_message(
                   %{
                     "provider" => "feishu",
                     "target_type" => "chat_id",
                     "target_id" => "oc_pers_1",
                     "text" => "Should be blocked"
                   },
                   Map.put(bad_ctx, :tool_call_id, "tc_" <> unique("blk"))
                 )
      end

      assert Enum.count(FakeOpenApi.requests(), &(&1.path == "/open-apis/im/v1/messages")) ==
               posts_before

      # Privacy group blocks personal direct send
      {:ok, orig_group} = Salix.Control.Groups.get(env.group_id)

      {:ok, _} =
        Salix.Control.Store.upsert_record(
          SalixStore.Keys.ctl_group(env.group_id),
          Map.put(orig_group, "project_kind", "privacy"),
          fn rec -> Map.put(rec, "project_kind", "privacy") end
        )

      refute SalixStore.OAuth.LarkSuite.OrgPolicy.personal_sole_owner_group?(env.group_id)

      assert {:tool_failure, _, _code, _, _, []} =
               PersonalIMSend.send_message(
                 %{
                   "provider" => "feishu",
                   "target_type" => "chat_id",
                   "target_id" => "oc_pers_1",
                   "text" => "Blocked in privacy group"
                 },
                 Map.put(env.ctx, :tool_call_id, "tc_" <> unique("priv"))
               )

      {:ok, _} =
        Salix.Control.Store.upsert_record(
          SalixStore.Keys.ctl_group(env.group_id),
          orig_group,
          fn _ -> orig_group end
        )
    end

    test "real inbound origins and task source_refs enforce owner 1:1 DM" do
      env = setup_owner_workspace!("feishu", kind: "standard")

      FakeOpenApi.route("GET", "/open-apis/im/v1/chats/oc_pers_dm", %{
        "code" => 0,
        "data" => %{
          "chat_id" => "oc_pers_dm",
          "name" => "Owner DM Room",
          "chat_status" => "normal"
        }
      })

      {:ok, _} =
        SalixStore.CasRecord.create(
          SalixStore.Keys.ctl_im_connect(env.group_id, "imc1_wx_in"),
          %{
            "tenant_id" => env.tenant_id,
            "group_id" => env.group_id,
            "connect_id" => "imc1_wx_in",
            "provider" => "wechat",
            "managed_by" => "comma_product",
            "owner_user_id" => env.user["id"],
            "wechat_id" => "wx_owner",
            "status" => "connected"
          }
        )

      {:ok, _} =
        env.ws
        |> Ecto.Changeset.change(wechat_connect_id: "imc1_wx_in")
        |> Repo.update()

      {:ok, _} =
        SalixStore.CasRecord.create(
          SalixStore.Keys.ctl_im_connect(env.group_id, "imc1_tg_in"),
          %{
            "tenant_id" => env.tenant_id,
            "group_id" => env.group_id,
            "connect_id" => "imc1_tg_in",
            "provider" => "telegram",
            "status" => "connected"
          }
        )

      Repo.insert!(%Comma.Data.ProviderUserLink{
        id: unique("pul"),
        provider: "telegram",
        connect_id: "imc1_tg_in",
        subject_id: "tg_owner",
        user_id: env.user["id"],
        status: "active"
      })

      {:ok, _} =
        SalixStore.CasRecord.create(
          SalixStore.Keys.ctl_im_connect(env.group_id, "imc1_sl_in"),
          %{
            "tenant_id" => env.tenant_id,
            "group_id" => env.group_id,
            "connect_id" => "imc1_sl_in",
            "provider" => "slack",
            "owner_user_id" => "U_OWNER",
            "status" => "connected"
          }
        )

      {:ok, _} =
        SalixStore.CasRecord.create(
          SalixStore.Keys.ctl_im_connect(env.group_id, "imc1_fs_in"),
          %{
            "tenant_id" => env.tenant_id,
            "group_id" => env.group_id,
            "connect_id" => "imc1_fs_in",
            "provider" => "feishu",
            "owner_only" => true,
            "owner_open_id" => "ou_owner",
            "status" => "connected"
          }
        )

      {:ok, group} = Salix.Control.Groups.get(env.group_id)

      router_agent = %{
        "agent_id" => env.ctx.agent_id,
        "role" => "router",
        "router_session_id" => env.ctx.session_id
      }

      inbound_ctx = fn label, metadata ->
        source_id = "msg_#{label}_" <> unique("s")

        {:ok, payload} =
          SalixIM.AgentDeliveryPayload.provider_router_delivery(
            group,
            router_agent,
            "hi",
            metadata,
            source_message_id: source_id,
            trusted_source_text: "hi",
            billing_context: %{}
          )

        origin = payload["trusted_origin"]

        %{
          env.ctx
          | acting: {:person, origin, source_id},
            trusted_origins: [origin],
            tool_call_id: "tc_" <> unique("in_#{label}")
        }
      end

      allowed_inbound = [
        {:wechat_dm,
         %{"provider" => "wechat", "connect_id" => "imc1_wx_in", "wechat_id" => "wx_owner"}},
        {:tg_dm,
         %{
           "provider" => "telegram",
           "connect_id" => "imc1_tg_in",
           "chat_type" => "private",
           "user_id" => "tg_owner"
         }},
        {:slack_dm,
         %{
           "provider" => "slack",
           "connect_id" => "imc1_sl_in",
           "channel_type" => "im",
           "user_id" => "U_OWNER"
         }},
        {:feishu_dm,
         %{
           "provider" => "feishu",
           "connect_id" => "imc1_fs_in",
           "chat_type" => "p2p",
           "sender_open_id" => "ou_owner"
         }}
      ]

      for {label, metadata} <- allowed_inbound do
        resp_json =
          PersonalIMSend.send_message(
            %{
              "provider" => "feishu",
              "target_type" => "chat_id",
              "target_id" => "oc_pers_dm",
              "text" => "Allowed #{label}"
            },
            inbound_ctx.(label, metadata)
          )

        resp = Jason.decode!(resp_json)
        assert resp["status"] == "sent", "expected sent for #{label}, got #{resp_json}"
        assert resp["approval_mode"] == "direct"
      end

      posts_before =
        Enum.count(FakeOpenApi.requests(), &(&1.path == "/open-apis/im/v1/messages"))

      denied_inbound = [
        {:wx_stranger,
         %{"provider" => "wechat", "connect_id" => "imc1_wx_in", "wechat_id" => "wx_stranger"}},
        {:tg_stranger,
         %{
           "provider" => "telegram",
           "connect_id" => "imc1_tg_in",
           "chat_type" => "private",
           "user_id" => "tg_stranger"
         }},
        {:slack_colleague,
         %{
           "provider" => "slack",
           "connect_id" => "imc1_sl_in",
           "channel_type" => "im",
           "user_id" => "U_COLLEAGUE"
         }},
        {:feishu_colleague,
         %{
           "provider" => "feishu",
           "connect_id" => "imc1_fs_in",
           "chat_type" => "p2p",
           "sender_open_id" => "ou_colleague"
         }},
        {:slack_mpim,
         %{
           "provider" => "slack",
           "connect_id" => "imc1_sl_in",
           "channel_type" => "mpim",
           "user_id" => "U_OWNER"
         }},
        {:tg_no_chat_type,
         %{"provider" => "telegram", "connect_id" => "imc1_tg_in", "user_id" => "tg_owner"}}
      ]

      for {label, metadata} <- denied_inbound do
        assert {:tool_failure, _, _code, _, _, []} =
                 PersonalIMSend.send_message(
                   %{
                     "provider" => "feishu",
                     "target_type" => "chat_id",
                     "target_id" => "oc_pers_dm",
                     "text" => "Denied #{label}"
                   },
                   inbound_ctx.(label, metadata)
                 )
      end

      prev_contracts = SystemsRuntime.get_env(:salix_im, :protected_source_ref_contracts)

      on_exit(fn ->
        if is_nil(prev_contracts),
          do: SystemsRuntime.delete_env(:salix_im, :protected_source_ref_contracts),
          else: SystemsRuntime.put_env(:salix_im, :protected_source_ref_contracts, prev_contracts)
      end)

      create_task! = fn source_refs ->
        SystemsRuntime.put_env(:salix_im, :protected_source_ref_contracts, [])

        {:ok, conv} =
          SalixIM.ConversationServer.create_group_conversation(env.group_id, %{
            "kind" => "agent_task",
            "title" => "Origin task",
            "source_refs" => source_refs
          })

        if is_nil(prev_contracts),
          do: SystemsRuntime.delete_env(:salix_im, :protected_source_ref_contracts),
          else: SystemsRuntime.put_env(:salix_im, :protected_source_ref_contracts, prev_contracts)

        conv["conversation_id"]
      end

      tg_dm_task_id =
        create_task!.(%{
          "ifc_requester" => "provider_user|imc1_tg_in|tg_owner",
          "origin_chat" => %{"provider" => "telegram", "chat_type" => "private"}
        })

      wx_dm_task_id =
        create_task!.(%{
          "ifc_requester" => "provider_user|imc1_wx_in|wx_owner",
          "origin_chat" => %{"provider" => "wechat", "scope_id" => "wx_owner"}
        })

      for task_id <- [tg_dm_task_id, wx_dm_task_id] do
        assert CommaWeb.PersonalIMSendAdapter.personal_task_allowed?(
                 env.tenant_id,
                 env.group_id,
                 task_id,
                 "comma_user|" <> env.user["id"]
               )
      end

      denied_tasks = [
        create_task!.(%{
          "ifc_requester" => "provider_user|imc1_tg_in|tg_owner",
          "origin_chat" => %{"provider" => "telegram", "chat_type" => "group"}
        }),
        create_task!.(%{
          "ifc_requester" => "provider_user|imc1_sl_in|U_OWNER",
          "origin_chat" => %{"provider" => "slack", "channel_type" => "mpim"}
        }),
        create_task!.(%{
          "ifc_requester" => "provider_user|imc1_tg_in|tg_stranger",
          "origin_chat" => %{"provider" => "telegram", "chat_type" => "private"}
        }),
        create_task!.(%{"ifc_requester" => "provider_user|imc1_wx_in|wx_owner"})
      ]

      for task_id <- denied_tasks do
        refute CommaWeb.PersonalIMSendAdapter.personal_task_allowed?(
                 env.tenant_id,
                 env.group_id,
                 task_id,
                 "comma_user|" <> env.user["id"]
               )
      end

      assert Enum.count(FakeOpenApi.requests(), &(&1.path == "/open-apis/im/v1/messages")) ==
               posts_before
    end
  end
end
