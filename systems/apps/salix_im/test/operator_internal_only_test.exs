defmodule SalixIM.OperatorInternalOnlyTest do
  @moduledoc """
  Deterministic contract tests for AI colleague (`operator` Group) audience
  gates: mixed/external groups allowed, external 1:1 DMs and guest senders
  blocked across inbound, group triage, outbound (`Provider.call_api`),
  `ConversationDelivery`, `OperationRegistry` exhaustiveness, missing Group
  fail-closed, and ordinary Swarm zero-audience-read fast path.
  """

  use SystemsClock.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.SalixIM.LarkSuiteProgressCard"]

  alias SalixIM.{
    GroupTriage,
    LarkSuiteInboundGate,
    OperatorAudience,
    Provider,
    ProviderConnects,
    ProviderHTTP,
    ProviderReceipts,
    WeComInbound
  }

  alias SalixIM.GroupTriage.Worker, as: TriageWorker
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{AgentPGStore, CasRecord, Keys, Repo}
  alias SalixStore.SlackGroupTriage, as: SlackTriageStore

  defmodule FakeSlackApi do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> %{routes: %{}, calls: []} end, name: __MODULE__)

    def route(method, fun), do: Agent.update(__MODULE__, &put_in(&1.routes[method], fun))

    def calls(method),
      do:
        Agent.get(__MODULE__, fn s ->
          s.calls |> Enum.reverse() |> Enum.filter(&(elem(&1, 0) == method))
        end)

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      method = conn.request_path |> String.split("/") |> List.last()

      params =
        case get_req_header(conn, "content-type") do
          ["application/json" <> _] -> Jason.decode!(raw)
          _ -> URI.decode_query(raw)
        end

      Agent.update(__MODULE__, &%{&1 | calls: [{method, params} | &1.calls]})
      fun = Agent.get(__MODULE__, &Map.get(&1.routes, method))

      {status, body} =
        case fun && fun.(params) do
          {:http, code, payload} -> {code, payload}
          %{} = payload -> {200, payload}
          nil -> {200, %{"ok" => false, "error" => "unmocked_#{method}"}}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
    end
  end

  defmodule FakeFeishuApi do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> %{handler: nil, calls: []} end, name: __MODULE__)

    def set_handler(fun), do: Agent.update(__MODULE__, &%{&1 | handler: fun, calls: []})
    def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))
    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      conn = Plug.Conn.fetch_query_params(conn)

      req =
        {conn.method, conn.request_path, conn.query_params,
         if(raw == "", do: %{}, else: Jason.decode!(raw))}

      Agent.update(__MODULE__, &%{&1 | calls: [req | &1.calls]})
      handler = Agent.get(__MODULE__, & &1.handler)

      resp =
        cond do
          String.ends_with?(conn.request_path, "/auth/v3/tenant_access_token/internal") ->
            %{"code" => 0, "tenant_access_token" => "t-test", "expire" => 7200}

          is_function(handler, 1) ->
            handler.(req)

          true ->
            %{"code" => 0, "data" => %{}}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(resp))
    end
  end

  for {mod, voice} <- [{RouterVoice, :router}, {TriageVoice, :triage}, {OperatorVoice, :operator}] do
    defmodule mod do
      @moduledoc false
      def triage_voice(_group_id), do: {:ok, unquote(voice)}
      def swarm_paused?(_group_id), do: {:ok, false}
    end
  end

  defmodule ProgressActivity do
    @moduledoc false
    use Agent
    @behaviour SalixIM.Ports.SessionActivity

    def start_link(_opts),
      do: Agent.start_link(fn -> %{snapshot: %{"state" => "stopped"}} end, name: __MODULE__)

    def put(snapshot), do: Agent.update(__MODULE__, &Map.put(&1, :snapshot, snapshot))

    @impl true
    def get(_agent_id, _session_id), do: {:ok, Agent.get(__MODULE__, & &1.snapshot)}

    @impl true
    def subscribe(_agent_id, _session_id), do: :ok

    @impl true
    def unsubscribe(_agent_id, _session_id), do: :ok
  end

  setup do
    {:ok, _} = Application.ensure_all_started(:req)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    Repo.query!(
      "TRUNCATE triage_channel_context_entries, lark_suite_triage_batches, slack_group_triage_sources, slack_group_triage_chats, slack_group_triage_batches, slack_group_triage_tenants"
    )

    keys = [:slack_api_base_url, :feishu_api_base_url, :lark_api_base_url]
    previous = for key <- keys, do: {key, SystemsRuntime.get_env(:salix_im, key)}

    start_supervised!(FakeSlackApi)
    start_supervised!(FakeFeishuApi)

    slack_port = BanditServer.start_plug!(FakeSlackApi)
    feishu_port = BanditServer.start_plug!(FakeFeishuApi)

    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{slack_port}/api")

    SystemsRuntime.put_env(
      :salix_im,
      :feishu_api_base_url,
      "http://127.0.0.1:#{feishu_port}/open-apis"
    )

    SystemsRuntime.put_env(
      :salix_im,
      :lark_api_base_url,
      "http://127.0.0.1:#{feishu_port}/open-apis"
    )

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> SystemsRuntime.delete_env(:salix_im, key)
        {key, value} -> SystemsRuntime.put_env(:salix_im, key, value)
      end)
    end)

    :ok
  end

  defp seed_group_and_router(opts) do
    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant)
    router_agent_id = SalixStore.Ids.new_agent_id(group_id)

    group_rec =
      %{
        "tenant_id" => tenant,
        "group_id" => group_id,
        "router_agent_id" => router_agent_id,
        "router_conversation_id" => "cnv1_router_#{suffix}",
        "name" => "Test Group"
      }
      |> then(
        &if(Keyword.get(opts, :operator, true), do: Map.put(&1, "operator", true), else: &1)
      )

    {:ok, _} = CasRecord.create(Keys.ctl_group(group_id), group_rec)

    {:ok, _} =
      AgentPGStore.create(router_agent_id, to_string(node()), SalixAgent.State, %{
        "agent_id" => router_agent_id,
        "tenant_id" => tenant,
        "group_id" => group_id,
        "role" => "router",
        "router_session_id" => "ses1_router_#{suffix}",
        "heartbeat_schedule_id" => "sch1_hb_#{suffix}"
      })

    %{tenant_id: tenant, group_id: group_id, router_agent_id: router_agent_id, group: group_rec}
  end

  defp seed_slack_connect(ctx, extra \\ %{}) do
    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    connect_id = "con_slack_#{suffix}"

    connect =
      Map.merge(
        %{
          "provider" => "slack",
          "tenant_id" => ctx.tenant_id,
          "group_id" => ctx.group_id,
          "connect_id" => connect_id,
          "connect_generation" => 1,
          "workspace_id" => "T0INT",
          "enterprise_id" => "E0GRID",
          "bot_token" => "xoxb-test",
          "bot_user_id" => "U0BOT",
          "app_id" => "A0APP",
          "signing_secret" => "sec",
          "status" => "connected",
          "enabled" => true
        },
        extra
      )

    {:ok, _} = CasRecord.create(Keys.ctl_im_connect(ctx.group_id, connect_id), connect)
    connect
  end

  defp seed_feishu_connect(ctx, provider) do
    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    connect_id = "con_#{provider}_#{suffix}"

    connect = %{
      "provider" => provider,
      "tenant_id" => ctx.tenant_id,
      "group_id" => ctx.group_id,
      "connect_id" => connect_id,
      "app_id" => "cli_#{suffix}",
      "app_secret" => "sec",
      "tenant_key" => "tk_internal",
      "bot_open_id" => "ou_bot",
      "status" => "connected",
      "enabled" => true
    }

    {:ok, _} = CasRecord.create(Keys.ctl_im_connect(ctx.group_id, connect_id), connect)
    connect
  end

  defp seed_simple_connect(ctx, provider, extra \\ %{}) do
    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    connect_id = "con_#{provider}_#{suffix}"

    connect =
      Map.merge(
        %{
          "provider" => provider,
          "tenant_id" => ctx.tenant_id,
          "group_id" => ctx.group_id,
          "connect_id" => connect_id,
          "status" => "connected",
          "enabled" => true
        },
        extra
      )

    {:ok, _} = CasRecord.create(Keys.ctl_im_connect(ctx.group_id, connect_id), connect)
    connect
  end

  defp route_slack_users do
    FakeSlackApi.route("users.info", fn
      %{"user" => id} when id in ["U_EMP", "U001"] ->
        %{"ok" => true, "user" => %{"id" => id, "team_id" => "T0INT"}}

      %{"user" => id} when id in ["U_GUEST", "U0GUEST"] ->
        %{
          "ok" => true,
          "user" => %{"id" => id, "team_id" => "T0INT", "is_ultra_restricted" => true}
        }
    end)
  end

  defp feishu_envelope(sender_id, sender_tenant, chat_type, msg_id) do
    %{
      "header" => %{"event_type" => "im.message.receive_v1", "tenant_key" => "tk_internal"},
      "event" => %{
        "sender" => %{"sender_id" => sender_id, "tenant_key" => sender_tenant},
        "message" => %{"chat_id" => "oc_chat", "chat_type" => chat_type, "message_id" => msg_id}
      }
    }
  end

  describe "Slack channel, DM, MPIM, and Feishu/Lark classification" do
    test "Slack channels pass without member scan; DM/MPIM verify live and fail closed on 429" do
      connect = seed_group_and_router(operator: true) |> seed_slack_connect()
      route_slack_users()

      FakeSlackApi.route("conversations.info", fn
        %{"channel" => "C_MIX"} ->
          %{
            "ok" => true,
            "channel" => %{"id" => "C_MIX", "is_channel" => true, "is_ext_shared" => true}
          }

        %{"channel" => "D_INT"} ->
          %{"ok" => true, "channel" => %{"id" => "D_INT", "is_im" => true, "user" => "U_EMP"}}

        %{"channel" => "D_GUEST"} ->
          %{"ok" => true, "channel" => %{"id" => "D_GUEST", "is_im" => true, "user" => "U_GUEST"}}

        %{"channel" => "G_MPIM"} ->
          %{"ok" => true, "channel" => %{"id" => "G_MPIM", "is_group" => true, "is_mpim" => true}}

        %{"channel" => "C_FAIL"} ->
          {:http, 429, %{"ok" => false, "error" => "ratelimited"}}
      end)

      FakeSlackApi.route("conversations.members", fn _ ->
        %{
          "ok" => true,
          "members" => ["U_EMP", "U_GUEST"],
          "response_metadata" => %{"next_cursor" => ""}
        }
      end)

      assert OperatorAudience.classify_conversation(connect, "C_MIX") == :internal_only
      assert FakeSlackApi.calls("conversations.members") == []
      assert OperatorAudience.classify_conversation(connect, "D_INT") == :internal_only
      assert OperatorAudience.classify_conversation(connect, "D_GUEST") == :external
      assert OperatorAudience.classify_conversation(connect, "G_MPIM") == :external
      assert OperatorAudience.classify_conversation(connect, "C_FAIL") == :unknown

      FakeSlackApi.route("users.info", fn _ ->
        {:http, 429, %{"ok" => false, "error" => "ratelimited"}}
      end)

      assert OperatorAudience.classify_conversation(connect, "D_INT") == :unknown
    end
  end

  describe "Inbound hard gate" do
    test "Slack admits internal sender in mixed channel without conversations.info, rejects guest/webhook, skips ordinary Swarm" do
      op_ctx = seed_group_and_router(operator: true)
      op_connect = seed_slack_connect(op_ctx)
      route_slack_users()

      internal = %{
        "provider" => "slack",
        "connect_id" => op_connect["connect_id"],
        "channel_id" => "C_MIX",
        "user_id" => "U_EMP"
      }

      assert :ok == OperatorAudience.admit_inbound(op_ctx.group, internal, "im_provider:slack:1")
      assert FakeSlackApi.calls("conversations.info") == []

      guest = Map.put(internal, "user_id", "U_GUEST")

      assert {:error, {:ignored, :external_chat}} =
               ProviderConnects.enqueue_group_router_im_provider_message(
                 op_ctx.group_id,
                 "hi",
                 guest,
                 "im_provider:slack:2"
               )

      webhook = Map.merge(internal, %{"app_authored" => true, "user_id" => ""})

      assert {:error, {:ignored, :audience_unknown}} =
               OperatorAudience.admit_inbound(op_ctx.group, webhook, "im_provider:slack:3")

      normal_ctx = seed_group_and_router(operator: false)
      normal_connect = seed_slack_connect(normal_ctx)

      assert :ok ==
               OperatorAudience.admit_inbound(
                 normal_ctx.group,
                 Map.put(guest, "connect_id", normal_connect["connect_id"]),
                 "im_provider:slack:4"
               )
    end

    test "Feishu and Lark admit internal employee in group/DM and block external tenant or inactive/missing sender" do
      for provider <- ~w(feishu lark) do
        connect = seed_group_and_router(operator: true) |> seed_feishu_connect(provider)

        FakeFeishuApi.set_handler(fn
          {"GET", "/open-apis/contact/v3/users/ou_emp", _, _} ->
            %{
              "code" => 0,
              "data" => %{
                "user" => %{
                  "open_id" => "ou_emp",
                  "status" => %{"is_activated" => true, "is_frozen" => false}
                }
              }
            }

          {"GET", "/open-apis/contact/v3/users/ou_resigned", _, _} ->
            %{
              "code" => 0,
              "data" => %{
                "user" => %{
                  "open_id" => "ou_resigned",
                  "status" => %{"is_activated" => true, "is_resigned" => true}
                }
              }
            }

          {"GET", "/open-apis/contact/v3/users/" <> _, _, _} ->
            %{"code" => 41050, "msg" => "user not found"}
        end)

        assert :allow =
                 LarkSuiteInboundGate.admit(
                   provider,
                   connect,
                   feishu_envelope(%{"open_id" => "ou_emp"}, "tk_internal", "group", "om_1")
                 )

        assert :allow =
                 LarkSuiteInboundGate.admit(
                   provider,
                   connect,
                   feishu_envelope(%{"open_id" => "ou_emp"}, "tk_internal", "p2p", "om_2")
                 )

        assert {:deny, :external_chat} =
                 LarkSuiteInboundGate.admit(
                   provider,
                   connect,
                   feishu_envelope(%{"open_id" => "ou_out"}, "tk_other", "group", "om_3")
                 )

        assert {:deny, :audience_unknown} =
                 LarkSuiteInboundGate.admit(
                   provider,
                   connect,
                   feishu_envelope(%{"open_id" => "ou_resigned"}, "tk_internal", "group", "om_4")
                 )

        assert {:deny, :audience_unknown} =
                 LarkSuiteInboundGate.admit(
                   provider,
                   connect,
                   feishu_envelope(%{}, "tk_internal", "group", "om_5")
                 )
      end
    end

    test "WeCom, Telegram, and WeChat operator inbound reject cleanly while advancing receipts" do
      op_ctx = seed_group_and_router(operator: true)

      wecom = seed_simple_connect(op_ctx, "wecom")

      assert :ok ==
               WeComInbound.handle_frame(wecom, %{
                 "cmd" => "aibot_msg_callback",
                 "headers" => %{"req_id" => "req_1"},
                 "body" => %{
                   "msgid" => "wm_1",
                   "chattype" => "group",
                   "chatid" => "wc_1",
                   "from" => %{"userid" => "u_1"},
                   "msgtype" => "text",
                   "text" => %{"content" => "hi"}
                 }
               })

      tg =
        seed_simple_connect(op_ctx, "telegram", %{
          "bot_token" => "123:abc",
          "bot_username" => "testbot",
          "allowed_chat_ids" => ["-1001"]
        })

      assert {:error, {:ignored, :audience_unknown}} =
               ProviderHTTP.handle_telegram_update(tg, %{
                 "update_id" => 9001,
                 "message" => %{
                   "message_id" => 42,
                   "date" => 1_700_000_000,
                   "chat" => %{"id" => -1001, "type" => "supergroup", "title" => "Ops"},
                   "from" => %{"id" => 777, "is_bot" => false, "first_name" => "Alice"},
                   "text" => "@testbot hi"
                 }
               })

      assert {:ok, false} == ProviderReceipts.record_telegram(tg["connect_id"], "9001")

      wx =
        seed_simple_connect(op_ctx, "wechat", %{"account_id" => "wx_1", "bot_token" => "wx-tok"})

      wx_msg = %{
        "message_id" => "wx_msg_1",
        "from_user_id" => "wx_u_1",
        "create_time_ms" => 1_700_000_000_000,
        "item_list" => [%{"type" => 1, "text_item" => %{"text" => "hi"}}]
      }

      assert {:error, {:ignored, :audience_unknown}} =
               ProviderHTTP.handle_wechat_update(wx, wx_msg)

      assert {:ok, :duplicate} == ProviderHTTP.handle_wechat_update(wx, wx_msg)
    end
  end

  describe "Group triage full-CMFT (:router voice) operator gate" do
    test "hands off internal sender in mixed channel, silences guest, and leaves ordinary Swarm unaffected" do
      owner = SystemsRuntime.Proc.self()
      route_slack_users()

      handoff = fn group_id, _content, _metadata, _source_id, _opts ->
        SystemsRuntime.Proc.send(owner, {:cmft_handoff, group_id})
        {:ok, :queued}
      end

      watch = fn ctx, connect ->
        {:ok, _} =
          SlackTriageStore.upsert_source(%{
            tenant_id: ctx.tenant_id,
            provider: "slack",
            connect_id: connect["connect_id"],
            group_id: ctx.group_id,
            router_agent_id: ctx.router_agent_id,
            enabled: true
          })

        {:ok, _} =
          SlackTriageStore.add_or_enable_chat(%{
            tenant_id: ctx.tenant_id,
            provider: "slack",
            connect_id: connect["connect_id"],
            group_id: ctx.group_id,
            chat_id: "C_CMFT",
            chat_name: "ext"
          })
      end

      op_ctx = seed_group_and_router(operator: true)
      op_connect = seed_slack_connect(op_ctx)
      watch.(op_ctx, op_connect)
      now_s = div(SystemsClock.system_time(:millisecond), 1_000)
      future = DateTime.add(SystemsClock.utc_now(), 60, :second)

      :ok =
        GroupTriage.Slack.observe_slack(op_connect, %{
          "type" => "message",
          "channel_type" => "channel",
          "channel" => "C_CMFT",
          "ts" => "#{now_s}.000100",
          "user" => "U0GUEST",
          "text" => "guest"
        })

      assert [{batch_id, "applied"}] =
               TriageWorker.process_once(
                 now: future,
                 voice_port: RouterVoice,
                 router_handoff: handoff
               )

      assert [["silence", "external_chat"]] =
               Repo.query!(
                 "SELECT decision_kind, reason_code FROM slack_group_triage_batches WHERE id = $1",
                 [batch_id]
               ).rows

      refute_received {:cmft_handoff, _}

      :ok =
        GroupTriage.Slack.observe_slack(op_connect, %{
          "type" => "message",
          "channel_type" => "channel",
          "channel" => "C_CMFT",
          "ts" => "#{now_s + 1}.000100",
          "user" => "U001",
          "text" => "emp"
        })

      assert [{_, "applied"}] =
               TriageWorker.process_once(
                 now: future,
                 voice_port: RouterVoice,
                 router_handoff: handoff
               )

      op_group_id = op_ctx.group_id
      assert_received {:cmft_handoff, ^op_group_id}

      # The intake gate can silence a full-CMFT operator batch without a durable memory check.
      :ok =
        GroupTriage.Slack.observe_slack(op_connect, %{
          "type" => "message",
          "channel_type" => "channel",
          "channel" => "C_CMFT",
          "ts" => "#{now_s + 1}.000200",
          "user" => "U001",
          "text" => "emp peer chatter"
        })

      assert [{silenced_op_id, "applied"}] =
               TriageWorker.process_once(
                 now: future,
                 voice_port: RouterVoice,
                 router_handoff: handoff,
                 intake_gate: fn _req, _id -> {:silence, "no_useful_addition"} end
               )

      assert [["silence", "no_useful_addition"]] =
               Repo.query!(
                 "SELECT decision_kind, reason_code FROM slack_group_triage_batches WHERE id = $1",
                 [silenced_op_id]
               ).rows

      refute_received {:cmft_handoff, _}

      norm_ctx = seed_group_and_router(operator: false)
      norm_connect = seed_slack_connect(norm_ctx)
      watch.(norm_ctx, norm_connect)

      :ok =
        GroupTriage.Slack.observe_slack(norm_connect, %{
          "type" => "message",
          "channel_type" => "channel",
          "channel" => "C_CMFT",
          "ts" => "#{now_s + 2}.000100",
          "user" => "U0GUEST",
          "text" => "normal"
        })

      assert [{_, "applied"}] =
               TriageWorker.process_once(
                 now: future,
                 voice_port: RouterVoice,
                 router_handoff: handoff
               )

      norm_group_id = norm_ctx.group_id
      assert_received {:cmft_handoff, ^norm_group_id}
    end
  end

  describe "Outbound hard gate and OperationRegistry exhaustiveness" do
    test "Slack allows mixed channel writes, blocks external DM/MPIM/send_dm/invite_users; ordinary Swarm unaffected" do
      op_ctx = seed_group_and_router(operator: true)
      connect = seed_slack_connect(op_ctx)
      route_slack_users()

      FakeSlackApi.route("conversations.info", fn
        %{"channel" => "C_EXT"} ->
          %{
            "ok" => true,
            "channel" => %{"id" => "C_EXT", "is_channel" => true, "is_ext_shared" => true}
          }

        %{"channel" => "C_INT"} ->
          %{
            "ok" => true,
            "channel" => %{"id" => "C_INT", "is_channel" => true, "is_ext_shared" => false}
          }

        %{"channel" => "D_GUEST"} ->
          %{"ok" => true, "channel" => %{"id" => "D_GUEST", "is_im" => true, "user" => "U_GUEST"}}

        %{"channel" => "G_MPIM"} ->
          %{"ok" => true, "channel" => %{"id" => "G_MPIM", "is_group" => true, "is_mpim" => true}}
      end)

      FakeSlackApi.route("conversations.members", fn _ ->
        %{
          "ok" => true,
          "members" => ["U_EMP", "U_GUEST"],
          "response_metadata" => %{"next_cursor" => ""}
        }
      end)

      FakeSlackApi.route("chat.postMessage", fn %{"channel" => ch} ->
        %{"ok" => true, "channel" => ch, "ts" => "1700000001.000100"}
      end)

      for {api, params} <- [
            {"slack.post_message", %{"channel" => "D_GUEST", "text" => "dm"}},
            {"slack.post_message", %{"channel" => "G_MPIM", "text" => "mpim"}},
            {"slack.send_dm", %{"user_id" => "U_GUEST", "recipient" => "guest", "text" => "hi"}},
            {"slack.invite_users", %{"channel" => "C_INT", "users" => "U_EMP,U_GUEST"}}
          ] do
        assert {:error, :external_chat} =
                 Provider.call_api(op_ctx.router_agent_id, "slack", api, %{
                   "connect_id" => connect["connect_id"],
                   "params" => params
                 })
      end

      assert FakeSlackApi.calls("chat.postMessage") == []

      assert {:ok, %{"channel" => "C_EXT"}} =
               Provider.call_api(op_ctx.router_agent_id, "slack", "slack.post_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"channel" => "C_EXT", "text" => "ok"}
               })

      norm_ctx = seed_group_and_router(operator: false)
      norm_connect = seed_slack_connect(norm_ctx)

      assert {:ok, _} =
               Provider.call_api(norm_ctx.router_agent_id, "slack", "slack.post_message", %{
                 "connect_id" => norm_connect["connect_id"],
                 "params" => %{"channel" => "D_GUEST", "text" => "ok"}
               })
    end

    test "Feishu allows mixed groups and active users, blocks external p2p DMs and empty status; WeCom/Voice fail closed" do
      op_ctx = seed_group_and_router(operator: true)
      connect = seed_feishu_connect(op_ctx, "feishu")

      FakeFeishuApi.set_handler(fn
        {"GET", "/open-apis/im/v1/chats/oc_ext_dm", _, _} ->
          %{
            "code" => 0,
            "data" => %{"chat_id" => "oc_ext_dm", "external" => true, "chat_mode" => "p2p"}
          }

        {"GET", "/open-apis/im/v1/chats/oc_ext_grp", _, _} ->
          %{
            "code" => 0,
            "data" => %{"chat_id" => "oc_ext_grp", "external" => true, "chat_mode" => "group"}
          }

        {"GET", "/open-apis/contact/v3/users/ou_empty", _, _} ->
          %{"code" => 0, "data" => %{"user" => %{"open_id" => "ou_empty", "status" => %{}}}}

        {"POST", "/open-apis/im/v1/messages", _, _} ->
          %{"code" => 0, "data" => %{"message_id" => "om_sent"}}
      end)

      assert {:error, :external_chat} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.send_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"chat_id" => "oc_ext_dm", "text" => "hi"}
               })

      assert {:error, :audience_unknown} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.send_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"user_id" => "ou_empty", "text" => "hi"}
               })

      assert {:ok, _} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.send_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"chat_id" => "oc_ext_grp", "text" => "hi"}
               })

      wecom = seed_simple_connect(op_ctx, "wecom")
      voice = seed_simple_connect(op_ctx, "voice")

      assert {:error, :audience_unknown} =
               Provider.call_api(op_ctx.router_agent_id, "wecom", "wecom.send_message", %{
                 "connect_id" => wecom["connect_id"],
                 "params" => %{"chat_id" => "group:wc1", "text" => "hi"}
               })

      assert {:error, :audience_unknown} =
               Provider.call_api(op_ctx.router_agent_id, "voice", "voice.say", %{
                 "connect_id" => voice["connect_id"],
                 "params" => %{"call_id" => "c1", "text" => "hi"}
               })
    end

    test "every non-read Slack, Feishu, and Lark operation in OperationRegistry and Lark.Manual is classified" do
      slack_ops =
        SalixIM.Provider.OperationRegistry.manual_api_entries("slack")
        |> Enum.reject(&(&1["safety"] == "read"))
        |> Enum.map(& &1["name"])

      feishu_ops =
        SalixIM.Provider.OperationRegistry.manual_api_entries("feishu")
        |> Enum.reject(&(&1["safety"] == "read"))
        |> Enum.map(& &1["name"])

      %{"apis" => lark_apis} = SalixIM.Provider.Lark.Manual.manual()
      lark_ops = lark_apis |> Enum.reject(&(&1["safety"] == "read")) |> Enum.map(& &1["name"])

      assert slack_ops != [] and feishu_ops != [] and lark_ops != []

      for {provider, ops} <- [{"slack", slack_ops}, {"feishu", feishu_ops}, {"lark", lark_ops}],
          api <- ops do
        assert OperatorAudience.outbound_operation_classified?(provider, api),
               "Unclassified non-read #{provider} operation in OperatorAudience: #{api}"
      end
    end
  end

  describe "ConversationDelivery and ordinary Swarm fast path" do
    test "blocks external 1:1 DMs and QQ/Telegram for operator Groups; ordinary Swarm skips audience reads" do
      op_ctx = seed_group_and_router(operator: true)
      slack_connect = seed_slack_connect(op_ctx)
      feishu_connect = seed_feishu_connect(op_ctx, "feishu")
      lark_connect = seed_feishu_connect(op_ctx, "lark")
      route_slack_users()

      FakeSlackApi.route("conversations.info", fn
        %{"channel" => "D_EXT"} ->
          %{"ok" => true, "channel" => %{"id" => "D_EXT", "is_im" => true, "user" => "U_GUEST"}}

        %{"channel" => "C_MIX"} ->
          %{
            "ok" => true,
            "channel" => %{"id" => "C_MIX", "is_channel" => true, "is_ext_shared" => true}
          }
      end)

      assert {:error, :external_chat, false} =
               SalixIM.ConversationDelivery.deliver(%{
                 "participant_actor_type" => "provider",
                 "agent_group_id" => op_ctx.group_id,
                 "conversation_id" => "cnv1_s",
                 "message_id" => "msg_s",
                 "participant_provider" => "slack",
                 "participant_payload" => %{
                   "projection" => "slack_task_card",
                   "connect_id" => slack_connect["connect_id"],
                   "channel_id" => "D_EXT",
                   "thread_ts" => "1.0",
                   "card_message_ts" => "2.0",
                   "task_id" => "t1"
                 }
               })

      assert :ok ==
               OperatorAudience.authorize_delivery(op_ctx.group_id, slack_connect, "slack", %{
                 "channel_id" => "C_MIX"
               })

      FakeFeishuApi.set_handler(fn
        {"GET", "/open-apis/im/v1/chats/oc_ext_dm", _, _} ->
          %{
            "code" => 0,
            "data" => %{"chat_id" => "oc_ext_dm", "external" => true, "chat_mode" => "p2p"}
          }

        {"GET", "/open-apis/im/v1/chats/oc_mix", _, _} ->
          %{
            "code" => 0,
            "data" => %{"chat_id" => "oc_mix", "external" => true, "chat_mode" => "group"}
          }
      end)

      for {provider, connect, kind} <- [
            {"feishu", feishu_connect, SalixIM.FeishuTaskCard.kind()},
            {"lark", lark_connect, SalixIM.LarkTaskCard.kind()}
          ] do
        assert {:error, :external_chat, false} =
                 SalixIM.ConversationDelivery.deliver(%{
                   "participant_actor_type" => "provider",
                   "agent_group_id" => op_ctx.group_id,
                   "conversation_id" => "cnv1_#{provider}",
                   "message_id" => "msg_#{provider}",
                   "participant_provider" => provider,
                   "participant_payload" => %{
                     "projection" => kind,
                     "connect_id" => connect["connect_id"],
                     "chat_id" => "oc_ext_dm",
                     "source_message_id" => "om_1",
                     "card_message_id" => "om_2",
                     "task_id" => "t1"
                   }
                 })

        assert :ok ==
                 OperatorAudience.authorize_delivery(op_ctx.group_id, connect, provider, %{
                   "chat_id" => "oc_mix"
                 })
      end

      qq = seed_simple_connect(op_ctx, "qq", %{"app_id" => "qq_1"})
      tg = seed_simple_connect(op_ctx, "telegram", %{"bot_token" => "tg_tok"})

      assert {:error, :audience_unknown, false} =
               SalixIM.ConversationDelivery.deliver(%{
                 "participant_actor_type" => "provider",
                 "agent_group_id" => op_ctx.group_id,
                 "participant_provider" => "qq",
                 "participant_payload" => %{"connect_id" => qq["connect_id"], "chat_id" => "q_1"}
               })

      assert {:error, :audience_unknown, false} =
               SalixIM.ConversationDelivery.deliver(%{
                 "participant_actor_type" => "provider",
                 "agent_group_id" => op_ctx.group_id,
                 "participant_provider" => "telegram",
                 "participant_payload" => %{"connect_id" => tg["connect_id"], "chat_id" => "100"},
                 "message_content" => "hi"
               })

      # Ordinary Swarm skips audience reads completely.
      plain_ctx = seed_group_and_router(operator: false)
      plain_connect = seed_slack_connect(plain_ctx)
      before_info = length(FakeSlackApi.calls("conversations.info"))
      before_members = length(FakeSlackApi.calls("conversations.members"))
      before_users = length(FakeSlackApi.calls("users.info"))

      FakeSlackApi.route("chat.postMessage", fn _ ->
        %{"ok" => true, "channel" => "C_PLAIN", "ts" => "1.0"}
      end)

      assert {:ok, _} =
               SalixIM.ConversationDelivery.deliver(%{
                 "participant_actor_type" => "provider",
                 "agent_group_id" => plain_ctx.group_id,
                 "conversation_id" => "cnv1_plain",
                 "message_id" => "msg_plain",
                 "operation_ref" => "op_plain",
                 "participant_provider" => "slack",
                 "participant_payload" => %{
                   "connect_id" => plain_connect["connect_id"],
                   "channel_id" => "C_PLAIN"
                 },
                 "message_content" => "hello"
               })

      assert length(FakeSlackApi.calls("conversations.info")) == before_info
      assert length(FakeSlackApi.calls("conversations.members")) == before_members
      assert length(FakeSlackApi.calls("users.info")) == before_users
    end
  end

  describe "Missing Group (:not_found) fail-closed guarantees" do
    test "LarkSuiteInboundGate and GroupTriage fail closed when Group is missing" do
      tenant_id = SalixStore.Ids.new_tenant_id()
      missing_group_id = SalixStore.Ids.new_group_id(tenant_id)
      connect_id = "con_missing"

      connect = %{
        "provider" => "feishu",
        "tenant_id" => tenant_id,
        "group_id" => missing_group_id,
        "connect_id" => connect_id,
        "app_id" => "cli_m",
        "app_secret" => "sec_m",
        "tenant_key" => "tk_m",
        "status" => "connected",
        "created_at" => 1,
        "updated_at" => 1
      }

      envelope = %{
        "header" => %{"event_type" => "im.message.receive_v1", "tenant_key" => "tk_m"},
        "event" => %{
          "sender" => %{"sender_id" => %{"open_id" => "ou_x"}, "sender_type" => "user"},
          "message" => %{"chat_id" => "oc_x", "chat_type" => "group", "message_id" => "om_x"}
        }
      }

      assert {:deny, :group_not_found} = LarkSuiteInboundGate.admit("feishu", connect, envelope)
      assert LarkSuiteInboundGate.privacy_connect?(connect) == true
      assert {:error, :not_found} = LarkSuiteInboundGate.backfill_policy(connect)

      {:ok, _} = CasRecord.create(Keys.ctl_im_connect(missing_group_id, connect_id), connect)

      {:ok, _} =
        SalixStore.GroupTriage.upsert_source(%{
          tenant_id: tenant_id,
          provider: "feishu",
          connect_id: connect_id,
          group_id: missing_group_id,
          router_agent_id: "agt_m",
          enabled: true
        })

      {:ok, _} =
        SalixStore.GroupTriage.add_or_enable_chat(%{
          tenant_id: tenant_id,
          provider: "feishu",
          connect_id: connect_id,
          group_id: missing_group_id,
          chat_id: "oc_m",
          chat_name: "Missing"
        })

      for voice_mod <- [TriageVoice, RouterVoice, OperatorVoice] do
        batch = %{
          batch_id: "b_#{inspect(voice_mod)}",
          tenant_id: tenant_id,
          provider: "feishu",
          connect_id: connect_id,
          group_id: missing_group_id,
          router_agent_id: "agt_m",
          chat_id: "oc_m",
          thread_id: nil,
          messages: [
            %{
              "message_id" => "om_1",
              "sender_id" => "ou_1",
              "sender_name" => "Alice",
              "text" => "hi"
            }
          ]
        }

        assert %{state: "failed", error_code: "group_unavailable"} =
                 GroupTriage.process_batch(batch,
                   evaluator: fn _ -> flunk("evaluator should not run") end,
                   voice_port: voice_mod,
                   router_handoff: fn _, _ -> flunk("router should not run") end
                 )
      end
    end
  end

  describe "Reply-origin resolution and progress card internal-only gates" do
    test "omitted chat_id resolves from nested provider_context reply_origin for feishu/lark send_message and add_chat_members" do
      for provider <- ~w(feishu lark) do
        op_ctx = seed_group_and_router(operator: true)
        connect = seed_feishu_connect(op_ctx, provider)
        owner = SystemsRuntime.Proc.self()

        FakeFeishuApi.set_handler(fn
          {"GET", "/open-apis/im/v1/chats/oc_dm_int", _, _} ->
            %{
              "code" => 0,
              "data" => %{"chat_id" => "oc_dm_int", "external" => false, "chat_mode" => "p2p"}
            }

          {"GET", "/open-apis/im/v1/chats/oc_grp_ext", _, _} ->
            %{
              "code" => 0,
              "data" => %{"chat_id" => "oc_grp_ext", "external" => true, "chat_mode" => "group"}
            }

          {"GET", "/open-apis/im/v1/chats/oc_dm_ext", _, _} ->
            %{
              "code" => 0,
              "data" => %{"chat_id" => "oc_dm_ext", "external" => true, "chat_mode" => "p2p"}
            }

          {"GET", "/open-apis/contact/v3/users/ou_active", _, _} ->
            %{
              "code" => 0,
              "data" => %{
                "user" => %{
                  "open_id" => "ou_active",
                  "status" => %{"is_activated" => true, "is_frozen" => false}
                }
              }
            }

          {"GET", "/open-apis/contact/v3/users/ou_outsider", _, _} ->
            %{"code" => 41050, "msg" => "user not found"}

          {"POST", "/open-apis/im/v1/messages", _query, body} ->
            SystemsRuntime.Proc.send(owner, {:lark_sent, provider, body})
            %{"code" => 0, "data" => %{"message_id" => "om_sent_1"}}
        end)

        reply_origin = fn chat_id ->
          %{
            "reply_origin" => %{
              "provider" => provider,
              "provider_context" => %{"connect_id" => connect["connect_id"], "chat_id" => chat_id}
            }
          }
        end

        for chat_id <- ["oc_dm_int", "oc_grp_ext"] do
          assert {:ok, _} =
                   Provider.call_api(
                     op_ctx.router_agent_id,
                     provider,
                     "#{provider}.send_message",
                     %{
                       "connect_id" => connect["connect_id"],
                       "params" => %{"text" => "hello"},
                       "tool_context" => reply_origin.(chat_id)
                     }
                   )

          assert_received {:lark_sent, ^provider, %{"receive_id" => ^chat_id}}
        end

        assert {:error, :external_chat} =
                 Provider.call_api(
                   op_ctx.router_agent_id,
                   provider,
                   "#{provider}.send_message",
                   %{
                     "connect_id" => connect["connect_id"],
                     "params" => %{"text" => "nope"},
                     "tool_context" => reply_origin.("oc_dm_ext")
                   }
                 )

        refute_received {:lark_sent, ^provider, _}

        assert {:error, :audience_unknown} =
                 Provider.call_api(
                   op_ctx.router_agent_id,
                   provider,
                   "#{provider}.add_chat_members",
                   %{
                     "connect_id" => connect["connect_id"],
                     "params" => %{"chat_id" => "oc_grp_ext", "user_ids" => ["ou_outsider"]}
                   }
                 )

        assert {:error, "chat_id is required"} =
                 Provider.call_api(
                   op_ctx.router_agent_id,
                   provider,
                   "#{provider}.add_chat_members",
                   %{
                     "connect_id" => connect["connect_id"],
                     "params" => %{"user_ids" => ["ou_active"]},
                     "tool_context" => reply_origin.("oc_grp_ext")
                   }
                 )

        assert {:error, :external_chat} =
                 Provider.call_api(
                   op_ctx.router_agent_id,
                   provider,
                   "#{provider}.add_chat_members",
                   %{
                     "connect_id" => connect["connect_id"],
                     "params" => %{"user_ids" => ["ou_active"]},
                     "tool_context" => reply_origin.("oc_dm_ext")
                   }
                 )
      end
    end

    test "LarkSuiteProgressCardClient and Actor allow mixed groups, block external p2p DMs without retry, and skip audience reads for ordinary Swarm" do
      op_ctx = seed_group_and_router(operator: true)
      ord_ctx = seed_group_and_router(operator: false)
      feishu_op = seed_feishu_connect(op_ctx, "feishu")
      lark_op = seed_feishu_connect(op_ctx, "lark")
      feishu_ord = seed_feishu_connect(ord_ctx, "feishu")

      owner = SystemsRuntime.Proc.self()
      chat_external = :atomics.new(1, signed: false)
      writes = :atomics.new(1, signed: false)
      reads = :atomics.new(1, signed: false)

      FakeFeishuApi.set_handler(fn
        {"GET", "/open-apis/im/v1/chats/oc_prog_grp", _, _} ->
          :atomics.add(reads, 1, 1)

          %{
            "code" => 0,
            "data" => %{"chat_id" => "oc_prog_grp", "external" => true, "chat_mode" => "group"}
          }

        {"GET", "/open-apis/im/v1/chats/oc_prog_op", _, _} ->
          :atomics.add(reads, 1, 1)

          %{
            "code" => 0,
            "data" => %{
              "chat_id" => "oc_prog_op",
              "external" => :atomics.get(chat_external, 1) == 1,
              "chat_mode" => "p2p"
            }
          }

        {"GET", "/open-apis/im/v1/chats/oc_prog_ord" <> _, _, _} ->
          :atomics.add(reads, 1, 1)
          %{"code" => 0, "data" => %{"chat_id" => "oc_prog_ord", "external" => false}}

        {"POST", "/open-apis/im/v1/messages/" <> rest, _, _} ->
          :atomics.add(writes, 1, 1)

          if rest == "om_a/reply",
            do: SystemsRuntime.Proc.send(owner, {:card_reply, rest})

          chat_id =
            case :atomics.get(chat_external, 1) do
              2 -> "oc_prog_ord"
              3 -> "oc_prog_grp"
              _ -> "oc_prog_op"
            end

          %{
            "code" => 0,
            "data" => %{
              "message_id" => "om_card_1",
              "chat_id" => chat_id,
              "reaction_id" => "re_1"
            }
          }

        {"PATCH", "/open-apis/im/v1/messages/" <> _, _, _} ->
          :atomics.add(writes, 1, 1)
          %{"code" => 0, "data" => %{}}
      end)

      for {provider, connect} <- [{"feishu", feishu_op}, {"lark", lark_op}] do
        :atomics.put(chat_external, 1, 3)
        :atomics.put(writes, 1, 0)

        grp = %{
          "group_id" => op_ctx.group_id,
          "connect_id" => connect["connect_id"],
          "provider" => provider,
          "chat_id" => "oc_prog_grp",
          "agent_id" => op_ctx.router_agent_id
        }

        assert {:ok, "om_card_1"} =
                 SalixIM.LarkSuiteProgressCardClient.post(
                   grp,
                   %{"message_id" => "om_1", "thread" => false},
                   %{"schema" => "2.0"},
                   "pc-grp-#{provider}"
                 )

        assert :ok =
                 SalixIM.LarkSuiteProgressCardClient.patch(grp, "om_card_1", %{"schema" => "2.0"})

        assert :atomics.get(writes, 1) == 2

        :atomics.put(chat_external, 1, 1)
        :atomics.put(writes, 1, 0)
        dm = Map.put(grp, "chat_id", "oc_prog_op")

        assert {:error, :failed} =
                 SalixIM.LarkSuiteProgressCardClient.post(
                   dm,
                   %{"message_id" => "om_2", "thread" => false},
                   %{"schema" => "2.0"},
                   "pc-dm-#{provider}"
                 )

        assert {:error, :failed} =
                 SalixIM.LarkSuiteProgressCardClient.patch(dm, "om_card_1", %{"schema" => "2.0"})

        assert {:error, :failed} = SalixIM.LarkSuiteProgressCardClient.react(dm, "om_2")
        assert :atomics.get(writes, 1) == 0
      end

      start_supervised!(ProgressActivity)

      if is_nil(Process.whereis(SalixIM.LarkSuiteProgressCardRegistry)) do
        start_supervised!({Registry, keys: :unique, name: SalixIM.LarkSuiteProgressCardRegistry})
      end

      prev =
        for k <- [
              :lark_suite_progress_card,
              :session_activity_mod,
              :lark_suite_progress_card_placement
            ],
            do: {k, SystemsRuntime.get_env(:salix_im, k)}

      SystemsRuntime.put_env(:salix_im, :lark_suite_progress_card, true)
      SystemsRuntime.put_env(:salix_im, :session_activity_mod, ProgressActivity)

      SystemsRuntime.put_env(
        :salix_im,
        :lark_suite_progress_card_placement,
        SalixIM.LarkSuiteProgressCardPlacement.Local
      )

      on_exit(fn ->
        Enum.each(prev, fn
          {k, nil} -> SystemsRuntime.delete_env(:salix_im, k)
          {k, v} -> SystemsRuntime.put_env(:salix_im, k, v)
        end)
      end)

      :atomics.put(chat_external, 1, 0)
      :atomics.put(writes, 1, 0)

      pid =
        start_supervised!(
          {SalixIM.LarkSuiteProgressCardActor,
           agent_id: op_ctx.router_agent_id,
           target: %{
             "group_id" => op_ctx.group_id,
             "connect_id" => feishu_op["connect_id"],
             "provider" => "feishu",
             "chat_id" => "oc_prog_op"
           },
           client: SalixIM.LarkSuiteProgressCardClient}
        )

      SalixIM.LarkSuiteProgressCardActor.activate(
        pid,
        %{
          "source_id" => "im_provider:feishu:#{feishu_op["connect_id"]}:om_a",
          "message_id" => "om_a",
          "thread" => false,
          "locale" => "zh"
        },
        "sess_prog_op"
      )

      settle_receive({:card_reply, "om_a/reply"})
      assert :sys.get_state(pid).turn.card_id == "om_card_1"

      :atomics.put(reads, 1, 0)
      :atomics.put(writes, 1, 0)
      :atomics.put(chat_external, 1, 1)
      SystemsRuntime.Server.cast(pid, :answered)
      ProgressActivity.put(%{"state" => "stopped"})
      SystemsClock.run_for(1_000)
      state = :sys.get_state(pid)
      reads_after_refusal = :atomics.get(reads, 1)
      assert reads_after_refusal >= 1
      assert :atomics.get(writes, 1) == 0
      assert state.turn == nil or state.turn.abandoned? == true

      # Advance past the 5s retry window: no further audience reads or writes.
      SystemsClock.run_for(6_000)
      _ = :sys.get_state(pid)
      assert :atomics.get(reads, 1) == reads_after_refusal
      assert :atomics.get(writes, 1) == 0
      :ok = GenServer.stop(pid)

      :atomics.put(chat_external, 1, 2)
      :atomics.put(reads, 1, 0)
      :atomics.put(writes, 1, 0)

      ord = %{
        "group_id" => ord_ctx.group_id,
        "connect_id" => feishu_ord["connect_id"],
        "provider" => "feishu",
        "chat_id" => "oc_prog_ord",
        "agent_id" => ord_ctx.router_agent_id
      }

      assert {:ok, "om_card_1"} =
               SalixIM.LarkSuiteProgressCardClient.post(
                 ord,
                 %{"message_id" => "om_o", "thread" => false},
                 %{"schema" => "2.0"},
                 "pc-ord"
               )

      assert :ok =
               SalixIM.LarkSuiteProgressCardClient.patch(ord, "om_card_1", %{"schema" => "2.0"})

      assert :atomics.get(writes, 1) == 2
      assert :atomics.get(reads, 1) == 0
    end
  end
end
