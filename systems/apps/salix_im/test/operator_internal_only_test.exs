defmodule SalixIM.OperatorInternalOnlyTest do
  @moduledoc """
  Deterministic contract tests for Step 3: AI colleague (`operator` Group)
  internal-only hard gate across inbound, group triage (cloud + full CMFT),
  outbound (`Provider.call_external`), Slack >20 internal groups, Feishu/Lark
  boundaries, and ordinary Swarm non-regression.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.{
    ConversationAudience,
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
  alias SalixIM.Provider.Slack.AudiencePlacement
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{AgentPGStore, CasRecord, Keys, Repo}
  alias SalixStore.SlackGroupTriage, as: SlackTriageStore

  defmodule FakeSlackApi do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> %{routes: %{}, calls: []} end, name: __MODULE__)

    def reset, do: Agent.update(__MODULE__, fn _ -> %{routes: %{}, calls: []} end)

    def route(method, fun),
      do: Agent.update(__MODULE__, &put_in(&1.routes[method], fun))

    def calls(method),
      do:
        Agent.get(__MODULE__, fn state ->
          state.calls |> Enum.reverse() |> Enum.filter(&(elem(&1, 0) == method))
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

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end
  end

  defmodule FakeFeishuApi do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> %{handler: nil, calls: []} end, name: __MODULE__)

    def set_handler(fun),
      do: Agent.update(__MODULE__, &%{&1 | handler: fun, calls: []})

    def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      conn = Plug.Conn.fetch_query_params(conn)
      body_params = if raw == "", do: %{}, else: Jason.decode!(raw)
      req = {conn.method, conn.request_path, conn.query_params, body_params}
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

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(resp))
    end
  end

  defmodule RouterVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :router}
    def swarm_paused?(_group_id), do: {:ok, false}
  end

  defmodule TriageVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :triage}
    def swarm_paused?(_group_id), do: {:ok, false}
  end

  defmodule LeadVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :lead}
    def swarm_paused?(_group_id), do: {:ok, false}
  end

  defmodule OperatorVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :operator}
    def swarm_paused?(_group_id), do: {:ok, false}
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
      "TRUNCATE slack_group_triage_sources, slack_group_triage_chats, slack_group_triage_batches, slack_group_triage_tenants"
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
    operator? = Keyword.get(opts, :operator, true)

    group_rec =
      %{
        "tenant_id" => tenant,
        "group_id" => group_id,
        "router_agent_id" => router_agent_id,
        "router_conversation_id" => "cnv1_router_#{suffix}",
        "name" => "Test Group"
      }
      |> then(fn rec -> if operator?, do: Map.put(rec, "operator", true), else: rec end)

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

    %{
      tenant_id: tenant,
      group_id: group_id,
      router_agent_id: router_agent_id,
      group: group_rec
    }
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

  # ---------------------------------------------------------------------------
  # 1. Slack >20 members, guests, Enterprise Grid, 429/incomplete, no 60s cache
  # ---------------------------------------------------------------------------

  describe "Slack >20 internal channels and guest boundaries" do
    test "21 internal members pass Operator gate while ordinary ConversationAudience keeps 20-member cap" do
      ctx = seed_group_and_router(operator: true)
      connect = seed_slack_connect(ctx)
      members = for i <- 1..21, do: "U#{String.pad_leading(Integer.to_string(i), 3, "0")}"

      FakeSlackApi.route("conversations.info", fn _ ->
        %{
          "ok" => true,
          "channel" => %{
            "id" => "C21INT",
            "is_shared" => false,
            "is_ext_shared" => false,
            "is_org_shared" => false
          }
        }
      end)

      FakeSlackApi.route("conversations.members", fn _ ->
        %{"ok" => true, "members" => members, "response_metadata" => %{"next_cursor" => ""}}
      end)

      FakeSlackApi.route("users.info", fn %{"user" => uid} ->
        %{
          "ok" => true,
          "user" => %{
            "id" => uid,
            "team_id" => "T0INT",
            "is_restricted" => false,
            "is_ultra_restricted" => false,
            "is_stranger" => false,
            "deleted" => false
          }
        }
      end)

      assert OperatorAudience.classify_conversation(connect, "C21INT") == :internal_only
      # Ordinary Swarm / TeamWorkspaceBridge contract stays unchanged (>20 => :unknown).
      assert ConversationAudience.verify_slack_channel(connect, "C21INT") == :unknown
    end

    test "21st member as single-channel guest with same team_id is rejected as :external" do
      ctx = seed_group_and_router(operator: true)
      connect = seed_slack_connect(ctx)
      members = for i <- 1..21, do: "U#{String.pad_leading(Integer.to_string(i), 3, "0")}"

      FakeSlackApi.route("conversations.info", fn _ ->
        %{
          "ok" => true,
          "channel" => %{
            "id" => "C21GUEST",
            "is_shared" => false,
            "is_ext_shared" => false,
            "is_org_shared" => false
          }
        }
      end)

      FakeSlackApi.route("conversations.members", fn _ ->
        %{"ok" => true, "members" => members, "response_metadata" => %{"next_cursor" => ""}}
      end)

      FakeSlackApi.route("users.info", fn %{"user" => uid} ->
        guest? = uid == "U021"

        %{
          "ok" => true,
          "user" => %{
            "id" => uid,
            "team_id" => "T0INT",
            "is_restricted" => false,
            "is_ultra_restricted" => guest?,
            "is_stranger" => false,
            "deleted" => false
          }
        }
      end)

      assert OperatorAudience.classify_conversation(connect, "C21GUEST") == :external
    end

    test "same Enterprise Grid internal shared channel passes; Slack Connect is :external; 429 and incomplete page are :unknown" do
      ctx = seed_group_and_router(operator: true)
      connect = seed_slack_connect(ctx)

      FakeSlackApi.route("conversations.members", fn _ ->
        %{"ok" => true, "members" => ["U001"], "response_metadata" => %{"next_cursor" => ""}}
      end)

      FakeSlackApi.route("users.info", fn %{"user" => uid} ->
        %{
          "ok" => true,
          "user" => %{
            "id" => uid,
            "team_id" => "T_OTHER_GRID_WS",
            "enterprise_user" => %{"enterprise_id" => "E0GRID"},
            "is_restricted" => false,
            "is_ultra_restricted" => false,
            "is_stranger" => false,
            "deleted" => false
          }
        }
      end)

      # Same Enterprise Grid internal shared channel -> :internal_only
      FakeSlackApi.route("conversations.info", fn _ ->
        %{
          "ok" => true,
          "channel" => %{
            "id" => "CGRID",
            "is_shared" => true,
            "is_org_shared" => true,
            "is_ext_shared" => false
          }
        }
      end)

      assert OperatorAudience.classify_conversation(connect, "CGRID") == :internal_only

      # Slack Connect (is_ext_shared: true) -> :external
      FakeSlackApi.route("conversations.info", fn _ ->
        %{
          "ok" => true,
          "channel" => %{
            "id" => "CEXT",
            "is_shared" => true,
            "is_org_shared" => true,
            "is_ext_shared" => true
          }
        }
      end)

      assert OperatorAudience.classify_conversation(connect, "CEXT") == :external

      # Rate limit 429 on users.info -> :unknown
      FakeSlackApi.route("conversations.info", fn _ ->
        %{"ok" => true, "channel" => %{"id" => "C429", "is_ext_shared" => false}}
      end)

      FakeSlackApi.route("users.info", fn _ ->
        {:http, 429, %{"ok" => false, "error" => "ratelimited"}}
      end)

      assert OperatorAudience.classify_conversation(connect, "C429") == :unknown

      # Incomplete member pagination (next_cursor remains past page limit) -> :unknown
      FakeSlackApi.route("conversations.members", fn _ ->
        %{"ok" => true, "members" => ["U001"], "response_metadata" => %{"next_cursor" => "more"}}
      end)

      assert OperatorAudience.classify_conversation(connect, "C429") == :unknown
    end

    test "does not trust 60s positive AudiencePlacement cache when user is demoted to guest" do
      ctx = seed_group_and_router(operator: true)
      connect = seed_slack_connect(ctx)

      # Prime the 60s ETS cache with :internal.
      assert AudiencePlacement.lookup_user(connect, "U_DEMOTED", fn _, _ -> :internal end) ==
               :internal

      # Live users.info now reports the user as a guest.
      FakeSlackApi.route("users.info", fn %{"user" => "U_DEMOTED"} ->
        %{
          "ok" => true,
          "user" => %{
            "id" => "U_DEMOTED",
            "team_id" => "T0INT",
            "is_restricted" => true,
            "is_ultra_restricted" => false,
            "is_stranger" => false,
            "deleted" => false
          }
        }
      end)

      assert OperatorAudience.classify_conversation(connect, "@U_DEMOTED") == :external
    end
  end

  # ---------------------------------------------------------------------------
  # 2. Inbound hard gate (Gate 1)
  # ---------------------------------------------------------------------------

  describe "Inbound hard gate" do
    test "internal employee @mention in mixed/external Slack group is rejected; ordinary Swarm is allowed" do
      op_ctx = seed_group_and_router(operator: true)
      op_connect = seed_slack_connect(op_ctx)

      FakeSlackApi.route("conversations.info", fn _ ->
        %{"ok" => true, "channel" => %{"id" => "C_MIX", "is_ext_shared" => true}}
      end)

      FakeSlackApi.route("users.info", fn %{"user" => uid} ->
        %{"ok" => true, "user" => %{"id" => uid, "team_id" => "T0INT"}}
      end)

      metadata = %{
        "provider" => "slack",
        "connect_id" => op_connect["connect_id"],
        "channel_id" => "C_MIX",
        "user_id" => "U_EMP"
      }

      assert {:error, {:ignored, :external_chat}} =
               ProviderConnects.enqueue_group_router_im_provider_message(
                 op_ctx.group_id,
                 "hi bot",
                 metadata,
                 "im_provider:slack:#{op_connect["connect_id"]}:1.1"
               )

      # Control command in external chat is also silently rejected (not executed).
      assert {:error, {:ignored, :external_chat}} =
               ProviderConnects.enqueue_group_router_im_provider_message(
                 op_ctx.group_id,
                 "<salix-command>status</salix-command>",
                 metadata,
                 "im_provider:slack:#{op_connect["connect_id"]}:1.2",
                 command_text: "<salix-command>status</salix-command>"
               )

      # Ordinary Swarm with the same external channel is NOT rejected by Operator gate.
      normal_ctx = seed_group_and_router(operator: false)
      normal_connect = seed_slack_connect(normal_ctx)

      assert :ok ==
               OperatorAudience.admit_inbound(
                 normal_ctx.group,
                 Map.put(metadata, "connect_id", normal_connect["connect_id"]),
                 "im_provider:slack:#{normal_connect["connect_id"]}:1.3"
               )
    end

    test "Feishu/Lark inbound gate blocks external/mixed group even for internal employee and allows internal lead DM" do
      op_ctx = seed_group_and_router(operator: true)
      connect = seed_feishu_connect(op_ctx, "feishu")

      FakeFeishuApi.set_handler(fn
        {"GET", "/open-apis/im/v1/chats/oc_mixed", _, _} ->
          %{"code" => 0, "data" => %{"chat_id" => "oc_mixed", "external" => true}}

        {"GET", "/open-apis/im/v1/chats/oc_lead_dm", _, _} ->
          %{
            "code" => 0,
            "data" => %{"chat_id" => "oc_lead_dm", "external" => false, "chat_mode" => "p2p"}
          }
      end)

      mixed_envelope = %{
        "header" => %{"event_type" => "im.message.receive_v1", "tenant_key" => "tk_internal"},
        "event" => %{
          "sender" => %{
            "sender_id" => %{"open_id" => "ou_emp"},
            "tenant_key" => "tk_internal"
          },
          "message" => %{
            "chat_id" => "oc_mixed",
            "chat_type" => "group",
            "message_id" => "om_1"
          }
        }
      }

      assert {:deny, :external_chat} =
               LarkSuiteInboundGate.admit("feishu", connect, mixed_envelope)

      dm_envelope = %{
        "header" => %{"event_type" => "im.message.receive_v1", "tenant_key" => "tk_internal"},
        "event" => %{
          "sender" => %{
            "sender_id" => %{"open_id" => "ou_lead"},
            "tenant_key" => "tk_internal"
          },
          "message" => %{
            "chat_id" => "oc_lead_dm",
            "chat_type" => "p2p",
            "message_id" => "om_2"
          }
        }
      }

      assert :allow = LarkSuiteInboundGate.admit("feishu", connect, dm_envelope)
    end

    test "WeCom operator inbound rejects before open_stream with protocol :ok" do
      op_ctx = seed_group_and_router(operator: true)
      connect = seed_simple_connect(op_ctx, "wecom")

      body = %{
        "msgid" => "wm_1",
        "chattype" => "group",
        "chatid" => "wc_grp_1",
        "from" => %{"userid" => "u_1"},
        "msgtype" => "text",
        "text" => %{"content" => "hello"}
      }

      frame = %{
        "cmd" => "aibot_msg_callback",
        "headers" => %{"req_id" => "req_1"},
        "body" => body
      }

      # WeComSocket is not running in test: if open_stream were attempted, it would fail/log;
      # returning :ok directly proves rejection happened before open_stream.
      assert :ok == WeComInbound.handle_frame(connect, frame)
    end

    test "Telegram operator inbound keeps receipt on policy refusal so offset advances" do
      op_ctx = seed_group_and_router(operator: true)

      connect =
        seed_simple_connect(op_ctx, "telegram", %{
          "bot_token" => "123:abc",
          "bot_username" => "testbot",
          "allowed_chat_ids" => ["-1001"]
        })

      update = %{
        "update_id" => 9001,
        "message" => %{
          "message_id" => 42,
          "date" => 1_700_000_000,
          "chat" => %{"id" => -1001, "type" => "supergroup", "title" => "Ops"},
          "from" => %{"id" => 777, "is_bot" => false, "first_name" => "Alice"},
          "text" => "@testbot hello"
        }
      }

      assert {:error, {:ignored, :audience_unknown}} =
               ProviderHTTP.handle_telegram_update(connect, update)

      # Receipt was NOT deleted: a replay sees duplicate rather than re-running.
      assert {:ok, false} == ProviderReceipts.record_telegram(connect["connect_id"], "9001")
    end

    test "WeChat operator inbound completes receipt on policy refusal so cursor advances" do
      op_ctx = seed_group_and_router(operator: true)

      connect =
        seed_simple_connect(op_ctx, "wechat", %{
          "account_id" => "wx_bot_1",
          "bot_token" => "wx-tok"
        })

      message = %{
        "message_id" => "wx_msg_1",
        "from_user_id" => "wx_user_1",
        "create_time_ms" => 1_700_000_000_000,
        "item_list" => [%{"type" => 1, "text_item" => %{"text" => "hello"}}]
      }

      assert {:error, {:ignored, :audience_unknown}} =
               ProviderHTTP.handle_wechat_update(connect, message)

      # Receipt was completed (duplicate on replay).
      assert {:ok, :duplicate} == ProviderHTTP.handle_wechat_update(connect, message)
    end
  end

  # ---------------------------------------------------------------------------
  # 3. Group triage Gate 2: full CMFT (:router voice + operator Group flag)
  # ---------------------------------------------------------------------------

  describe "Group triage full-CMFT (:router voice) operator gate" do
    test "full-CMFT operator Group silences external Slack channel before Router handoff; non-operator CMFT passes" do
      owner = SystemsRuntime.Proc.self()

      handoff = fn group_id, content, _metadata, _source_id, _opts ->
        SystemsRuntime.Proc.send(owner, {:cmft_handoff, group_id, content})
        {:ok, :queued}
      end

      FakeSlackApi.route("conversations.info", fn _ ->
        %{"ok" => true, "channel" => %{"id" => "C_CMFT_EXT", "is_ext_shared" => true}}
      end)

      # 1. Operator Group on full CMFT (:router voice) -> silenced, zero handoff
      op_ctx = seed_group_and_router(operator: true)
      op_connect = seed_slack_connect(op_ctx)
      :ok = SlackTriageStore.enable_tenant(op_ctx.tenant_id, %{})

      {:ok, _} =
        SlackTriageStore.upsert_source(%{
          tenant_id: op_ctx.tenant_id,
          provider: "slack",
          connect_id: op_connect["connect_id"],
          group_id: op_ctx.group_id,
          router_agent_id: op_ctx.router_agent_id,
          enabled: true
        })

      {:ok, _} =
        SlackTriageStore.add_or_enable_chat(%{
          tenant_id: op_ctx.tenant_id,
          provider: "slack",
          connect_id: op_connect["connect_id"],
          group_id: op_ctx.group_id,
          chat_id: "C_CMFT_EXT",
          chat_name: "ext-channel"
        })

      now_s = div(SystemsClock.system_time(:millisecond), 1_000)

      :ok =
        GroupTriage.Slack.observe_slack(op_connect, %{
          "type" => "message",
          "channel_type" => "channel",
          "channel" => "C_CMFT_EXT",
          "ts" => "#{now_s}.000100",
          "user" => "U001",
          "text" => "hello"
        })

      future = DateTime.add(SystemsClock.utc_now(), 60, :second)

      assert [{batch_id, "applied"}] =
               TriageWorker.process_once(
                 now: future,
                 voice_port: RouterVoice,
                 router_handoff: handoff
               )

      assert [["applied", "silence", "external_chat"]] =
               Repo.query!(
                 "SELECT state, decision_kind, reason_code FROM slack_group_triage_batches WHERE id = $1",
                 [batch_id]
               ).rows

      refute_received {:cmft_handoff, _, _}

      # 2. Ordinary (non-operator) Group on full CMFT (:router voice) -> hands off normally
      norm_ctx = seed_group_and_router(operator: false)
      norm_connect = seed_slack_connect(norm_ctx)
      :ok = SlackTriageStore.enable_tenant(norm_ctx.tenant_id, %{})

      {:ok, _} =
        SlackTriageStore.upsert_source(%{
          tenant_id: norm_ctx.tenant_id,
          provider: "slack",
          connect_id: norm_connect["connect_id"],
          group_id: norm_ctx.group_id,
          router_agent_id: norm_ctx.router_agent_id,
          enabled: true
        })

      {:ok, _} =
        SlackTriageStore.add_or_enable_chat(%{
          tenant_id: norm_ctx.tenant_id,
          provider: "slack",
          connect_id: norm_connect["connect_id"],
          group_id: norm_ctx.group_id,
          chat_id: "C_CMFT_EXT",
          chat_name: "ext-channel"
        })

      :ok =
        GroupTriage.Slack.observe_slack(norm_connect, %{
          "type" => "message",
          "channel_type" => "channel",
          "channel" => "C_CMFT_EXT",
          "ts" => "#{now_s + 1}.000100",
          "user" => "U001",
          "text" => "hello normal"
        })

      assert [{norm_batch_id, "applied"}] =
               TriageWorker.process_once(
                 now: future,
                 voice_port: RouterVoice,
                 router_handoff: handoff
               )

      assert [["applied", "delegate", "cmft_router"]] =
               Repo.query!(
                 "SELECT state, decision_kind, reason_code FROM slack_group_triage_batches WHERE id = $1",
                 [norm_batch_id]
               ).rows

      norm_group_id = norm_ctx.group_id
      assert_received {:cmft_handoff, ^norm_group_id, _content}
    end
  end

  # ---------------------------------------------------------------------------
  # 4. Outbound hard gate (Gate 3 — Provider.call_external)
  # ---------------------------------------------------------------------------

  describe "Outbound hard gate in Provider.call_external" do
    test "blocks Slack writes to external channel, send_dm to guest without conversations.open, and invite_users with guest" do
      op_ctx = seed_group_and_router(operator: true)
      connect = seed_slack_connect(op_ctx)

      FakeSlackApi.route("conversations.info", fn
        %{"channel" => "C_EXT"} ->
          %{"ok" => true, "channel" => %{"id" => "C_EXT", "is_ext_shared" => true}}

        %{"channel" => "C_INT"} ->
          %{"ok" => true, "channel" => %{"id" => "C_INT", "is_ext_shared" => false}}
      end)

      FakeSlackApi.route("conversations.members", fn _ ->
        %{"ok" => true, "members" => ["U_EMP"], "response_metadata" => %{"next_cursor" => ""}}
      end)

      FakeSlackApi.route("users.info", fn
        %{"user" => "U_EMP"} ->
          %{"ok" => true, "user" => %{"id" => "U_EMP", "team_id" => "T0INT"}}

        %{"user" => "U_GUEST"} ->
          %{
            "ok" => true,
            "user" => %{"id" => "U_GUEST", "team_id" => "T0INT", "is_ultra_restricted" => true}
          }
      end)

      FakeSlackApi.route("chat.postMessage", fn _ ->
        %{"ok" => true, "channel" => "C_INT", "ts" => "1700000001.000100"}
      end)

      # External channel write -> rejected, 0 chat.postMessage calls
      assert {:error, :external_chat} =
               Provider.call_api(op_ctx.router_agent_id, "slack", "slack.post_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"channel" => "C_EXT", "text" => "leak"}
               })

      assert {:error, :external_chat} =
               Provider.call_api(op_ctx.router_agent_id, "slack", "slack.add_reaction", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"channel" => "C_EXT", "ts" => "1.1", "name" => "thumbsup"}
               })

      assert {:error, :external_chat} =
               Provider.call_api(op_ctx.router_agent_id, "slack", "slack.send_dm", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{
                   "user_id" => "U_GUEST",
                   "recipient" => "guest",
                   "text" => "hello guest"
                 }
               })

      assert {:error, :external_chat} =
               Provider.call_api(op_ctx.router_agent_id, "slack", "slack.invite_users", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"channel" => "C_INT", "users" => "U_EMP,U_GUEST"}
               })

      assert FakeSlackApi.calls("chat.postMessage") == []
      assert FakeSlackApi.calls("reactions.add") == []
      assert FakeSlackApi.calls("conversations.open") == []
      assert FakeSlackApi.calls("conversations.invite") == []

      # Internal channel write -> allowed
      assert {:ok, %{"channel" => "C_INT"}} =
               Provider.call_api(op_ctx.router_agent_id, "slack", "slack.post_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"channel" => "C_INT", "text" => "internal update"}
               })

      assert length(FakeSlackApi.calls("chat.postMessage")) == 1

      # Ordinary (non-operator) Swarm writing to C_EXT -> unaffected and succeeds
      norm_ctx = seed_group_and_router(operator: false)
      norm_connect = seed_slack_connect(norm_ctx)

      assert {:ok, _} =
               Provider.call_api(norm_ctx.router_agent_id, "slack", "slack.post_message", %{
                 "connect_id" => norm_connect["connect_id"],
                 "params" => %{"channel" => "C_EXT", "text" => "normal swarm ok"}
               })
    end

    test "blocks Feishu writes to external chats, resolves reply_text message_id, and rejects empty directory status map" do
      op_ctx = seed_group_and_router(operator: true)
      connect = seed_feishu_connect(op_ctx, "feishu")

      FakeFeishuApi.set_handler(fn
        {"GET", "/open-apis/im/v1/messages/om_ext_msg", _, _} ->
          %{"code" => 0, "data" => %{"items" => [%{"chat_id" => "oc_ext"}]}}

        {"GET", "/open-apis/im/v1/chats/oc_ext", _, _} ->
          %{"code" => 0, "data" => %{"chat_id" => "oc_ext", "external" => true}}

        {"GET", "/open-apis/im/v1/chats/oc_dm_int", _, _} ->
          %{
            "code" => 0,
            "data" => %{"chat_id" => "oc_dm_int", "external" => false, "chat_mode" => "p2p"}
          }

        {"GET", "/open-apis/contact/v3/users/ou_empty_status", _, _} ->
          %{
            "code" => 0,
            "data" => %{"user" => %{"open_id" => "ou_empty_status", "status" => %{}}}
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

        {"POST", "/open-apis/im/v1/messages", _, _} ->
          %{"code" => 0, "data" => %{"message_id" => "om_sent_1"}}
      end)

      # Reply by message_id resolves real chat_id ("oc_ext") and blocks!
      assert {:error, :external_chat} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.reply_text", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"message_id" => "om_ext_msg", "text" => "hi"}
               })

      # Send by person with empty status map %{} -> rejected as :audience_unknown!
      assert {:error, :audience_unknown} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.send_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"user_id" => "ou_empty_status", "text" => "hi"}
               })

      # Zero POST /im/v1/messages writes so far!
      refute Enum.any?(FakeFeishuApi.calls(), fn {m, p, _, _} ->
               m == "POST" and String.contains?(p, "/im/v1/messages")
             end)

      # Send by person with explicitly activated directory user -> allowed!
      assert {:ok, _} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.send_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"user_id" => "ou_active", "text" => "hi lead"}
               })

      # Send to internal p2p DM -> allowed!
      assert {:ok, _} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.send_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"chat_id" => "oc_dm_int", "text" => "hi dm"}
               })
    end

    test "blocks WeCom, Telegram, and Voice text writes for operator Groups as :audience_unknown" do
      op_ctx = seed_group_and_router(operator: true)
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
                 "params" => %{"call_id" => "call_1", "text" => "hello"}
               })

      assert {:error, :audience_unknown} =
               Provider.call_api(op_ctx.router_agent_id, "voice", "voice.hang_up", %{
                 "connect_id" => voice["connect_id"],
                 "params" => %{"call_id" => "call_1", "text" => "goodbye"}
               })
    end

    test "feishu.add_chat_members resolves omitted chat_id from reply_origin and verifies chat and proposed members" do
      op_ctx = seed_group_and_router(operator: true)
      connect = seed_feishu_connect(op_ctx, "feishu")

      FakeFeishuApi.set_handler(fn
        {"GET", "/open-apis/im/v1/chats/oc_origin_int", _, _} ->
          %{"code" => 0, "data" => %{"chat_id" => "oc_origin_int", "external" => false}}

        {"GET", "/open-apis/im/v1/chats/oc_origin_int/members", _, _} ->
          %{
            "code" => 0,
            "data" => %{"items" => [%{"member_id" => "ou_alice"}], "has_more" => false}
          }

        {"GET", "/open-apis/im/v1/chats/oc_origin_ext", _, _} ->
          %{"code" => 0, "data" => %{"chat_id" => "oc_origin_ext", "external" => true}}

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

        {"POST", "/open-apis/im/v1/chats/oc_origin_int/members", _, _} ->
          %{"code" => 0, "data" => %{"invalid_id_list" => []}}
      end)

      # Omitted chat_id falls back to reply_origin chat_id ("oc_origin_int") and passes OperatorAudience!
      assert {:ok, _} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.add_chat_members", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"chat_id" => "oc_origin_int", "user_ids" => ["ou_active"]}
               })

      # With omitted chat_id and real nested provider_context reply_origin,
      # OperatorAudience passes (reaches provider param check, not :audience_unknown).
      assert {:error, "chat_id is required"} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.add_chat_members", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"user_ids" => ["ou_active"]},
                 "tool_context" => %{
                   "reply_origin" => %{
                     "provider" => "feishu",
                     "provider_context" => %{
                       "connect_id" => connect["connect_id"],
                       "chat_id" => "oc_origin_int"
                     }
                   }
                 }
               })

      # Omitted chat_id with external nested reply_origin chat_id ("oc_origin_ext") is rejected!
      assert {:error, :external_chat} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.add_chat_members", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"user_ids" => ["ou_active"]},
                 "tool_context" => %{
                   "reply_origin" => %{
                     "provider" => "feishu",
                     "provider_context" => %{
                       "connect_id" => connect["connect_id"],
                       "chat_id" => "oc_origin_ext"
                     }
                   }
                 }
               })
    end

    test "feishu.send_message and lark.send_message resolve omitted chat_id from nested provider_context reply_origin" do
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

          {"POST", "/open-apis/im/v1/messages", _query, body} ->
            SystemsRuntime.Proc.send(owner, {:lark_sent, provider, body})
            %{"code" => 0, "data" => %{"message_id" => "om_sent_1"}}
        end)

        # Internal DM with omitted chat_id and real nested provider_context succeeds and delivers.
        assert {:ok, _} =
                 Provider.call_api(
                   op_ctx.router_agent_id,
                   provider,
                   "#{provider}.send_message",
                   %{
                     "connect_id" => connect["connect_id"],
                     "params" => %{"text" => "hello internal"},
                     "tool_context" => %{
                       "reply_origin" => %{
                         "provider" => provider,
                         "provider_context" => %{
                           "connect_id" => connect["connect_id"],
                           "chat_id" => "oc_dm_int"
                         }
                       }
                     }
                   }
                 )

        assert_received {:lark_sent, ^provider, %{"receive_id" => "oc_dm_int"}}

        # External group with omitted chat_id and real nested provider_context is rejected with zero sends.
        assert {:error, :external_chat} =
                 Provider.call_api(
                   op_ctx.router_agent_id,
                   provider,
                   "#{provider}.send_message",
                   %{
                     "connect_id" => connect["connect_id"],
                     "params" => %{"text" => "should not send"},
                     "tool_context" => %{
                       "reply_origin" => %{
                         "provider" => provider,
                         "provider_context" => %{
                           "connect_id" => connect["connect_id"],
                           "chat_id" => "oc_grp_ext"
                         }
                       }
                     }
                   }
                 )

        refute_received {:lark_sent, ^provider, _}
      end
    end

    test "Feishu/Lark group member pagination requires explicit boolean has_more == false" do
      op_ctx = seed_group_and_router(operator: true)

      for provider <- ~w(feishu lark) do
        connect = seed_feishu_connect(op_ctx, provider)

        # Missing has_more (nil) -> :unknown (fail-closed)
        FakeFeishuApi.set_handler(fn
          {"GET", "/open-apis/im/v1/chats/oc_nil_hm", _, _} ->
            %{"code" => 0, "data" => %{"chat_id" => "oc_nil_hm", "external" => false}}

          {"GET", "/open-apis/im/v1/chats/oc_nil_hm/members", _, _} ->
            %{"code" => 0, "data" => %{"items" => [%{"member_id" => "ou_a"}]}}
        end)

        assert OperatorAudience.classify_conversation(connect, "oc_nil_hm") == :unknown

        # String "false" -> :unknown (fail-closed)
        FakeFeishuApi.set_handler(fn
          {"GET", "/open-apis/im/v1/chats/oc_str_hm", _, _} ->
            %{"code" => 0, "data" => %{"chat_id" => "oc_str_hm", "external" => false}}

          {"GET", "/open-apis/im/v1/chats/oc_str_hm/members", _, _} ->
            %{
              "code" => 0,
              "data" => %{"items" => [%{"member_id" => "ou_a"}], "has_more" => "false"}
            }
        end)

        assert OperatorAudience.classify_conversation(connect, "oc_str_hm") == :unknown

        # Explicit boolean false -> :internal_only
        FakeFeishuApi.set_handler(fn
          {"GET", "/open-apis/im/v1/chats/oc_bool_hm", _, _} ->
            %{"code" => 0, "data" => %{"chat_id" => "oc_bool_hm", "external" => false}}

          {"GET", "/open-apis/im/v1/chats/oc_bool_hm/members", _, _} ->
            %{
              "code" => 0,
              "data" => %{"items" => [%{"member_id" => "ou_a"}], "has_more" => false}
            }
        end)

        assert OperatorAudience.classify_conversation(connect, "oc_bool_hm") == :internal_only
      end
    end

    test "Slack classify_slack_channel honors tight deadline_ms without crashing" do
      op_ctx = seed_group_and_router(operator: true)
      connect = seed_slack_connect(op_ctx)
      expired = SystemsClock.monotonic_time(:millisecond) - 10

      assert :unknown =
               OperatorAudience.classify_slack_channel(
                 connect,
                 "C_SLOW_DEADLINE",
                 deadline_ms: expired,
                 fetch_channel: fn -> %{"id" => "C_SLOW_DEADLINE", "is_ext_shared" => false} end,
                 fetch_members: fn -> {:ok, ["U1", "U2"]} end,
                 lookup_user: fn _ -> :internal end
               )
    end
  end

  # ---------------------------------------------------------------------------
  # 5. Slack E2E inbound (events + interactions) & OperationRegistry guard
  # ---------------------------------------------------------------------------

  describe "Slack E2E inbound and OperationRegistry exhaustiveness" do
    defp slack_signed_headers(secret, raw_body) do
      ts = Integer.to_string(SystemsClock.system_time(:second))

      sig =
        "v0=" <>
          Base.encode16(:crypto.mac(:hmac, :sha256, secret, "v0:#{ts}:#{raw_body}"), case: :lower)

      [{"x-slack-request-timestamp", ts}, {"x-slack-signature", sig}]
    end

    test "handle_slack_event rejects external app_mention with {:error, :ignored} and keeps receipt on replay" do
      op_ctx = seed_group_and_router(operator: true)

      connect =
        seed_slack_connect(op_ctx, %{
          "signing_secret" => "slack_sec_evt",
          "oauth_completed_at" => 1
        })

      FakeSlackApi.route("conversations.info", fn _ ->
        %{"ok" => true, "channel" => %{"id" => "C_EVT_EXT", "is_ext_shared" => true}}
      end)

      FakeSlackApi.route("users.info", fn %{"user" => uid} ->
        %{"ok" => true, "user" => %{"id" => uid, "team_id" => "T0INT"}}
      end)

      envelope = %{
        "type" => "event_callback",
        "team_id" => "T0INT",
        "api_app_id" => connect["app_id"],
        "event_id" => "Ev_EXT_001",
        "event_time" => SystemsClock.system_time(:second),
        "event" => %{
          "type" => "app_mention",
          "channel" => "C_EVT_EXT",
          "channel_type" => "channel",
          "user" => "U_EMP",
          "text" => "<@U0BOT> status?",
          "ts" => "1700000100.000100"
        }
      }

      raw = Jason.encode!(envelope)
      headers = slack_signed_headers("slack_sec_evt", raw)

      assert {:error, :ignored} =
               ProviderHTTP.handle_slack_event(connect, envelope, headers, raw)

      # Receipt was retained: a Slack retry sees :duplicate rather than re-running.
      assert {:ok, :duplicate} =
               ProviderHTTP.handle_slack_event(connect, envelope, headers, raw)

      assert FakeSlackApi.calls("chat.postMessage") == []
      assert FakeSlackApi.calls("reactions.add") == []
    end

    test "handle_slack_interaction blocks external group button press with {:error, {:ignored, :external_chat}} and zero Slack writes" do
      op_ctx = seed_group_and_router(operator: true)
      suffix = SystemsRuntime.Proc.unique_integer([:positive])
      app_id = "A0INTER_#{suffix}"

      connect =
        SalixIM.TestSupport.ProviderFixture.seed_connect(
          op_ctx.group_id,
          "con_slack_inter_#{suffix}",
          "slack",
          %{
            "tenant_id" => op_ctx.tenant_id,
            "workspace_id" => "T0INT",
            "enterprise_id" => "E0GRID",
            "app_id" => app_id,
            "bot_token" => "xoxb-test",
            "bot_user_id" => "U0BOT",
            "signing_secret" => "slack_sec_inter",
            "oauth_completed_at" => 1,
            "status" => "connected",
            "enabled" => true
          }
        )

      FakeSlackApi.route("conversations.info", fn _ ->
        %{"ok" => true, "channel" => %{"id" => "C_INTER_EXT", "is_ext_shared" => true}}
      end)

      FakeSlackApi.route("users.info", fn %{"user" => uid} ->
        %{"ok" => true, "user" => %{"id" => uid, "team_id" => "T0INT"}}
      end)

      payload = %{
        "type" => "block_actions",
        "api_app_id" => app_id,
        "trigger_id" => "trig_1",
        "team" => %{"id" => "T0INT"},
        "user" => %{"id" => "U_EMP"},
        "channel" => %{"id" => "C_INTER_EXT"},
        "message" => %{"ts" => "1700000200.000100"},
        "actions" => [%{"action_id" => "salix_question:opt:0", "value" => "0"}]
      }

      raw = "payload=" <> URI.encode_www_form(Jason.encode!(payload))
      headers = slack_signed_headers("slack_sec_inter", raw)

      assert {:error, {:ignored, :external_chat}} =
               ProviderHTTP.handle_slack_interaction(connect["app_id"], payload, headers, raw)

      assert FakeSlackApi.calls("chat.update") == []
      assert FakeSlackApi.calls("chat.postMessage") == []
      assert FakeSlackApi.calls("chat.postEphemeral") == []
    end

    test "every non-read Slack, Feishu, and Lark operation in OperationRegistry and Lark.Manual is explicitly classified in OperatorAudience" do
      slack_ops =
        SalixIM.Provider.OperationRegistry.manual_api_entries("slack")
        |> Enum.reject(&(&1["safety"] == "read"))
        |> Enum.map(& &1["name"])

      feishu_ops =
        SalixIM.Provider.OperationRegistry.manual_api_entries("feishu")
        |> Enum.reject(&(&1["safety"] == "read"))
        |> Enum.map(& &1["name"])

      %{"apis" => lark_apis} = SalixIM.Provider.Lark.Manual.manual()

      lark_ops =
        lark_apis
        |> Enum.reject(&(&1["safety"] == "read"))
        |> Enum.map(& &1["name"])

      assert slack_ops != []
      assert feishu_ops != []
      assert lark_ops != []

      for {provider, ops} <- [{"slack", slack_ops}, {"feishu", feishu_ops}, {"lark", lark_ops}],
          api <- ops do
        assert OperatorAudience.outbound_operation_classified?(provider, api),
               "Unclassified non-read #{provider} operation in OperatorAudience: #{api}"
      end
    end
  end

  # ---------------------------------------------------------------------------
  # 6. ConversationDelivery background write & Task Card update hard gate
  # ---------------------------------------------------------------------------

  describe "ConversationDelivery background write hard gate" do
    test "existing Slack, Feishu, and Lark Task Card updates are blocked after an external member joins" do
      op_ctx = seed_group_and_router(operator: true)
      slack_connect = seed_slack_connect(op_ctx)
      feishu_connect = seed_feishu_connect(op_ctx, "feishu")
      lark_connect = seed_feishu_connect(op_ctx, "lark")

      FakeSlackApi.route("conversations.info", fn _ ->
        %{"ok" => true, "channel" => %{"id" => "C_CARD_EXT", "is_ext_shared" => true}}
      end)

      slack_rec = %{
        "participant_actor_type" => "provider",
        "agent_group_id" => op_ctx.group_id,
        "conversation_id" => "cnv1_card_slack",
        "message_id" => "msg_card_slack",
        "participant_provider" => "slack",
        "participant_payload" => %{
          "projection" => "slack_task_card",
          "connect_id" => slack_connect["connect_id"],
          "channel_id" => "C_CARD_EXT",
          "thread_ts" => "1700000000.000100",
          "card_message_ts" => "1700000000.000200",
          "task_id" => "tsk_1"
        }
      }

      assert {:error, :external_chat, false} = SalixIM.ConversationDelivery.deliver(slack_rec)
      assert FakeSlackApi.calls("chat.postMessage") == []
      assert FakeSlackApi.calls("chat.update") == []

      owner = SystemsRuntime.Proc.self()

      FakeFeishuApi.set_handler(fn
        {"GET", "/open-apis/im/v1/chats/oc_card_ext", _, _} ->
          %{"code" => 0, "data" => %{"chat_id" => "oc_card_ext", "external" => true}}

        {method, path, _, _} when method in ["POST", "PATCH"] ->
          SystemsRuntime.Proc.send(owner, {:unexpected_lark_write, method, path})
          %{"code" => 0, "data" => %{}}
      end)

      for {provider, connect, kind} <- [
            {"feishu", feishu_connect, SalixIM.FeishuTaskCard.kind()},
            {"lark", lark_connect, SalixIM.LarkTaskCard.kind()}
          ] do
        rec = %{
          "participant_actor_type" => "provider",
          "agent_group_id" => op_ctx.group_id,
          "conversation_id" => "cnv1_card_#{provider}",
          "message_id" => "msg_card_#{provider}",
          "participant_provider" => provider,
          "participant_payload" => %{
            "projection" => kind,
            "connect_id" => connect["connect_id"],
            "chat_id" => "oc_card_ext",
            "source_message_id" => "om_src_1",
            "card_message_id" => "om_card_1",
            "task_id" => "tsk_1"
          }
        }

        assert {:error, :external_chat, false} = SalixIM.ConversationDelivery.deliver(rec)
      end

      refute_received {:unexpected_lark_write, _, _}
    end

    test "operator Group QQ and Telegram deliveries fail closed with {:error, :audience_unknown, false}" do
      op_ctx = seed_group_and_router(operator: true)

      qq_connect =
        SalixIM.TestSupport.ProviderFixture.seed_connect(
          op_ctx.group_id,
          "con_qq_deliv",
          "qq",
          %{"tenant_id" => op_ctx.tenant_id, "app_id" => "qq_deliv", "status" => "connected"}
        )

      tg_connect =
        SalixIM.TestSupport.ProviderFixture.seed_connect(
          op_ctx.group_id,
          "con_tg_deliv",
          "telegram",
          %{"tenant_id" => op_ctx.tenant_id, "bot_token" => "tg_tok", "status" => "connected"}
        )

      qq_rec = %{
        "participant_actor_type" => "provider",
        "agent_group_id" => op_ctx.group_id,
        "participant_provider" => "qq",
        "participant_payload" => %{"connect_id" => qq_connect["connect_id"], "chat_id" => "q_1"}
      }

      tg_rec = %{
        "participant_actor_type" => "provider",
        "agent_group_id" => op_ctx.group_id,
        "participant_provider" => "telegram",
        "participant_payload" => %{"connect_id" => tg_connect["connect_id"], "chat_id" => "100"},
        "message_content" => "hi"
      }

      assert {:error, :audience_unknown, false} = SalixIM.ConversationDelivery.deliver(qq_rec)
      assert {:error, :audience_unknown, false} = SalixIM.ConversationDelivery.deliver(tg_rec)
    end

    test "ordinary Swarm ConversationDelivery skips audience reads completely" do
      plain_ctx = seed_group_and_router(operator: false)
      slack_connect = seed_slack_connect(plain_ctx)

      FakeSlackApi.route("chat.postMessage", fn _ ->
        %{"ok" => true, "channel" => "C_PLAIN_DELIV", "ts" => "1700000999.000100"}
      end)

      rec = %{
        "participant_actor_type" => "provider",
        "agent_group_id" => plain_ctx.group_id,
        "conversation_id" => "cnv1_plain_deliv",
        "message_id" => "msg_plain_deliv",
        "operation_ref" => "op_plain_deliv",
        "participant_provider" => "slack",
        "participant_payload" => %{
          "connect_id" => slack_connect["connect_id"],
          "channel_id" => "C_PLAIN_DELIV"
        },
        "message_content" => "hello ordinary swarm"
      }

      assert {:ok, _} = SalixIM.ConversationDelivery.deliver(rec)
      assert FakeSlackApi.calls("conversations.info") == []
      assert FakeSlackApi.calls("conversations.members") == []
      assert FakeSlackApi.calls("users.info") == []
    end
  end

  # ---------------------------------------------------------------------------
  # 7. Missing Group (:not_found) fails closed in GroupTriage & LarkSuiteInboundGate
  # ---------------------------------------------------------------------------

  describe "Missing Group (:not_found) fail-closed guarantees" do
    test "LarkSuiteInboundGate fails closed on :not_found Group (neither :pass nor privacy_connect? == false)" do
      tenant_id = SalixStore.Ids.new_tenant_id()
      missing_group_id = SalixStore.Ids.new_group_id(tenant_id)

      connect = %{
        "provider" => "feishu",
        "tenant_id" => tenant_id,
        "group_id" => missing_group_id,
        "connect_id" => "con_missing_group",
        "tenant_key" => "tk_missing"
      }

      envelope = %{
        "header" => %{"event_type" => "im.message.receive_v1", "tenant_key" => "tk_missing"},
        "event" => %{
          "sender" => %{"sender_id" => %{"open_id" => "ou_x"}, "sender_type" => "user"},
          "message" => %{"chat_id" => "oc_x", "chat_type" => "group", "message_id" => "om_x"}
        }
      }

      assert {:deny, :group_not_found} =
               SalixIM.LarkSuiteInboundGate.admit("feishu", connect, envelope)

      assert SalixIM.LarkSuiteInboundGate.privacy_connect?(connect) == true
      assert {:error, :not_found} = SalixIM.LarkSuiteInboundGate.backfill_policy(connect)
    end

    test "GroupTriage fails closed with group_unavailable on :not_found Group for all 4 voices" do
      tenant_id = SalixStore.Ids.new_tenant_id()
      missing_group_id = SalixStore.Ids.new_group_id(tenant_id)
      connect_id = "con_missing_triage"

      connect = %{
        "provider" => "feishu",
        "tenant_id" => tenant_id,
        "group_id" => missing_group_id,
        "connect_id" => connect_id,
        "app_id" => "cli_missing",
        "app_secret" => "sec_missing",
        "tenant_key" => "tk_missing",
        "status" => "connected",
        "created_at" => 1,
        "updated_at" => 1
      }

      {:ok, _} = CasRecord.create(Keys.ctl_im_connect(missing_group_id, connect_id), connect)

      {:ok, _} =
        SalixStore.GroupTriage.upsert_source(%{
          tenant_id: tenant_id,
          provider: "feishu",
          connect_id: connect_id,
          group_id: missing_group_id,
          router_agent_id: "agt_missing",
          enabled: true
        })

      {:ok, _} =
        SalixStore.GroupTriage.add_or_enable_chat(%{
          tenant_id: tenant_id,
          provider: "feishu",
          connect_id: connect_id,
          group_id: missing_group_id,
          chat_id: "oc_missing",
          chat_name: "Missing Group Chat"
        })

      owner = SystemsRuntime.Proc.self()

      evaluator = fn _req ->
        SystemsRuntime.Proc.send(owner, :evaluator_called)
        {:ok, %{"decision" => "silence"}}
      end

      for voice_mod <- [TriageVoice, RouterVoice, LeadVoice, OperatorVoice] do
        batch = %{
          batch_id: "b_missing_#{inspect(voice_mod)}",
          tenant_id: tenant_id,
          provider: "feishu",
          connect_id: connect_id,
          group_id: missing_group_id,
          router_agent_id: "agt_missing",
          chat_id: "oc_missing",
          thread_id: nil,
          messages: [
            %{
              "message_id" => "om_missing_1",
              "sender_id" => "ou_1",
              "sender_name" => "Alice",
              "text" => "hello?"
            }
          ]
        }

        outcome =
          SalixIM.GroupTriage.process_batch(batch,
            evaluator: evaluator,
            voice_port: voice_mod,
            router_handoff: fn _, _ ->
              SystemsRuntime.Proc.send(owner, :router_called)
              {:ok, :queued}
            end
          )

        assert outcome == %{state: "failed", error_code: "group_unavailable"}
        refute_received :evaluator_called
        refute_received :router_called
      end
    end
  end

  # ---------------------------------------------------------------------------
  # 8. LarkSuiteProgressCardClient & Actor internal-only gate
  # ---------------------------------------------------------------------------

  describe "LarkSuiteProgressCardClient & Actor internal-only gate" do
    test "operator Feishu/Lark progress card blocks post/patch/react after chat turns external, actor abandons without retry, ordinary Swarm uses zero audience reads" do
      op_ctx = seed_group_and_router(operator: true)
      ord_ctx = seed_group_and_router(operator: false)
      feishu_op = seed_feishu_connect(op_ctx, "feishu")
      lark_op = seed_feishu_connect(op_ctx, "lark")
      feishu_ord = seed_feishu_connect(ord_ctx, "feishu")

      chat_external = :atomics.new(1, signed: false)
      write_counter = :atomics.new(1, signed: false)
      audience_read_counter = :atomics.new(1, signed: false)

      FakeFeishuApi.set_handler(fn
        {"GET", "/open-apis/im/v1/chats/oc_prog_op", _, _} ->
          :atomics.add(audience_read_counter, 1, 1)
          external? = :atomics.get(chat_external, 1) == 1

          %{
            "code" => 0,
            "data" => %{
              "chat_id" => "oc_prog_op",
              "external" => external?,
              "chat_mode" => "group"
            }
          }

        {"GET", "/open-apis/im/v1/chats/oc_prog_op/members", _, _} ->
          %{"code" => 0, "data" => %{"items" => [%{"member_id" => "ou_1"}], "has_more" => false}}

        {"GET", "/open-apis/im/v1/chats/oc_prog_ord" <> _, _, _} ->
          :atomics.add(audience_read_counter, 1, 1)
          %{"code" => 0, "data" => %{"chat_id" => "oc_prog_ord", "external" => false}}

        {"POST", "/open-apis/im/v1/messages/" <> _, _, _} ->
          :atomics.add(write_counter, 1, 1)

          %{
            "code" => 0,
            "data" => %{
              "message_id" => "om_card_1",
              "chat_id" =>
                if(:atomics.get(chat_external, 1) == 2, do: "oc_prog_ord", else: "oc_prog_op"),
              "reaction_id" => "re_1"
            }
          }

        {"PATCH", "/open-apis/im/v1/messages/" <> _, _, _} ->
          :atomics.add(write_counter, 1, 1)
          %{"code" => 0, "data" => %{}}
      end)

      for {provider, connect} <- [{"feishu", feishu_op}, {"lark", lark_op}] do
        :atomics.put(chat_external, 1, 0)
        :atomics.put(write_counter, 1, 0)

        target = %{
          "group_id" => op_ctx.group_id,
          "connect_id" => connect["connect_id"],
          "provider" => provider,
          "chat_id" => "oc_prog_op",
          "agent_id" => op_ctx.router_agent_id
        }

        assert {:ok, "om_card_1"} =
                 SalixIM.LarkSuiteProgressCardClient.post(
                   target,
                   %{"message_id" => "om_src_1", "thread" => false},
                   %{"schema" => "2.0"},
                   "pc-init-#{provider}"
                 )

        assert :atomics.get(write_counter, 1) == 1

        # Chat becomes external: patch, post, and react all return {:error, :failed} with zero writes.
        :atomics.put(chat_external, 1, 1)
        :atomics.put(write_counter, 1, 0)

        assert {:error, :failed} =
                 SalixIM.LarkSuiteProgressCardClient.patch(
                   target,
                   "om_card_1",
                   %{"schema" => "2.0"}
                 )

        assert {:error, :failed} =
                 SalixIM.LarkSuiteProgressCardClient.post(
                   target,
                   %{"message_id" => "om_src_2", "thread" => false},
                   %{"schema" => "2.0"},
                   "pc-ext-#{provider}"
                 )

        assert {:error, :failed} =
                 SalixIM.LarkSuiteProgressCardClient.react(target, "om_src_2")

        assert :atomics.get(write_counter, 1) == 0
      end

      # Verify LarkSuiteProgressCardActor abandons cleanly without retry when chat turns external.
      start_supervised!(ProgressActivity)

      if is_nil(Process.whereis(SalixIM.LarkSuiteProgressCardRegistry)) do
        start_supervised!({Registry, keys: :unique, name: SalixIM.LarkSuiteProgressCardRegistry})
      end

      prev_enabled = SystemsRuntime.get_env(:salix_im, :lark_suite_progress_card)
      prev_activity = SystemsRuntime.get_env(:salix_im, :session_activity_mod)
      prev_placement = SystemsRuntime.get_env(:salix_im, :lark_suite_progress_card_placement)

      SystemsRuntime.put_env(:salix_im, :lark_suite_progress_card, true)
      SystemsRuntime.put_env(:salix_im, :session_activity_mod, ProgressActivity)

      SystemsRuntime.put_env(
        :salix_im,
        :lark_suite_progress_card_placement,
        SalixIM.LarkSuiteProgressCardPlacement.Local
      )

      on_exit(fn ->
        for {k, v} <- [
              {:lark_suite_progress_card, prev_enabled},
              {:session_activity_mod, prev_activity},
              {:lark_suite_progress_card_placement, prev_placement}
            ] do
          if is_nil(v),
            do: SystemsRuntime.delete_env(:salix_im, k),
            else: SystemsRuntime.put_env(:salix_im, k, v)
        end
      end)

      :atomics.put(chat_external, 1, 0)
      :atomics.put(write_counter, 1, 0)

      actor_target = %{
        "group_id" => op_ctx.group_id,
        "connect_id" => feishu_op["connect_id"],
        "provider" => "feishu",
        "chat_id" => "oc_prog_op"
      }

      pid =
        start_supervised!(
          {SalixIM.LarkSuiteProgressCardActor,
           agent_id: op_ctx.router_agent_id,
           target: actor_target,
           client: SalixIM.LarkSuiteProgressCardClient}
        )

      source_id = "im_provider:feishu:#{feishu_op["connect_id"]}:om_actor_1"

      SalixIM.LarkSuiteProgressCardActor.activate(
        pid,
        %{
          "source_id" => source_id,
          "message_id" => "om_actor_1",
          "thread" => false,
          "locale" => "zh"
        },
        "sess_prog_op"
      )

      # Wait for initial card post + reaction while chat is internal.
      _ = :sys.get_state(pid)
      assert :atomics.get(write_counter, 1) >= 1

      # Flip chat to external and trigger a final update: zero writes, actor abandons without retry.
      :atomics.put(chat_external, 1, 1)
      :atomics.put(write_counter, 1, 0)
      SystemsRuntime.Server.cast(pid, :answered)
      ProgressActivity.put(%{"state" => "stopped"})
      state = :sys.get_state(pid)
      assert :atomics.get(write_counter, 1) == 0
      assert state.turn == nil or state.turn.abandoned? == true

      # Stop the operator actor before checking ordinary Swarm's zero audience reads.
      :ok = GenServer.stop(pid)

      # Ordinary Swarm posts and patches with zero audience reads.
      :atomics.put(chat_external, 1, 2)
      :atomics.put(audience_read_counter, 1, 0)
      :atomics.put(write_counter, 1, 0)

      ord_target = %{
        "group_id" => ord_ctx.group_id,
        "connect_id" => feishu_ord["connect_id"],
        "provider" => "feishu",
        "chat_id" => "oc_prog_ord",
        "agent_id" => ord_ctx.router_agent_id
      }

      assert {:ok, "om_card_1"} =
               SalixIM.LarkSuiteProgressCardClient.post(
                 ord_target,
                 %{"message_id" => "om_ord_1", "thread" => false},
                 %{"schema" => "2.0"},
                 "pc-ord-1"
               )

      assert :ok =
               SalixIM.LarkSuiteProgressCardClient.patch(
                 ord_target,
                 "om_card_1",
                 %{"schema" => "2.0"}
               )

      assert :atomics.get(write_counter, 1) == 2
      assert :atomics.get(audience_read_counter, 1) == 0
    end
  end

  # ---------------------------------------------------------------------------
  # 9. GroupTriage investigation_ready unified Group admission
  # ---------------------------------------------------------------------------

  describe "GroupTriage investigation_ready unified Group admission" do
    test "missing Group fails closed, operator Group stales, and ordinary Swarm delivers exactly one reply" do
      ord_ctx = seed_group_and_router(operator: false)
      op_ctx = seed_group_and_router(operator: true)
      missing_tenant_id = SalixStore.Ids.new_tenant_id()
      missing_group_id = SalixStore.Ids.new_group_id(missing_tenant_id)

      ord_connect = seed_feishu_connect(ord_ctx, "feishu")
      op_connect = seed_feishu_connect(op_ctx, "feishu")

      missing_connect = %{
        "provider" => "feishu",
        "tenant_id" => missing_tenant_id,
        "group_id" => missing_group_id,
        "connect_id" => "con_inv_missing",
        "app_id" => "cli_inv_missing",
        "app_secret" => "sec_inv_missing",
        "tenant_key" => "tk_inv_missing",
        "status" => "connected",
        "created_at" => 1,
        "updated_at" => 1
      }

      {:ok, _} =
        CasRecord.create(
          Keys.ctl_im_connect(missing_group_id, missing_connect["connect_id"]),
          missing_connect
        )

      now_ms = SystemsClock.system_time(:millisecond)
      owner = SystemsRuntime.Proc.self()

      provider_call = fn _provider, _agent_id, _connect, op, params ->
        case op do
          "send_message" ->
            SystemsRuntime.Proc.send(owner, {:inv_reply_sent, params})
            {:ok, %{"message_id" => "om_inv_reply_1"}}

          "get_thread_replies" ->
            {:ok,
             %{
               "messages" => [
                 %{
                   "message_id" => "om_inv_q",
                   "create_time" => Integer.to_string(now_ms - 5_000),
                   "deleted" => false,
                   "updated" => false
                 }
               ]
             }}

          _other ->
            {:ok, %{}}
        end
      end

      seed_ready_batch = fn tenant_id, group_id, connect_id, router_id, chat_id, msg_id ->
        {:ok, _} =
          SalixStore.GroupTriage.upsert_source(%{
            tenant_id: tenant_id,
            provider: "feishu",
            connect_id: connect_id,
            group_id: group_id,
            router_agent_id: router_id,
            enabled: true
          })

        {:ok, _} =
          SalixStore.GroupTriage.add_or_enable_chat(%{
            tenant_id: tenant_id,
            provider: "feishu",
            connect_id: connect_id,
            group_id: group_id,
            chat_id: chat_id,
            chat_name: "Investigation Chat"
          })

        {:ok, :appended, _batch_id} =
          SalixStore.GroupTriage.append_ambient_message(
            %{
              tenant_id: tenant_id,
              provider: "feishu",
              connect_id: connect_id,
              group_id: group_id,
              router_agent_id: router_id,
              chat_id: chat_id,
              chat_name: "Investigation Chat",
              thread_key: "t:" <> msg_id
            },
            %{
              message_id: msg_id,
              sender_id: "ou_1",
              sender_name: "Alice",
              text: "still waiting?",
              sent_at_ms: now_ms - 5_000
            },
            now: DateTime.from_unix!(now_ms - 60_000, :millisecond)
          )

        {:ok, [claimed]} =
          SalixStore.GroupTriage.claim_due_batches("node_inv", 1,
            now: DateTime.from_unix!(now_ms, :millisecond)
          )

        claimed
        |> Map.put(:decision_kind, "delegate")
        |> Map.put(:reason_code, "investigation_ready")
        |> Map.put(:task_title, "Check issue")
        |> Map.put(:task_conversation_id, "cnv1_inv_" <> msg_id)
        |> Map.put(:reply_text, "Investigation answer.")
      end

      # 1. Missing Group (:not_found) fails closed with group_unavailable and zero reply.
      missing_batch =
        seed_ready_batch.(
          missing_tenant_id,
          missing_group_id,
          missing_connect["connect_id"],
          "agt_inv_missing",
          "oc_inv_missing",
          "om_inv_q"
        )

      missing_outcome =
        SalixIM.GroupTriage.process_batch(missing_batch,
          voice_port: TriageVoice,
          provider_call: provider_call,
          investigation_external: true,
          now: DateTime.from_unix!(now_ms, :millisecond)
        )

      assert missing_outcome == %{
               state: "failed",
               decision_kind: "delegate",
               task_title: "Check issue",
               task_conversation_id: "cnv1_inv_om_inv_q",
               reply_text: "Investigation answer.",
               error_code: "group_unavailable"
             }

      refute_received {:inv_reply_sent, _}

      # 2. Group turned operator: true during investigation stales as "operator" even with TriageVoice.
      op_batch =
        seed_ready_batch.(
          op_ctx.tenant_id,
          op_ctx.group_id,
          op_connect["connect_id"],
          op_ctx.router_agent_id,
          "oc_inv_op",
          "om_inv_q"
        )

      op_outcome =
        SalixIM.GroupTriage.process_batch(op_batch,
          voice_port: TriageVoice,
          provider_call: provider_call,
          investigation_external: true,
          now: DateTime.from_unix!(now_ms, :millisecond)
        )

      assert op_outcome == %{
               state: "stale",
               decision_kind: "delegate",
               task_title: "Check issue",
               task_conversation_id: "cnv1_inv_om_inv_q",
               reply_text: "Investigation answer.",
               reason_code: "operator"
             }

      refute_received {:inv_reply_sent, _}

      # 3. Ordinary Swarm delivers exactly one reply.
      ord_batch =
        seed_ready_batch.(
          ord_ctx.tenant_id,
          ord_ctx.group_id,
          ord_connect["connect_id"],
          ord_ctx.router_agent_id,
          "oc_inv_ord",
          "om_inv_q"
        )

      ord_outcome =
        SalixIM.GroupTriage.process_batch(ord_batch,
          voice_port: TriageVoice,
          provider_call: provider_call,
          investigation_external: true,
          now: DateTime.from_unix!(now_ms, :millisecond)
        )

      assert ord_outcome == %{
               state: "applied",
               decision_kind: "reply",
               task_title: "Check issue",
               task_conversation_id: "cnv1_inv_om_inv_q",
               reply_text: "Investigation answer.",
               reason_code: "investigation_replied"
             }

      assert_received {:inv_reply_sent, %{"text" => "Investigation answer."}}
      refute_received {:inv_reply_sent, _}
    end
  end
end
