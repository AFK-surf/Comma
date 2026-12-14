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

      Agent.update(__MODULE__, fn state ->
        req = %{
          method: conn.method,
          path: conn.request_path,
          query: URI.decode_query(conn.query_string),
          body: if(raw == "", do: nil, else: Jason.decode!(raw)),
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
    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)
    prev_port = SystemsRuntime.get_env(:salix_agent, :personal_im_send_mod)
    prev_enabled = SystemsRuntime.get_env(:salix_agent, :personal_im_send_enabled)

    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, base_url <> "/open-apis")
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, base_url <> "/open-apis")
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
    kind = Keyword.get(opts, :kind, "standard")
    org_id = Keyword.get(opts, :org_id)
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
end
