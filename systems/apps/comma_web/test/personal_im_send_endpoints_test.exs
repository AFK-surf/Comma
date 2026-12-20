defmodule CommaWeb.PersonalIMSendEndpointsTest do
  use Comma.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Comma.{Accounts, PersonalIM, Repo}
  alias CommaWeb.AgentRequestEndpoints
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

  defp authed_conn(method, path, user, session, body \\ nil) do
    conn = conn(method, path, body)

    conn
    |> assign(:comma_user, user)
    |> assign(:comma_session, session)
    |> Map.put(:body_params, body || %{})
    |> fetch_query_params()
  end

  for provider <- ["feishu", "lark"] do
    test "#{provider}: approve verifies digest & chat name, sends full text once, rejects missing/tampered digest and replay" do
      provider = unquote(provider)
      env = setup_owner_workspace!(provider)

      FakeOpenApi.route("GET", "/open-apis/im/v1/chats/oc_e2e_1", %{
        "code" => 0,
        "data" => %{"name" => "Verified Project Room"}
      })

      long_text = String.duplicate("A", 350)

      {content, _events} =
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
      req_id = decoded["request_id"]
      digest = decoded["content_sha256"]

      # Missing content_sha256 on approve returns 400.
      missing_conn =
        authed_conn(:post, "/personal-im-send", env.user, env.session, %{"approved" => true})
        |> AgentRequestEndpoints.answer_personal_im_send(env.group_id, env.conv_id, req_id)

      assert missing_conn.status == 400

      # Tampered content_sha256 returns 409 without calling POST /im/v1/messages.
      tampered_conn =
        authed_conn(:post, "/personal-im-send", env.user, env.session, %{
          "approved" => true,
          "content_sha256" => "0000000000000000000000000000000000000000000000000000000000000000"
        })
        |> AgentRequestEndpoints.answer_personal_im_send(env.group_id, env.conv_id, req_id)

      assert tampered_conn.status == 409
      refute Enum.any?(FakeOpenApi.requests(), &(&1.method == "POST"))

      # Approve with matching content_sha256 and trust_target: true sends once and adds verified label.
      ok_conn =
        authed_conn(:post, "/personal-im-send", env.user, env.session, %{
          "approved" => true,
          "trust_target" => true,
          "content_sha256" => digest
        })
        |> AgentRequestEndpoints.answer_personal_im_send(env.group_id, env.conv_id, req_id)

      assert ok_conn.status == 200
      card = Jason.decode!(ok_conn.resp_body)
      assert card["type"] == "personal_im_send"
      assert card["outcome"] == "sent"
      assert card["personal_im_send"]["text"] == long_text
      assert card["personal_im_send"]["target_label"] == "Verified Project Room"
      assert card["personal_im_send"]["target_label_verified"] == true
      assert card["personal_im_send"]["message_id"] == "om_e2e_1"
      assert card["personal_im_send"]["content_sha256"] == digest
      refute inspect(card) =~ "u-token-"

      post_reqs = Enum.filter(FakeOpenApi.requests(), &(&1.method == "POST"))
      assert [api_req] = post_reqs
      assert api_req.authorization == "Bearer u-token-#{provider}"

      # Second approval returns 409 conflict and never calls OpenAPI POST again.
      replay_conn =
        authed_conn(:post, "/personal-im-send", env.user, env.session, %{
          "approved" => true,
          "content_sha256" => digest
        })
        |> AgentRequestEndpoints.answer_personal_im_send(env.group_id, env.conv_id, req_id)

      assert replay_conn.status == 409
      assert length(Enum.filter(FakeOpenApi.requests(), &(&1.method == "POST"))) == 1

      # Settings API shows trusted target was added with server-verified label.
      settings_conn =
        authed_conn(:get, "/settings", env.user, env.session)
        |> AgentRequestEndpoints.get_personal_im_settings(env.group_id)

      assert settings_conn.status == 200
      %{"data" => settings} = Jason.decode!(settings_conn.resp_body)

      assert Enum.any?(
               settings["trusted_targets"],
               &(&1["target_id"] == "oc_e2e_1" and &1["label"] == "Verified Project Room")
             )

      # Audits API returns the immutable sent audit row.
      audits_conn =
        authed_conn(:get, "/audits", env.user, env.session)
        |> AgentRequestEndpoints.list_personal_im_audits(env.group_id)

      assert audits_conn.status == 200
      %{"data" => [audit]} = Jason.decode!(audits_conn.resp_body)
      assert audit["status"] == "sent"
      assert audit["approval_mode"] == "card"
      assert audit["provider_message_id"] == "om_e2e_1"
      assert audit["content_sha256"] == digest
    end

    test "#{provider}: reply_to_message_id belonging to external chat cannot bypass allowlisted target_id" do
      provider = unquote(provider)
      env = setup_owner_workspace!(provider)

      # Add oc_self to allowlist
      {:ok, _} =
        PersonalIM.add_trusted_target(env.ws.id, %{
          "provider" => provider,
          "target_type" => "chat_id",
          "target_id" => "oc_self",
          "label" => "Self Chat"
        })

      # Register active chat record for oc_self
      FakeOpenApi.route("GET", "/open-apis/im/v1/chats/oc_self", %{
        "code" => 0,
        "data" => %{"chat_id" => "oc_self", "name" => "Self Chat", "chat_status" => "normal"}
      })

      # OpenAPI says om_external actually lives in oc_external (NOT oc_self)!
      FakeOpenApi.route("GET", "/open-apis/im/v1/messages/om_external", %{
        "code" => 0,
        "data" => %{"items" => [%{"message_id" => "om_external", "chat_id" => "oc_external"}]}
      })

      assert {:tool_failure, _, "reply_target_mismatch", "user_reportable", _, []} =
               PersonalIMSend.send_message(
                 %{
                   "provider" => provider,
                   "target_type" => "chat_id",
                   "target_id" => "oc_self",
                   "reply_to_message_id" => "om_external",
                   "text" => "bypass attempt"
                 },
                 env.ctx
               )

      refute Enum.any?(FakeOpenApi.requests(), &(&1.method == "POST"))

      # Positive control: replying to a message genuinely inside oc_self succeeds.
      FakeOpenApi.route("GET", "/open-apis/im/v1/messages/om_in_self", %{
        "code" => 0,
        "data" => %{"items" => [%{"message_id" => "om_in_self", "chat_id" => "oc_self"}]}
      })

      FakeOpenApi.route("POST", "/open-apis/im/v1/messages/om_in_self/reply", %{
        "code" => 0,
        "data" => %{"message_id" => "om_reply_ok", "chat_id" => "oc_self"}
      })

      ok_content =
        PersonalIMSend.send_message(
          %{
            "provider" => provider,
            "target_type" => "chat_id",
            "target_id" => "oc_self",
            "reply_to_message_id" => "om_in_self",
            "text" => "legitimate reply"
          },
          env.ctx
        )

      ok_body = Jason.decode!(ok_content)
      assert ok_body["status"] == "sent"
      assert ok_body["approval_mode"] == "allowlist"
      assert ok_body["message_id"] == "om_reply_ok"
    end

    test "#{provider}: decline settles card and writes declined audit row" do
      provider = unquote(provider)
      env = setup_owner_workspace!(provider)

      FakeOpenApi.route("GET", "/open-apis/contact/v3/users/ou_peer_2", %{
        "code" => 0,
        "data" => %{
          "user" => %{
            "open_id" => "ou_peer_2",
            "name" => "Peer Two",
            "status" => %{"is_activated" => true, "is_resigned" => false}
          }
        }
      })

      {content, _events} =
        PersonalIMSend.send_message(
          %{
            "provider" => provider,
            "target_type" => "open_id",
            "target_id" => "ou_peer_2",
            "text" => "Cancel me"
          },
          env.ctx
        )

      req_id = Jason.decode!(content)["request_id"]

      decline_conn =
        authed_conn(:post, "/personal-im-send", env.user, env.session, %{"approved" => false})
        |> AgentRequestEndpoints.answer_personal_im_send(env.group_id, env.conv_id, req_id)

      assert decline_conn.status == 200
      card = Jason.decode!(decline_conn.resp_body)
      assert card["outcome"] == "declined"
      refute Enum.any?(FakeOpenApi.requests(), &(&1.method == "POST"))

      assert {:ok, [audit]} = PersonalIM.list_send_audits(env.user, env.session, env.group_id)
      assert audit["status"] == "declined"
      assert audit["request_id"] == req_id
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

  test "settings PUT endpoint updates settings and rejects non-owner" do
    env = setup_owner_workspace!("feishu")
    {:ok, other} = Accounts.create_user(%{"email" => "#{unique("other")}@example.com"})
    {:ok, other_session} = Accounts.create_session(other["id"])

    put_conn =
      authed_conn(:put, "/settings", env.user, env.session, %{
        "attribution_suffix_enabled" => true,
        "attribution_locale" => "en"
      })
      |> AgentRequestEndpoints.update_personal_im_settings(env.group_id)

    assert put_conn.status == 200
    %{"data" => data} = Jason.decode!(put_conn.resp_body)
    assert data["attribution_suffix_enabled"] == true
    assert data["attribution_locale"] == "en"

    forbidden_conn =
      authed_conn(:get, "/settings", other, other_session)
      |> AgentRequestEndpoints.get_personal_im_settings(env.group_id)

    assert forbidden_conn.status in [403, 404]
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

    test "Slack channel confirmation card, thread reply verification, DM open, allowlist, 3A attribution, and immutable audit" do
      env = setup_slack_owner_workspace!(alias: "slack")

      assert PersonalIMSend.disclosed?(%{
               role: "router",
               tenant_id: env.tenant_id,
               group_id: env.group_id
             })

      # Enable 3A attribution suffix
      {:ok, _} =
        PersonalIM.update_settings(env.user, env.session, env.group_id, %{
          "attribution_suffix_enabled" => true,
          "attribution_locale" => "en"
        })

      FakeOpenApi.route("POST", "/api/conversations.info", %{
        "ok" => true,
        "channel" => %{"id" => "C0TEST123", "name" => "engineering", "is_im" => false}
      })

      FakeOpenApi.route("GET", "/api/conversations.replies", %{
        "ok" => true,
        "messages" => [%{"ts" => "1734160000.000100", "text" => "root"}]
      })

      FakeOpenApi.route("POST", "/api/chat.postMessage", %{
        "ok" => true,
        "channel" => "C0TEST123",
        "ts" => "1734160000.000200"
      })

      {raw_json, _events} =
        PersonalIMSend.send_message(
          %{
            "provider" => "slack",
            "target_type" => "chat_id",
            "target_id" => "C0TEST123",
            "reply_to_message_id" => "1734160000.000100",
            "reply_in_thread" => true,
            "text" => "Deploying Phase 3C now."
          },
          env.ctx
        )

      created = Jason.decode!(raw_json)
      assert created["status"] == "running"
      req_id = created["request_id"]
      digest = created["content_sha256"]

      # Approve card and trust target
      approve_conn =
        authed_conn(
          :post,
          "/v1/comma/groups/#{env.group_id}/conversations/#{env.conv_id}/requests/#{req_id}/personal-im-send",
          env.user,
          env.session,
          %{
            "approved" => true,
            "trust_target" => true,
            "content_sha256" => digest
          }
        )
        |> AgentRequestEndpoints.answer_personal_im_send(env.group_id, env.conv_id, req_id)

      assert approve_conn.status == 200
      resp = Jason.decode!(approve_conn.resp_body)
      assert resp["outcome"] == "sent"
      assert resp["personal_im_send"]["message_id"] == "1734160000.000200"
      assert resp["personal_im_send"]["target_label"] == "#engineering"
      assert resp["personal_im_send"]["target_label_verified"] == true

      post_req =
        FakeOpenApi.requests()
        |> Enum.find(&(&1.path == "/api/chat.postMessage"))

      assert post_req.authorization == "Bearer xoxp-lin-personal-token"
      assert post_req.body["channel"] == "C0TEST123"
      assert post_req.body["thread_ts"] == "1734160000.000100"
      assert post_req.body["text"] == "Deploying Phase 3C now.\n\nSent via Comma"

      # Second send to allowlisted channel sends immediately without confirmation card
      raw_direct =
        PersonalIMSend.send_message(
          %{
            "provider" => "slack",
            "target_type" => "chat_id",
            "target_id" => "C0TEST123",
            "text" => "Follow-up update."
          },
          Map.put(env.ctx, :tool_call_id, "tc_" <> unique("call"))
        )

      direct = Jason.decode!(raw_direct)
      assert direct["status"] == "sent"
      assert direct["approval_mode"] == "allowlist"
      assert direct["provider"] == "slack"

      # DM send via open_id opens channel with conversations.open
      FakeOpenApi.route("POST", "/api/users.info", %{
        "ok" => true,
        "user" => %{"id" => "U0PEER999", "profile" => %{"display_name" => "Alex"}}
      })

      FakeOpenApi.route("POST", "/api/conversations.open", %{
        "ok" => true,
        "channel" => %{"id" => "D0DM999"}
      })

      FakeOpenApi.route("POST", "/api/chat.postMessage", %{
        "ok" => true,
        "channel" => "D0DM999",
        "ts" => "1734160000.000300"
      })

      {:ok, _} =
        PersonalIM.add_trusted_target(env.ws.id, %{
          "provider" => "slack",
          "target_type" => "open_id",
          "target_id" => "U0PEER999",
          "label" => "Alex"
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
      assert dm["message_id"] == "1734160000.000300"

      assert Enum.any?(FakeOpenApi.requests(), fn r ->
               r.path == "/api/conversations.open" and r.body["users"] == "U0PEER999"
             end)

      # Immutable audit rows recorded for Slack
      {:ok, audits} = PersonalIM.list_send_audits(env.user, env.session, env.group_id)
      assert length(audits) == 3
      assert Enum.all?(audits, &(&1["provider"] == "slack" and &1["status"] == "sent"))

      # Replying to an in-thread child message ts resolves canonical parent thread_ts
      FakeOpenApi.route("GET", "/api/conversations.replies", %{
        "ok" => true,
        "messages" => [
          %{
            "ts" => "1734160000.000150",
            "thread_ts" => "1734160000.000100",
            "text" => "child reply"
          }
        ]
      })

      FakeOpenApi.route("POST", "/api/chat.postMessage", %{
        "ok" => true,
        "channel" => "C0TEST123",
        "ts" => "1734160000.000400"
      })

      raw_child_reply =
        PersonalIMSend.send_message(
          %{
            "provider" => "slack",
            "target_type" => "chat_id",
            "target_id" => "C0TEST123",
            "reply_to_message_id" => "1734160000.000150",
            "reply_in_thread" => true,
            "text" => "Replying to child message."
          },
          Map.put(env.ctx, :tool_call_id, "tc_" <> unique("call"))
        )

      child_reply = Jason.decode!(raw_child_reply)
      assert child_reply["status"] == "sent"
      assert child_reply["message_id"] == "1734160000.000400"

      last_post =
        FakeOpenApi.requests()
        |> Enum.filter(&(&1.path == "/api/chat.postMessage"))
        |> List.last()

      assert last_post.body["thread_ts"] == "1734160000.000100"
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

      FakeOpenApi.route("POST", "/api/conversations.info", %{
        "ok" => true,
        "channel" => %{"id" => "C0TEAM1", "name" => "team", "is_im" => false}
      })

      assert PersonalIMSend.disclosed?(%{
               role: "router",
               tenant_id: env.tenant_id,
               group_id: env.group_id
             })

      {raw_json, _events} =
        PersonalIMSend.send_message(
          %{
            "provider" => "slack",
            "target_type" => "chat_id",
            "target_id" => "C0TEAM1",
            "text" => "Team Slack check"
          },
          env.ctx
        )

      assert Jason.decode!(raw_json)["status"] == "running"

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

    test "Plugins-UI Slack managed_oauth connection (owner: nil, comma_member set) discloses, verifies reply, and sends end-to-end" do
      env = setup_slack_owner_workspace!(alias: "slack", owner: nil, comma_member: true)

      assert PersonalIMSend.disclosed?(%{
               role: "router",
               tenant_id: env.tenant_id,
               group_id: env.group_id
             })

      FakeOpenApi.route("POST", "/api/conversations.info", %{
        "ok" => true,
        "channel" => %{"id" => "C0STILL1", "name" => "still-fail", "is_im" => false}
      })

      FakeOpenApi.route("GET", "/api/conversations.replies", %{
        "ok" => true,
        "messages" => [%{"ts" => "1734160100.000100", "text" => "root"}]
      })

      FakeOpenApi.route("POST", "/api/chat.postMessage", %{
        "ok" => true,
        "channel" => "C0STILL1",
        "ts" => "1734160100.000200"
      })

      {raw_json, _events} =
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

      created = Jason.decode!(raw_json)
      assert created["status"] == "running"
      req_id = created["request_id"]
      digest = created["content_sha256"]

      approve_conn =
        authed_conn(
          :post,
          "/v1/comma/groups/#{env.group_id}/conversations/#{env.conv_id}/requests/#{req_id}/personal-im-send",
          env.user,
          env.session,
          %{
            "approved" => true,
            "trust_target" => false,
            "content_sha256" => digest
          }
        )
        |> AgentRequestEndpoints.answer_personal_im_send(env.group_id, env.conv_id, req_id)

      assert approve_conn.status == 200
      resp = Jason.decode!(approve_conn.resp_body)
      assert resp["outcome"] == "sent"
      assert resp["personal_im_send"]["message_id"] == "1734160100.000200"
      assert resp["personal_im_send"]["target_label"] == "#still-fail"
      assert resp["personal_im_send"]["target_label_verified"] == true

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
    test "rejects inactive/suspended workspace in prepare_send and execute_send" do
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

    test "Team workspace binding_version change during pending confirmation card blocks execute_send and records audit" do
      org_id = unique("org")

      env =
        setup_slack_owner_workspace!(
          alias: "slack",
          kind: "team",
          org_id: org_id
        )

      {:ok, _} =
        env.ws
        |> Ecto.Changeset.change(binding_version: 3)
        |> Repo.update()

      FakeOpenApi.route("POST", "/api/conversations.info", %{
        "ok" => true,
        "channel" => %{"id" => "C0TEAM2", "name" => "team-ops", "is_archived" => false}
      })

      {raw_json, _events} =
        PersonalIMSend.send_message(
          %{
            "provider" => "slack",
            "target_type" => "chat_id",
            "target_id" => "C0TEAM2",
            "text" => "Before offboarding"
          },
          env.ctx
        )

      created = Jason.decode!(raw_json)
      req_id = created["request_id"]
      digest = created["content_sha256"]

      # Simulate member offboarding / rebinding incrementing binding_version before approval
      {:ok, _} =
        Repo.get!(Workspace, env.ws.id)
        |> Ecto.Changeset.change(binding_version: 4)
        |> Repo.update()

      approve_conn =
        authed_conn(
          :post,
          "/v1/comma/groups/#{env.group_id}/conversations/#{env.conv_id}/requests/#{req_id}/personal-im-send",
          env.user,
          env.session,
          %{"approved" => true, "trust_target" => false, "content_sha256" => digest}
        )
        |> AgentRequestEndpoints.answer_personal_im_send(env.group_id, env.conv_id, req_id)

      assert approve_conn.status == 200
      resp = Jason.decode!(approve_conn.resp_body)
      assert resp["outcome"] == "failed"
      assert resp["personal_im_send"]["error"] =~ "binding changed"

      refute Enum.any?(FakeOpenApi.requests(), &(&1.path == "/api/chat.postMessage"))

      {:ok, audits} = PersonalIM.list_send_audits(env.user, env.session, env.group_id)

      assert Enum.any?(
               audits,
               &(&1["status"] == "failed" and &1["error_code"] == "workspace_binding_changed")
             )
    end

    test "re-verifies live target on card approval: channel archived while card pending is blocked" do
      env = setup_slack_owner_workspace!(alias: "slack")

      FakeOpenApi.route("POST", "/api/conversations.info", %{
        "ok" => true,
        "channel" => %{"id" => "C0ARCH2", "name" => "ops-live", "is_archived" => false}
      })

      {raw_json, _events} =
        PersonalIMSend.send_message(
          %{
            "provider" => "slack",
            "target_type" => "chat_id",
            "target_id" => "C0ARCH2",
            "text" => "Check before archive"
          },
          env.ctx
        )

      created = Jason.decode!(raw_json)
      req_id = created["request_id"]
      digest = created["content_sha256"]

      # Channel becomes archived while confirmation card is pending
      FakeOpenApi.route("POST", "/api/conversations.info", %{
        "ok" => true,
        "channel" => %{"id" => "C0ARCH2", "name" => "ops-live", "is_archived" => true}
      })

      approve_conn =
        authed_conn(
          :post,
          "/v1/comma/groups/#{env.group_id}/conversations/#{env.conv_id}/requests/#{req_id}/personal-im-send",
          env.user,
          env.session,
          %{"approved" => true, "trust_target" => false, "content_sha256" => digest}
        )
        |> AgentRequestEndpoints.answer_personal_im_send(env.group_id, env.conv_id, req_id)

      assert approve_conn.status == 200
      resp = Jason.decode!(approve_conn.resp_body)
      assert resp["outcome"] == "failed"
      assert resp["personal_im_send"]["error"] =~ "archived"
      refute Enum.any?(FakeOpenApi.requests(), &(&1.path == "/api/chat.postMessage"))
    end

    for provider <- ["feishu", "lark"] do
      test "#{provider} open_id resolves verified target_label and enforces recipient + resigned status" do
        provider = unquote(provider)
        env = setup_owner_workspace!(provider)

        FakeOpenApi.route("GET", "/open-apis/contact/v3/users/ou_alice_1", %{
          "code" => 0,
          "data" => %{
            "user" => %{
              "open_id" => "ou_alice_1",
              "name" => "Alice Lin",
              "email" => "alice@acme.test",
              "status" => %{"is_activated" => true, "is_resigned" => false}
            }
          }
        })

        # Mismatched recipient email fails closed
        assert {:tool_failure, _body, "target_recipient_mismatch", "user_reportable", _msg, []} =
                 PersonalIMSend.send_message(
                   %{
                     "provider" => provider,
                     "target_type" => "open_id",
                     "target_id" => "ou_alice_1",
                     "recipient" => "bob@acme.test",
                     "text" => "Wrong person"
                   },
                   env.ctx
                 )

        # Exact recipient email passes and populates verified target_label
        {raw_json, events} =
          PersonalIMSend.send_message(
            %{
              "provider" => provider,
              "target_type" => "open_id",
              "target_id" => "ou_alice_1",
              "recipient" => "ALICE@ACME.TEST",
              "text" => "Right person"
            },
            Map.put(env.ctx, :tool_call_id, "tc_" <> unique("call"))
          )

        assert Jason.decode!(raw_json)["status"] == "running"
        started = Enum.find(events, &(&1["type"] == "async_tool_call_started"))
        input = Jason.decode!(started["input"])
        assert input["target_label"] == "Alice Lin"
        assert input["target_label_verified"] == true

        # Resigned user fails closed
        FakeOpenApi.route("GET", "/open-apis/contact/v3/users/ou_resigned_1", %{
          "code" => 0,
          "data" => %{
            "user" => %{
              "open_id" => "ou_resigned_1",
              "name" => "Former Colleague",
              "status" => %{"is_resigned" => true}
            }
          }
        })

        assert {:tool_failure, _body, "target_inactive", "user_reportable", _msg, []} =
                 PersonalIMSend.send_message(
                   %{
                     "provider" => provider,
                     "target_type" => "open_id",
                     "target_id" => "ou_resigned_1",
                     "text" => "Should not reach resigned user"
                   },
                   Map.put(env.ctx, :tool_call_id, "tc_" <> unique("call"))
                 )
      end
    end

    test "workspace suspended while confirmation card is pending blocks execute_send and records workspace_inactive audit row" do
      env = setup_slack_owner_workspace!(alias: "slack")

      FakeOpenApi.route("POST", "/api/conversations.info", %{
        "ok" => true,
        "channel" => %{"id" => "C0SUSP1", "name" => "ops-susp", "is_archived" => false}
      })

      {raw_json, _events} =
        PersonalIMSend.send_message(
          %{
            "provider" => "slack",
            "target_type" => "chat_id",
            "target_id" => "C0SUSP1",
            "text" => "Before suspension"
          },
          env.ctx
        )

      created = Jason.decode!(raw_json)
      req_id = created["request_id"]

      # Workspace becomes suspended while confirmation card is pending
      {:ok, _} =
        Repo.get!(Workspace, env.ws.id)
        |> Ecto.Changeset.change(status: "suspended")
        |> Repo.update()

      {:ok, stored_req} =
        SalixAgent.CapabilityRequests.get(env.group_id, req_id, env.tenant_id)

      send_spec =
        get_in(stored_req, ["request_payload", "personal_im_send"])
        |> Map.put("approval_mode", "card")
        |> Map.put("request_id", req_id)

      # Direct execute_send (e.g. race after HTTP scope check) fails closed and records audit
      assert {:error, :workspace_inactive} =
               CommaWeb.PersonalIMSendAdapter.execute_send(
                 env.tenant_id,
                 env.group_id,
                 "comma_user|" <> env.user["id"],
                 send_spec
               )

      refute Enum.any?(FakeOpenApi.requests(), &(&1.path == "/api/chat.postMessage"))

      # Re-activate briefly to read audit list through the endpoint helper, or query directly
      {:ok, _} =
        Repo.get!(Workspace, env.ws.id)
        |> Ecto.Changeset.change(status: "active")
        |> Repo.update()

      {:ok, audits} = PersonalIM.list_send_audits(env.user, env.session, env.group_id)

      assert Enum.any?(
               audits,
               &(&1["status"] == "failed" and &1["error_code"] == "workspace_inactive")
             )
    end

    test "SlackSendGuard refuses colleague and worker in sole-owner WS and routes multi-owner provider_user" do
      env = setup_slack_owner_workspace!(alias: "slack")
      scope = %{tenant_id: env.tenant_id, group_id: env.group_id}

      binding = %{
        "binding_id" => "mcpb_real_1",
        "tenant_id" => env.tenant_id,
        "group_id" => env.group_id,
        "mcp_id" => SalixMCP.Builtins.slack_mcp_id(),
        "alias" => "my-slack"
      }

      upstream_never = fn ->
        flunk("upstream_call_fn must NOT be called for sole-owner refusal")
      end

      # 1. Colleague uid_B in a sole-owner workspace must be refused without calling upstream
      colleague_origin = %{
        "provider" => "internal",
        "source_actor_type" => "user",
        "conversation_kind" => "user_chat",
        "conversation_id" => env.conv_id,
        "source_message_id" => "msg_colleague",
        "owner_comma_interaction_v1" => true,
        "principal_ref" => %{"namespace" => "comma_user", "subject_id" => "usr_colleague_b"}
      }

      colleague_ctx =
        env.ctx
        |> Map.put(:acting, {:person, colleague_origin, nil})
        |> Map.put(:trusted_origins, [colleague_origin])

      assert {:tool_result, {:tool_failure, _body, "not_sole_owner", "user_reportable", _, []}} =
               SalixMCP.SlackSendGuard.call(
                 scope,
                 binding,
                 "slack_send_message",
                 "mcp.my-slack.slack_send_message",
                 %{"channel_id" => "C0OPS1", "message" => "Spoofed colleague send"},
                 colleague_ctx,
                 upstream_never
               )

      # 2. Worker role in a sole-owner workspace must be refused without calling upstream
      worker_ctx = Map.put(env.ctx, :role, "worker")

      assert {:tool_result, {:tool_failure, _body, "worker_forbidden", "user_reportable", _, []}} =
               SalixMCP.SlackSendGuard.call(
                 scope,
                 binding,
                 "slack_send_message",
                 "mcp.my-slack.slack_send_message",
                 %{"channel_id" => "C0OPS1", "message" => "Worker send"},
                 worker_ctx,
                 upstream_never
               )

      # 3. Multi-owner workspace (sole_owner_user_id == :none) with human :provider_user routes to multi-owner guard
      {:ok, colleague} = Accounts.create_user(%{"email" => "#{unique("colleague")}@example.com"})

      {:ok, _} =
        %WorkspaceMembership{}
        |> WorkspaceMembership.changeset(%{
          workspace_id: env.ws.id,
          user_id: colleague["id"],
          role: "owner",
          status: "active"
        })
        |> Repo.insert()

      provider_user_origin = %{
        "provider" => "slack",
        "source_actor_type" => "user",
        "conversation_kind" => "channel",
        "conversation_id" => "C0SWARM",
        "source_message_id" => "1734160111.000100",
        "principal_ref" => %{
          "namespace" => "slack_user",
          "connect_id" => "cn_slack_swarm",
          "subject_id" => "U0HUMAN1"
        }
      }

      swarm_ctx =
        env.ctx
        |> Map.put(:acting, {:person, provider_user_origin, nil})
        |> Map.put(:trusted_origins, [provider_user_origin])

      assert {:ok, %{"status" => "completed", "content" => "swarm_sent"}} =
               SalixMCP.SlackSendGuard.call(
                 scope,
                 binding,
                 "slack_send_message",
                 "mcp.my-slack.slack_send_message",
                 %{"channel_id" => "C0SWARM", "message" => "Legit swarm send"},
                 swarm_ctx,
                 fn -> {:ok, %{"status" => "completed", "content" => "swarm_sent"}} end
               )

      # 4. Multi-owner workspace unattended schedule still returns human_requester_required
      owner_sched =
        SalixAgent.Principal.schedule_origin(
          "sched_swarm",
          SalixAgent.Principal.encode!({:comma_user, env.user["id"]})
        )

      assert is_map(owner_sched)

      swarm_sched_ctx =
        env.ctx
        |> Map.put(:acting, {:person, owner_sched, nil})
        |> Map.put(:trusted_origins, [owner_sched])

      assert {:tool_result,
              {:tool_failure, _body, "human_requester_required", "user_reportable", _, []}} =
               SalixMCP.SlackSendGuard.call(
                 scope,
                 binding,
                 "slack_send_message",
                 "mcp.my-slack.slack_send_message",
                 %{"channel_id" => "C0SWARM", "message" => "Unattended swarm schedule"},
                 swarm_sched_ctx,
                 upstream_never
               )
    end

    test "sole-owner SlackSendGuard with real adapter verifies owner agent_task records and rejects external/collaboration/task_request tasks and creator-less schedules" do
      env = setup_slack_owner_workspace!(alias: "slack")
      scope = %{tenant_id: env.tenant_id, group_id: env.group_id}
      op_id = "mcp.my-slack.slack_send_message"
      owner_principal = "comma_user|" <> env.user["id"]

      binding = %{
        "binding_id" => "mcpb_e2e_sched_mixed",
        "tenant_id" => env.tenant_id,
        "group_id" => env.group_id,
        "mcp_id" => SalixMCP.Builtins.slack_mcp_id(),
        "alias" => "my-slack"
      }

      prev_contracts = SystemsRuntime.get_env(:salix_im, :protected_source_ref_contracts)

      on_exit(fn ->
        if is_nil(prev_contracts),
          do: SystemsRuntime.delete_env(:salix_im, :protected_source_ref_contracts),
          else: SystemsRuntime.put_env(:salix_im, :protected_source_ref_contracts, prev_contracts)
      end)

      create_task! = fn attrs ->
        SystemsRuntime.put_env(:salix_im, :protected_source_ref_contracts, [])

        {:ok, conv} =
          SalixIM.ConversationServer.create_group_conversation(
            env.group_id,
            Map.merge(%{"kind" => "agent_task", "title" => "Task"}, attrs)
          )

        if is_nil(prev_contracts),
          do: SystemsRuntime.delete_env(:salix_im, :protected_source_ref_contracts),
          else: SystemsRuntime.put_env(:salix_im, :protected_source_ref_contracts, prev_contracts)

        conv["conversation_id"]
      end

      owner_task_id = create_task!.(%{"source_refs" => %{"ifc_requester" => owner_principal}})

      external_task_id =
        create_task!.(%{"source_refs" => %{"ifc_requester" => "provider_user|cn1|U_EXTERNAL"}})

      collab_task_id =
        create_task!.(%{
          "source_refs" => %{"ifc_requester" => owner_principal},
          "metadata" => %{"collaboration" => %{"host" => true}}
        })

      task_req_task_id =
        create_task!.(%{
          "source_refs" => %{"ifc_requester" => owner_principal},
          "metadata" => %{"task_request" => %{"id" => "tr_1"}}
        })

      FakeOpenApi.route("POST", "/api/conversations.info", %{
        "ok" => true,
        "channel" => %{"id" => "C0SCHED1", "name" => "sched-ops", "is_archived" => false}
      })

      FakeOpenApi.route("POST", "/api/chat.postMessage", %{
        "ok" => true,
        "channel" => "C0SCHED1",
        "ts" => "1734162000.000100"
      })

      owner_sched = SalixAgent.Principal.schedule_origin("sched_216", owner_principal)
      assert is_map(owner_sched)

      agent_task_origin = %{
        "provider" => "internal",
        "conversation_kind" => "agent_task",
        "source_actor_type" => "agent",
        "agent_group_id" => env.group_id,
        "conversation_id" => owner_task_id,
        "source_message_id" => "msg_worker_done_216"
      }

      # 1. Owner-created schedule + verified owner agent_task mixed batch (acting: :none), untrusted target -> confirmation card in home chat
      sched_mixed_ctx =
        env.ctx
        |> Map.put(:acting, :none)
        |> Map.put(:trusted_origins, [owner_sched, agent_task_origin])
        |> Map.put(:source_message_ids, ["schedule:sched_216:1734162000", "msg_worker_done_216"])

      {:tool_result, {raw_json, _events}} =
        SalixMCP.SlackSendGuard.call(
          scope,
          binding,
          "slack_send_message",
          op_id,
          %{
            "channel_id" => "C0SCHED1",
            "message" => "Daily report from verified owner schedule+task"
          },
          sched_mixed_ctx,
          fn -> flunk("must not bypass confirmation card") end
        )

      created = Jason.decode!(raw_json)
      req_id = created["request_id"]
      digest = created["content_sha256"]

      {:ok, stored_req} =
        SalixAgent.CapabilityRequests.get(env.group_id, req_id, env.tenant_id)

      assert stored_req["surface_ref"] == %{"conversation_id" => env.conv_id}

      # Owner approves card with trust_target: true -> sends and adds C0SCHED1 to allowlist
      approve_conn =
        authed_conn(
          :post,
          "/v1/comma/groups/#{env.group_id}/conversations/#{env.conv_id}/requests/#{req_id}/personal-im-send",
          env.user,
          env.session,
          %{"approved" => true, "trust_target" => true, "content_sha256" => digest}
        )
        |> AgentRequestEndpoints.answer_personal_im_send(env.group_id, env.conv_id, req_id)

      assert approve_conn.status == 200
      resp = Jason.decode!(approve_conn.resp_body)
      assert resp["outcome"] == "sent"
      assert resp["personal_im_send"]["message_id"] == "1734162000.000100"

      # 2. Owner home-chat + verified owner agent_task mixed batch, now-allowlisted target -> direct send + immutable audit
      [owner_origin] = env.ctx.trusted_origins

      seq_234_ctx =
        env.ctx
        |> Map.put(:tool_call_id, "tc_" <> unique("seq234"))
        |> Map.put(:acting, {:person, owner_origin, "msg_1"})
        |> Map.put(:trusted_origins, [owner_origin, agent_task_origin])
        |> Map.put(:source_message_ids, ["msg_1", "msg_worker_done_216"])

      {:tool_result, allowlisted_json} =
        SalixMCP.SlackSendGuard.call(
          scope,
          binding,
          "slack_send_message",
          op_id,
          %{"channel_id" => "C0SCHED1", "message" => "Follow-up from seq=234"},
          seq_234_ctx,
          fn -> flunk("must not fall back to upstream for allowlisted sole-owner send") end
        )

      allowlisted_resp = Jason.decode!(allowlisted_json)
      assert allowlisted_resp["status"] == "sent"
      assert allowlisted_resp["approval_mode"] == "allowlist"
      assert allowlisted_resp["message_id"] == "1734162000.000100"

      {:ok, audits} = PersonalIM.list_send_audits(env.user, env.session, env.group_id)

      assert Enum.any?(
               audits,
               &(&1["status"] == "sent" and &1["approval_mode"] == "allowlist" and
                   &1["target_id"] == "C0SCHED1")
             )

      # 3. Adversarial negative tests against real Postgres tasks (even though C0SCHED1 is now allowlisted!)
      posts_before = Enum.count(FakeOpenApi.requests(), &(&1.path == "/api/chat.postMessage"))

      upstream_never = fn ->
        flunk("upstream_call_fn must NEVER be called for blocked sole-owner sends")
      end

      for {bad_task_id, sid} <- [
            {external_task_id, "msg_ext_task"},
            {collab_task_id, "msg_collab_task"},
            {task_req_task_id, "msg_task_req"}
          ] do
        bad_origin = %{
          "provider" => "internal",
          "conversation_kind" => "agent_task",
          "source_actor_type" => "agent",
          "agent_group_id" => env.group_id,
          "conversation_id" => bad_task_id,
          "source_message_id" => sid
        }

        bad_ctx =
          env.ctx
          |> Map.put(:acting, {:source, bad_origin, sid})
          |> Map.put(:trusted_origins, [bad_origin])
          |> Map.put(:source_message_ids, [sid])

        assert {:tool_result,
                {:tool_failure, _body, "direct_owner_required", "user_reportable", _, []}} =
                 SalixMCP.SlackSendGuard.call(
                   scope,
                   binding,
                   "slack_send_message",
                   op_id,
                   %{"channel_id" => "C0SCHED1", "message" => "Blocked task escalation"},
                   bad_ctx,
                   upstream_never
                 )
      end

      # Creator-less schedule must also be refused even for allowlisted C0SCHED1
      creatorless_ctx =
        env.ctx
        |> Map.put(:acting, :none)
        |> Map.put(:trusted_origins, [])
        |> Map.put(:source_message_ids, ["schedule:unattributed"])

      assert {:tool_result,
              {:tool_failure, _body, "direct_owner_required", "user_reportable", _, []}} =
               SalixMCP.SlackSendGuard.call(
                 scope,
                 binding,
                 "slack_send_message",
                 op_id,
                 %{"channel_id" => "C0SCHED1", "message" => "Blocked creator-less schedule"},
                 creatorless_ctx,
                 upstream_never
               )

      assert Enum.count(FakeOpenApi.requests(), &(&1.path == "/api/chat.postMessage")) ==
               posts_before
    end

    test "SlackSendGuard confirmation card preserves MCP tool_name through approval" do
      env = setup_slack_owner_workspace!(alias: "slack")
      scope = %{tenant_id: env.tenant_id, group_id: env.group_id}
      op_id = "mcp.my-slack.slack_send_message"

      binding = %{
        "binding_id" => "mcpb_e2e_card",
        "tenant_id" => env.tenant_id,
        "group_id" => env.group_id,
        "mcp_id" => SalixMCP.Builtins.slack_mcp_id(),
        "alias" => "my-slack"
      }

      FakeOpenApi.route("POST", "/api/conversations.info", %{
        "ok" => true,
        "channel" => %{"id" => "C0MCPE2E", "name" => "mcp-ops", "is_archived" => false}
      })

      FakeOpenApi.route("POST", "/api/chat.postMessage", %{
        "ok" => true,
        "channel" => "C0MCPE2E",
        "ts" => "1734160777.000100"
      })

      {:tool_result, {raw_json, events}} =
        SalixMCP.SlackSendGuard.call(
          scope,
          binding,
          "slack_send_message",
          op_id,
          %{"channel_id" => "C0MCPE2E", "message" => "Approve via MCP card"},
          env.ctx,
          fn -> flunk("must not bypass confirmation card") end
        )

      created = Jason.decode!(raw_json)
      req_id = created["request_id"]
      digest = created["content_sha256"]

      started = Enum.find(events, &(&1["type"] == "async_tool_call_started"))
      assert started["tool_name"] == op_id
      assert started["tool_call_id"] == env.ctx.tool_call_id

      {:ok, stored_req} =
        SalixAgent.CapabilityRequests.get(env.group_id, req_id, env.tenant_id)

      assert SalixAgent.CapabilityRequests.tool_name_for_request(stored_req) == op_id

      approve_conn =
        authed_conn(
          :post,
          "/v1/comma/groups/#{env.group_id}/conversations/#{env.conv_id}/requests/#{req_id}/personal-im-send",
          env.user,
          env.session,
          %{"approved" => true, "trust_target" => false, "content_sha256" => digest}
        )
        |> AgentRequestEndpoints.answer_personal_im_send(env.group_id, env.conv_id, req_id)

      assert approve_conn.status == 200
      resp = Jason.decode!(approve_conn.resp_body)
      assert resp["outcome"] == "sent"
      assert resp["personal_im_send"]["message_id"] == "1734160777.000100"
    end

    test "P2-4: trusted_target_added returns false when 50-target cap is reached without failing send" do
      env = setup_slack_owner_workspace!(alias: "slack")

      for idx <- 1..50 do
        {:ok, _} =
          PersonalIM.add_trusted_target(env.ws.id, %{
            "provider" => "slack",
            "target_type" => "chat_id",
            "target_id" => "C0CAP#{idx}",
            "label" => "#cap-#{idx}"
          })
      end

      FakeOpenApi.route("POST", "/api/conversations.info", %{
        "ok" => true,
        "channel" => %{"id" => "C0CAP51", "name" => "cap-51", "is_archived" => false}
      })

      FakeOpenApi.route("POST", "/api/chat.postMessage", %{
        "ok" => true,
        "channel" => "C0CAP51",
        "ts" => "1734161999.000100"
      })

      {raw_json, _events} =
        PersonalIMSend.send_message(
          %{
            "provider" => "slack",
            "target_type" => "chat_id",
            "target_id" => "C0CAP51",
            "text" => "Target 51"
          },
          env.ctx
        )

      created = Jason.decode!(raw_json)
      req_id = created["request_id"]
      digest = created["content_sha256"]

      approve_conn =
        authed_conn(
          :post,
          "/v1/comma/groups/#{env.group_id}/conversations/#{env.conv_id}/requests/#{req_id}/personal-im-send",
          env.user,
          env.session,
          %{"approved" => true, "trust_target" => true, "content_sha256" => digest}
        )
        |> AgentRequestEndpoints.answer_personal_im_send(env.group_id, env.conv_id, req_id)

      assert approve_conn.status == 200
      resp = Jason.decode!(approve_conn.resp_body)
      assert resp["outcome"] == "sent"
      assert resp["personal_im_send"]["message_id"] == "1734161999.000100"

      {:ok, stored_req} =
        SalixAgent.CapabilityRequests.get(env.group_id, req_id, env.tenant_id)

      assert stored_req["response_payload"]["trusted_target_added"] == false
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

      assert prepared["allowlisted"] == true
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

      assert authed_conn(:get, "/settings", env.user, env.session)
             |> AgentRequestEndpoints.get_personal_im_settings(env.group_id)
             |> Map.fetch!(:status) == 403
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

    test "settings hidden and pre-deploy cards settle on personal workspace" do
      env = setup_owner_workspace!("feishu", kind: "standard")

      FakeOpenApi.route("GET", "/open-apis/im/v1/chats/oc_pers_1", %{
        "code" => 0,
        "data" => %{
          "chat_id" => "oc_pers_1",
          "name" => "Personal Room",
          "chat_status" => "normal"
        }
      })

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

      assert authed_conn(:get, "/settings", env.user, env.session)
             |> AgentRequestEndpoints.get_personal_im_settings(env.group_id)
             |> Map.fetch!(:status) == 403

      assert authed_conn(:put, "/settings", env.user, env.session, %{"attribution_locale" => "en"})
             |> AgentRequestEndpoints.update_personal_im_settings(env.group_id)
             |> Map.fetch!(:status) == 403

      assert authed_conn(:delete, "/trusted-targets", env.user, env.session, %{
               "provider" => "feishu",
               "target_type" => "chat_id",
               "target_id" => "oc_pers_1"
             })
             |> AgentRequestEndpoints.delete_personal_im_trusted_target(env.group_id)
             |> Map.fetch!(:status) == 403

      assert authed_conn(:get, "/audits", env.user, env.session)
             |> AgentRequestEndpoints.list_personal_im_audits(env.group_id)
             |> Map.fetch!(:status) == 403

      # 5. Pre-deploy pending confirmation cards on a personal workspace can still be approved and declined
      attr_text = PersonalIM.attribution_text("en")

      for outcome_action <- [:approve, :decline] do
        tool_call_id = "tc_" <> unique("predeploy_#{outcome_action}")
        predeploy_text = "Pre-deploy card #{outcome_action}"

        predeploy_spec =
          prepared
          |> Map.put_new("owner_principal", "comma_user|" <> env.user["id"])
          |> Map.merge(%{
            "text" => predeploy_text,
            "attribution_applied" => true,
            "attribution_text" => attr_text
          })

        predeploy_digest =
          PersonalIM.content_sha256(%{
            "provider" => predeploy_spec["provider"],
            "sender_open_id" => predeploy_spec["sender_open_id"],
            "target_type" => predeploy_spec["target_type"],
            "target_id" => predeploy_spec["target_id"],
            "reply_to_message_id" => predeploy_spec["reply_to_message_id"],
            "reply_in_thread" => predeploy_spec["reply_in_thread"] == true,
            "text" => predeploy_text,
            "attribution_applied" => true,
            "attribution_text" => attr_text
          })

        send_spec = Map.put(predeploy_spec, "content_sha256", predeploy_digest)

        {:ok, req} =
          SalixAgent.CapabilityRequests.create_capability_request(%{
            "tenant_id" => env.tenant_id,
            "group_id" => env.group_id,
            "source_agent_id" => env.ctx.agent_id,
            "source_session_id" => env.ctx.session_id,
            "tool_call_id" => tool_call_id,
            "request_type" => "personal_im_send",
            "surface_kind" => "conversation",
            "surface_ref" => %{"conversation_id" => env.conv_id},
            "expires_at" => div(SystemsClock.system_time(:millisecond), 1000) + 600,
            "request_payload" => %{"personal_im_send" => send_spec}
          })

        body =
          case outcome_action do
            :approve ->
              %{"approved" => true, "content_sha256" => predeploy_digest}

            :decline ->
              %{"approved" => false}
          end

        conn =
          authed_conn(:post, "/personal-im-send", env.user, env.session, body)
          |> AgentRequestEndpoints.answer_personal_im_send(
            env.group_id,
            env.conv_id,
            req["request_id"]
          )

        assert conn.status == 200
        expected_outcome = if outcome_action == :approve, do: "sent", else: "declined"
        assert Jason.decode!(conn.resp_body)["outcome"] == expected_outcome

        if outcome_action == :approve do
          last_post =
            FakeOpenApi.requests()
            |> Enum.filter(&(&1.method == "POST" and &1.path == "/open-apis/im/v1/messages"))
            |> List.last()

          assert last_post
          sent_content = Jason.decode!(last_post.body["content"])
          assert sent_content["text"] =~ predeploy_text
          assert sent_content["text"] =~ attr_text
        end
      end
    end
  end
end
