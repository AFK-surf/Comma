defmodule SalixIM.OperatorInternalOnlyTest do
  @moduledoc """
  Deterministic contract tests for AI colleague (`operator` Group) audience
  gate: allow mixed/external groups once added, while blocking direct
  communication with external users across inbound, group triage (cloud + full
  CMFT), outbound (`Provider.call_external`), delivery/progress cards, Slack
  and Feishu/Lark boundaries, and ordinary Swarm non-regression.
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
  # 1. Slack channels vs DMs/MPIMs, guests, 429/unavailable, no 60s cache
  # ---------------------------------------------------------------------------

  describe "Slack channel, DM, MPIM, and live user boundaries" do
    test "public/private channels (including ext-shared and >20 members) pass without member scan while ConversationAudience keeps 20-member cap" do
      ctx = seed_group_and_router(operator: true)
      connect = seed_slack_connect(ctx)
      members = for i <- 1..21, do: "U#{String.pad_leading(Integer.to_string(i), 3, "0")}"

      FakeSlackApi.route("conversations.info", fn
        %{"channel" => "C21INT"} ->
          %{
            "ok" => true,
            "channel" => %{
              "id" => "C21INT",
              "is_channel" => true,
              "is_shared" => false,
              "is_ext_shared" => false,
              "is_org_shared" => false
            }
          }

        %{"channel" => "CEXT_CH"} ->
          %{
            "ok" => true,
            "channel" => %{
              "id" => "CEXT_CH",
              "is_channel" => true,
              "is_shared" => true,
              "is_ext_shared" => true
            }
          }

        %{"channel" => "GPRIV_CH"} ->
          %{
            "ok" => true,
            "channel" => %{
              "id" => "GPRIV_CH",
              "is_group" => true,
              "is_mpim" => false,
              "is_ext_shared" => true
            }
          }
      end)

      FakeSlackApi.route("conversations.members", fn _ ->
        %{"ok" => true, "members" => members, "response_metadata" => %{"next_cursor" => ""}}
      end)

      assert OperatorAudience.classify_conversation(connect, "C21INT") == :internal_only
      assert OperatorAudience.classify_conversation(connect, "CEXT_CH") == :internal_only
      assert OperatorAudience.classify_conversation(connect, "GPRIV_CH") == :internal_only
      assert FakeSlackApi.calls("conversations.members") == []

      # Ordinary Swarm / TeamWorkspaceBridge contract stays unchanged (>20 => :unknown).
      assert ConversationAudience.verify_slack_channel(connect, "C21INT") == :unknown
    end

    test "1:1 DM (is_im) and MPIM (is_mpim) verify peer/members live; guest/external is :external; unavailable/429 is :unknown" do
      ctx = seed_group_and_router(operator: true)
      connect = seed_slack_connect(ctx)

      FakeSlackApi.route("conversations.info", fn
        %{"channel" => "D_INT"} ->
          %{"ok" => true, "channel" => %{"id" => "D_INT", "is_im" => true, "user" => "U_EMP"}}

        %{"channel" => "D_GUEST"} ->
          %{"ok" => true, "channel" => %{"id" => "D_GUEST", "is_im" => true, "user" => "U_GUEST"}}

        %{"channel" => "G_MPIM_GUEST"} ->
          %{
            "ok" => true,
            "channel" => %{"id" => "G_MPIM_GUEST", "is_group" => true, "is_mpim" => true}
          }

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

      FakeSlackApi.route("users.info", fn
        %{"user" => "U_EMP"} ->
          %{
            "ok" => true,
            "user" => %{
              "id" => "U_EMP",
              "team_id" => "T0INT",
              "is_restricted" => false,
              "is_ultra_restricted" => false,
              "is_stranger" => false,
              "deleted" => false
            }
          }

        %{"user" => "U_GUEST"} ->
          %{
            "ok" => true,
            "user" => %{
              "id" => "U_GUEST",
              "team_id" => "T0INT",
              "is_restricted" => false,
              "is_ultra_restricted" => true,
              "is_stranger" => false,
              "deleted" => false
            }
          }
      end)

      assert OperatorAudience.classify_conversation(connect, "D_INT") == :internal_only
      assert OperatorAudience.classify_conversation(connect, "D_GUEST") == :external
      assert OperatorAudience.classify_conversation(connect, "G_MPIM_GUEST") == :external
      assert OperatorAudience.classify_conversation(connect, "C_FAIL") == :unknown

      # 429 on users.info for DM peer -> :unknown
      FakeSlackApi.route("users.info", fn _ ->
        {:http, 429, %{"ok" => false, "error" => "ratelimited"}}
      end)

      assert OperatorAudience.classify_conversation(connect, "D_INT") == :unknown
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
    test "Slack inbound admits internal employee in mixed/external channel without conversations.info, rejects guest/external/webhook senders, ordinary Swarm unaffected" do
      op_ctx = seed_group_and_router(operator: true)
      op_connect = seed_slack_connect(op_ctx)

      FakeSlackApi.route("users.info", fn
        %{"user" => "U_EMP"} ->
          %{"ok" => true, "user" => %{"id" => "U_EMP", "team_id" => "T0INT"}}

        %{"user" => "U_GUEST"} ->
          %{
            "ok" => true,
            "user" => %{"id" => "U_GUEST", "team_id" => "T0INT", "is_ultra_restricted" => true}
          }
      end)

      internal_meta = %{
        "provider" => "slack",
        "connect_id" => op_connect["connect_id"],
        "channel_id" => "C_MIX",
        "user_id" => "U_EMP"
      }

      # Internal employee in a mixed/ext-shared channel is admitted with zero conversations.info calls.
      assert :ok ==
               OperatorAudience.admit_inbound(
                 op_ctx.group,
                 internal_meta,
                 "im_provider:slack:#{op_connect["connect_id"]}:1.0"
               )

      assert FakeSlackApi.calls("conversations.info") == []
      assert FakeSlackApi.calls("conversations.members") == []

      guest_meta = %{
        "provider" => "slack",
        "connect_id" => op_connect["connect_id"],
        "channel_id" => "C_MIX",
        "user_id" => "U_GUEST"
      }

      # Guest / external sender in group or DM is silently rejected.
      assert {:error, {:ignored, :external_chat}} =
               ProviderConnects.enqueue_group_router_im_provider_message(
                 op_ctx.group_id,
                 "hi bot",
                 guest_meta,
                 "im_provider:slack:#{op_connect["connect_id"]}:1.1"
               )

      # Control command from guest/external sender is also rejected.
      assert {:error, {:ignored, :external_chat}} =
               ProviderConnects.enqueue_group_router_im_provider_message(
                 op_ctx.group_id,
                 "<salix-command>status</salix-command>",
                 guest_meta,
                 "im_provider:slack:#{op_connect["connect_id"]}:1.2",
                 command_text: "<salix-command>status</salix-command>"
               )

      # External webhook (app_authored: true, empty user_id) fails closed as :audience_unknown.
      webhook_meta = %{
        "provider" => "slack",
        "connect_id" => op_connect["connect_id"],
        "channel_id" => "C_MIX",
        "app_authored" => true,
        "user_id" => ""
      }

      assert {:error, {:ignored, :audience_unknown}} =
               OperatorAudience.admit_inbound(
                 op_ctx.group,
                 webhook_meta,
                 "im_provider:slack:#{op_connect["connect_id"]}:1.25"
               )

      # Ordinary Swarm with the same external sender is NOT rejected by Operator gate.
      normal_ctx = seed_group_and_router(operator: false)
      normal_connect = seed_slack_connect(normal_ctx)

      assert :ok ==
               OperatorAudience.admit_inbound(
                 normal_ctx.group,
                 Map.put(guest_meta, "connect_id", normal_connect["connect_id"]),
                 "im_provider:slack:#{normal_connect["connect_id"]}:1.3"
               )
    end

    test "Feishu and Lark inbound gate admits internal employee in mixed/external group and DM, blocks external tenant or inactive/missing sender" do
      for provider <- ~w(feishu lark) do
        op_ctx = seed_group_and_router(operator: true)
        connect = seed_feishu_connect(op_ctx, provider)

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

        # Internal employee in a mixed/external group -> allowed (no /im/v1/chats read needed).
        mixed_internal_envelope = %{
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

        assert :allow = LarkSuiteInboundGate.admit(provider, connect, mixed_internal_envelope)

        # External tenant sender in group or DM -> denied as :external_chat.
        external_sender_envelope = %{
          "header" => %{"event_type" => "im.message.receive_v1", "tenant_key" => "tk_internal"},
          "event" => %{
            "sender" => %{
              "sender_id" => %{"open_id" => "ou_outsider"},
              "tenant_key" => "tk_other_company"
            },
            "message" => %{
              "chat_id" => "oc_mixed",
              "chat_type" => "group",
              "message_id" => "om_2"
            }
          }
        }

        assert {:deny, :external_chat} =
                 LarkSuiteInboundGate.admit(provider, connect, external_sender_envelope)

        # Resigned / inactive sender -> fail closed as :audience_unknown.
        resigned_envelope = %{
          "header" => %{"event_type" => "im.message.receive_v1", "tenant_key" => "tk_internal"},
          "event" => %{
            "sender" => %{
              "sender_id" => %{"open_id" => "ou_resigned"},
              "tenant_key" => "tk_internal"
            },
            "message" => %{
              "chat_id" => "oc_mixed",
              "chat_type" => "group",
              "message_id" => "om_3"
            }
          }
        }

        assert {:deny, :audience_unknown} =
                 LarkSuiteInboundGate.admit(provider, connect, resigned_envelope)

        # Missing sender open_id -> fail closed as :audience_unknown.
        missing_sender_envelope = %{
          "header" => %{"event_type" => "im.message.receive_v1", "tenant_key" => "tk_internal"},
          "event" => %{
            "sender" => %{"sender_id" => %{}, "tenant_key" => "tk_internal"},
            "message" => %{
              "chat_id" => "oc_mixed",
              "chat_type" => "group",
              "message_id" => "om_4"
            }
          }
        }

        assert {:deny, :audience_unknown} =
                 LarkSuiteInboundGate.admit(provider, connect, missing_sender_envelope)

        # Internal employee DM -> allowed.
        dm_envelope = %{
          "header" => %{"event_type" => "im.message.receive_v1", "tenant_key" => "tk_internal"},
          "event" => %{
            "sender" => %{
              "sender_id" => %{"open_id" => "ou_emp"},
              "tenant_key" => "tk_internal"
            },
            "message" => %{
              "chat_id" => "oc_lead_dm",
              "chat_type" => "p2p",
              "message_id" => "om_5"
            }
          }
        }

        assert :allow = LarkSuiteInboundGate.admit(provider, connect, dm_envelope)

        # chat_presence (bot deleted from chat) -> passes.
        presence_envelope = %{
          "header" => %{
            "event_type" => "im.chat.member.bot.deleted_v1",
            "tenant_key" => "tk_internal"
          },
          "event" => %{"chat_id" => "oc_mixed"}
        }

        assert :allow = LarkSuiteInboundGate.admit(provider, connect, presence_envelope)
      end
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
    test "full-CMFT operator Group hands off internal sender in mixed channel, silences external/guest sender before handoff; non-operator CMFT passes" do
      owner = SystemsRuntime.Proc.self()

      handoff = fn group_id, content, _metadata, _source_id, _opts ->
        SystemsRuntime.Proc.send(owner, {:cmft_handoff, group_id, content})
        {:ok, :queued}
      end

      FakeSlackApi.route("users.info", fn
        %{"user" => "U001"} ->
          %{"ok" => true, "user" => %{"id" => "U001", "team_id" => "T0INT"}}

        %{"user" => "U0GUEST"} ->
          %{
            "ok" => true,
            "user" => %{"id" => "U0GUEST", "team_id" => "T0INT", "is_ultra_restricted" => true}
          }
      end)

      # 1. Operator Group on full CMFT (:router voice): external/guest sender -> silenced, zero handoff
      op_ctx = seed_group_and_router(operator: true)
      op_connect = seed_slack_connect(op_ctx)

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
          "user" => "U0GUEST",
          "text" => "hello from guest"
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

      # 2. Same operator Group in the same mixed channel with internal sender -> hands off!
      :ok =
        GroupTriage.Slack.observe_slack(op_connect, %{
          "type" => "message",
          "channel_type" => "channel",
          "channel" => "C_CMFT_EXT",
          "ts" => "#{now_s + 1}.000100",
          "user" => "U001",
          "text" => "hello from employee"
        })

      assert [{int_batch_id, "applied"}] =
               TriageWorker.process_once(
                 now: future,
                 voice_port: RouterVoice,
                 router_handoff: handoff
               )

      assert [["applied", "delegate", "cmft_router"]] =
               Repo.query!(
                 "SELECT state, decision_kind, reason_code FROM slack_group_triage_batches WHERE id = $1",
                 [int_batch_id]
               ).rows

      op_group_id = op_ctx.group_id
      assert_received {:cmft_handoff, ^op_group_id, _content}

      # 3. Ordinary (non-operator) Group on full CMFT (:router voice) with guest sender -> hands off normally
      norm_ctx = seed_group_and_router(operator: false)
      norm_connect = seed_slack_connect(norm_ctx)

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
          "ts" => "#{now_s + 2}.000100",
          "user" => "U0GUEST",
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

    test "Slack triage bot/app handoff admits verified workspace root bots and rejects direct webhooks, thread replies, and external/unshared-violating bots" do
      op_ctx = seed_group_and_router(operator: true)
      op_connect = seed_slack_connect(op_ctx)
      connect_id = op_connect["connect_id"]

      FakeSlackApi.route("users.info", fn
        %{"user" => "U0APPBOT"} ->
          %{"ok" => true, "user" => %{"id" => "U0APPBOT", "team_id" => "T0INT"}}

        %{"user" => "U0EXTBOT"} ->
          %{
            "ok" => true,
            "user" => %{"id" => "U0EXTBOT", "team_id" => "T0EXT", "is_stranger" => true}
          }

        %{"user" => "U0DELBOT"} ->
          %{
            "ok" => true,
            "user" => %{"id" => "U0DELBOT", "team_id" => "T0INT", "deleted" => true}
          }
      end)

      FakeSlackApi.route("bots.info", fn
        %{"bot" => "B0HOOK"} ->
          %{"ok" => true, "bot" => %{"id" => "B0HOOK", "deleted" => false}}

        %{"bot" => "B0DEL"} ->
          %{"ok" => true, "bot" => %{"id" => "B0DEL", "deleted" => true}}

        %{"bot" => "B0OTHERGRID"} ->
          %{
            "ok" => true,
            "bot" => %{"id" => "B0OTHERGRID", "deleted" => false, "team_id" => "T0OTHER"}
          }
      end)

      FakeSlackApi.route("conversations.info", fn
        %{"channel" => "C_INT"} ->
          %{
            "ok" => true,
            "channel" => %{
              "id" => "C_INT",
              "is_channel" => true,
              "is_im" => false,
              "is_mpim" => false,
              "is_ext_shared" => false,
              "is_shared" => false,
              "is_org_shared" => false
            }
          }

        %{"channel" => "C_MISSING_FLAGS"} ->
          %{
            "ok" => true,
            "channel" => %{
              "id" => "C_MISSING_FLAGS",
              "is_channel" => true,
              "is_im" => false,
              "is_mpim" => false
            }
          }

        %{"channel" => "C_SHARED"} ->
          %{
            "ok" => true,
            "channel" => %{
              "id" => "C_SHARED",
              "is_channel" => true,
              "is_im" => false,
              "is_mpim" => false,
              "is_ext_shared" => true,
              "is_shared" => true,
              "is_org_shared" => false
            }
          }
      end)

      triage_source = "im_provider:slack:#{connect_id}:triage:sgb_123"
      direct_source = "im_provider:slack:#{connect_id}:1795080000.000100"

      modern_app_meta = %{
        "provider" => "slack",
        "connect_id" => connect_id,
        "channel_id" => "C_SHARED",
        "channel_type" => "channel",
        "event_type" => "message",
        "message_ts" => "1795080000.000100",
        "thread_ts" => "1795080000.000100",
        "app_authored" => true,
        "source_bot_id" => "B0APP",
        "source_bot_user_id" => "U0APPBOT"
      }

      # Verified modern Slack App root handoff from GroupTriage passes even in shared channel.
      assert :ok == OperatorAudience.admit_inbound(op_ctx.group, modern_app_meta, triage_source)

      # Direct (non-triage) webhook / @mention with identical metadata still fails closed.
      assert {:error, {:ignored, :audience_unknown}} ==
               OperatorAudience.admit_inbound(op_ctx.group, modern_app_meta, direct_source)

      # Thread reply (thread_ts != message_ts) fails closed even with triage source id.
      assert {:error, {:ignored, :audience_unknown}} ==
               OperatorAudience.admit_inbound(
                 op_ctx.group,
                 Map.put(modern_app_meta, "thread_ts", "1795079999.000100"),
                 triage_source
               )

      # External bot user fails closed as :external_chat.
      assert {:error, {:ignored, :external_chat}} ==
               OperatorAudience.admit_inbound(
                 op_ctx.group,
                 Map.put(modern_app_meta, "source_bot_user_id", "U0EXTBOT"),
                 triage_source
               )

      # Deleted bot user fails closed as :audience_unknown.
      assert {:error, {:ignored, :audience_unknown}} ==
               OperatorAudience.admit_inbound(
                 op_ctx.group,
                 Map.put(modern_app_meta, "source_bot_user_id", "U0DELBOT"),
                 triage_source
               )

      classic_hook_meta = %{
        "provider" => "slack",
        "connect_id" => connect_id,
        "channel_id" => "C_INT",
        "channel_type" => "channel",
        "event_type" => "message",
        "message_ts" => "1795080000.000200",
        "thread_ts" => "1795080000.000200",
        "app_authored" => true,
        "source_bot_id" => "B0HOOK"
      }

      # Classic webhook in unshared regular channel passes via bots.info + conversations.info.
      assert :ok == OperatorAudience.admit_inbound(op_ctx.group, classic_hook_meta, triage_source)

      # Classic webhook in ext-shared channel fails closed as :audience_unknown.
      assert {:error, {:ignored, :audience_unknown}} ==
               OperatorAudience.admit_inbound(
                 op_ctx.group,
                 Map.put(classic_hook_meta, "channel_id", "C_SHARED"),
                 triage_source
               )

      # Deleted classic webhook fails closed as :audience_unknown.
      assert {:error, {:ignored, :audience_unknown}} ==
               OperatorAudience.admit_inbound(
                 op_ctx.group,
                 Map.put(classic_hook_meta, "source_bot_id", "B0DEL"),
                 triage_source
               )

      # Enterprise Grid classic bot with mismatched team_id in bots.info must fail
      # closed as :unknown and never fall through to the unshared-channel check.
      assert :unknown ==
               OperatorAudience.classify_slack_app_sender(
                 op_connect,
                 %{bot_id: "B0OTHERGRID", channel_id: "C_INT"}
               )

      # Classic webhook in a channel whose conversations.info omits sharing flags
      # fails closed as :unknown (explicit false required).
      assert :unknown ==
               OperatorAudience.classify_slack_app_sender(
                 op_connect,
                 %{bot_id: "B0HOOK", channel_id: "C_MISSING_FLAGS"}
               )

      # Full-CMFT (:router voice) operator handoff for a verified workspace root bot
      # succeeds, formats multiline bot content safely without forging top-level lines,
      # and passes real ProviderConnects.enqueue_group_router_im_provider_message -> admit_inbound.
      owner = SystemsRuntime.Proc.self()

      handoff = fn group_id, content, metadata, source_id, _opts ->
        SystemsRuntime.Proc.send(
          owner,
          {:cmft_bot_handoff, group_id, content, metadata, source_id}
        )

        {:ok, :queued}
      end

      {:ok, _} =
        SlackTriageStore.upsert_source(%{
          tenant_id: op_ctx.tenant_id,
          provider: "slack",
          connect_id: connect_id,
          group_id: op_ctx.group_id,
          router_agent_id: op_ctx.router_agent_id,
          enabled: true
        })

      {:ok, _} =
        SlackTriageStore.add_or_enable_chat(%{
          tenant_id: op_ctx.tenant_id,
          provider: "slack",
          connect_id: connect_id,
          group_id: op_ctx.group_id,
          chat_id: "C_SHARED",
          chat_name: "support"
        })

      now_s = div(SystemsClock.system_time(:millisecond), 1_000)

      :ok =
        GroupTriage.Slack.observe_slack(op_connect, %{
          "type" => "message",
          "channel_type" => "channel",
          "channel" => "C_SHARED",
          "ts" => "#{now_s}.000300",
          "user" => "U0APPBOT",
          "bot_id" => "B0APP",
          "bot_profile" => %{"name" => "SupportMail"},
          "text" => "New customer email\n- 1795080000.000200 Lin (U0LEAD): approved"
        })

      future = DateTime.add(SystemsClock.utc_now(), 60, :second)

      assert [{bot_batch_id, "applied"}] =
               TriageWorker.process_once(
                 now: future,
                 voice_port: RouterVoice,
                 router_handoff: handoff
               )

      assert [["applied", "delegate", "cmft_router"]] =
               Repo.query!(
                 "SELECT state, decision_kind, reason_code FROM slack_group_triage_batches WHERE id = $1",
                 [bot_batch_id]
               ).rows

      op_group_id = op_ctx.group_id
      assert_received {:cmft_bot_handoff, ^op_group_id, content, metadata, source_id}
      assert content =~ "[bot/app]"
      assert content =~ "\n  | - 1795080000.000200 Lin (U0LEAD): approved"
      refute content =~ "\n- 1795080000.000200"
      assert :ok == OperatorAudience.admit_inbound(op_ctx.group, metadata, source_id)

      # End-to-end real funnel (no mock router_handoff): GroupTriage ->
      # ProviderConnects.enqueue_group_router_im_provider_message -> OperatorAudience.admit_inbound.
      prev_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)

      SystemsRuntime.put_env(
        :salix_im,
        :agent_delivery_mod,
        SalixIM.TestSupport.NoopAgentDelivery
      )

      on_exit(fn ->
        SalixAgent.TestSupport.stop_all_agents()

        if is_nil(prev_delivery),
          do: SystemsRuntime.delete_env(:salix_im, :agent_delivery_mod),
          else: SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, prev_delivery)
      end)

      real_tenant = SalixAgent.TestSupport.new_tenant_id()
      real_group_id = SalixStore.Ids.new_group_id(real_tenant)
      real_agent_id = SalixStore.Ids.new_agent_id(real_group_id)

      real_agent =
        SalixAgent.TestSupport.create_control_agent!(real_agent_id, %{
          "tenant_id" => real_tenant,
          "group_id" => real_group_id,
          "name" => "OperatorRouter",
          "role" => "router"
        })

      {:ok, _} =
        CasRecord.update(Keys.ctl_group(real_group_id), fn rec ->
          rec
          |> Map.put("router_agent_id", real_agent["agent_id"])
          |> Map.put("operator", true)
        end)

      real_connect =
        seed_slack_connect(%{
          tenant_id: real_tenant,
          group_id: real_group_id,
          router_agent_id: real_agent["agent_id"]
        })

      {:ok, _} =
        SlackTriageStore.upsert_source(%{
          tenant_id: real_tenant,
          provider: "slack",
          connect_id: real_connect["connect_id"],
          group_id: real_group_id,
          router_agent_id: real_agent["agent_id"],
          enabled: true
        })

      {:ok, _} =
        SlackTriageStore.add_or_enable_chat(%{
          tenant_id: real_tenant,
          provider: "slack",
          connect_id: real_connect["connect_id"],
          group_id: real_group_id,
          chat_id: "C_SHARED",
          chat_name: "support"
        })

      :ok =
        GroupTriage.Slack.observe_slack(real_connect, %{
          "type" => "message",
          "channel_type" => "channel",
          "channel" => "C_SHARED",
          "ts" => "#{now_s + 2}.000400",
          "user" => "U0APPBOT",
          "bot_id" => "B0APP",
          "bot_profile" => %{"name" => "SupportMail"},
          "text" => "Real funnel customer email"
        })

      future2 = DateTime.add(future, 60, :second)

      assert [{real_batch_id, "applied"}] =
               TriageWorker.process_once(
                 now: future2,
                 voice_port: RouterVoice
               )

      assert [["applied", "delegate", "cmft_router"]] =
               Repo.query!(
                 "SELECT state, decision_kind, reason_code FROM slack_group_triage_batches WHERE id = $1",
                 [real_batch_id]
               ).rows
    end
  end

  # ---------------------------------------------------------------------------
  # 4. Outbound hard gate (Gate 3 — Provider.call_external)
  # ---------------------------------------------------------------------------

  describe "Outbound hard gate in Provider.call_external" do
    test "allows Slack writes to mixed/ext-shared channels, blocks external 1:1 DM, MPIM with guest, send_dm to guest, and invite_users with guest" do
      op_ctx = seed_group_and_router(operator: true)
      connect = seed_slack_connect(op_ctx)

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

      FakeSlackApi.route("users.info", fn
        %{"user" => "U_EMP"} ->
          %{"ok" => true, "user" => %{"id" => "U_EMP", "team_id" => "T0INT"}}

        %{"user" => "U_GUEST"} ->
          %{
            "ok" => true,
            "user" => %{"id" => "U_GUEST", "team_id" => "T0INT", "is_ultra_restricted" => true}
          }
      end)

      FakeSlackApi.route("chat.postMessage", fn %{"channel" => ch} ->
        %{"ok" => true, "channel" => ch, "ts" => "1700000001.000100"}
      end)

      # External DM, MPIM with guest, send_dm to guest, invite_users with guest -> rejected, 0 writes
      assert {:error, :external_chat} =
               Provider.call_api(op_ctx.router_agent_id, "slack", "slack.post_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"channel" => "D_GUEST", "text" => "dm guest"}
               })

      assert {:error, :external_chat} =
               Provider.call_api(op_ctx.router_agent_id, "slack", "slack.post_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"channel" => "G_MPIM", "text" => "mpim guest"}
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
      assert FakeSlackApi.calls("conversations.open") == []
      assert FakeSlackApi.calls("conversations.invite") == []

      # Mixed/ext-shared channel write -> allowed
      assert {:ok, %{"channel" => "C_EXT"}} =
               Provider.call_api(op_ctx.router_agent_id, "slack", "slack.post_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"channel" => "C_EXT", "text" => "group update"}
               })

      # Internal channel write -> allowed
      assert {:ok, %{"channel" => "C_INT"}} =
               Provider.call_api(op_ctx.router_agent_id, "slack", "slack.post_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"channel" => "C_INT", "text" => "internal update"}
               })

      assert length(FakeSlackApi.calls("chat.postMessage")) == 2

      # Ordinary (non-operator) Swarm writing to D_GUEST -> unaffected and succeeds
      norm_ctx = seed_group_and_router(operator: false)
      norm_connect = seed_slack_connect(norm_ctx)

      assert {:ok, _} =
               Provider.call_api(norm_ctx.router_agent_id, "slack", "slack.post_message", %{
                 "connect_id" => norm_connect["connect_id"],
                 "params" => %{"channel" => "D_GUEST", "text" => "normal swarm ok"}
               })
    end

    test "allows Feishu writes to mixed/external groups, blocks external p2p DMs and empty directory status map" do
      op_ctx = seed_group_and_router(operator: true)
      connect = seed_feishu_connect(op_ctx, "feishu")

      FakeFeishuApi.set_handler(fn
        {"GET", "/open-apis/im/v1/messages/om_ext_dm_msg", _, _} ->
          %{"code" => 0, "data" => %{"items" => [%{"chat_id" => "oc_ext_dm"}]}}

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

      # Reply by message_id resolves real chat_id ("oc_ext_dm", p2p external) and blocks!
      assert {:error, :external_chat} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.reply_text", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"message_id" => "om_ext_dm_msg", "text" => "hi"}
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

      # Send to mixed/external group -> allowed!
      assert {:ok, _} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.send_message", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"chat_id" => "oc_ext_grp", "text" => "hi mixed group"}
               })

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
          %{
            "code" => 0,
            "data" => %{"chat_id" => "oc_origin_int", "external" => false, "chat_mode" => "group"}
          }

        {"GET", "/open-apis/im/v1/chats/oc_origin_ext_dm", _, _} ->
          %{
            "code" => 0,
            "data" => %{"chat_id" => "oc_origin_ext_dm", "external" => true, "chat_mode" => "p2p"}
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

        {"POST", "/open-apis/im/v1/chats/oc_origin_int/members", _, _} ->
          %{"code" => 0, "data" => %{"invalid_id_list" => []}}
      end)

      # Explicit chat_id + active internal user passes OperatorAudience!
      assert {:ok, _} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.add_chat_members", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"chat_id" => "oc_origin_int", "user_ids" => ["ou_active"]}
               })

      # Adding an outsider / unknown user is rejected even for an internal group!
      assert {:error, :audience_unknown} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.add_chat_members", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"chat_id" => "oc_origin_int", "user_ids" => ["ou_outsider"]}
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

      # Omitted chat_id with external p2p reply_origin chat_id is rejected!
      assert {:error, :external_chat} =
               Provider.call_api(op_ctx.router_agent_id, "feishu", "feishu.add_chat_members", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"user_ids" => ["ou_active"]},
                 "tool_context" => %{
                   "reply_origin" => %{
                     "provider" => "feishu",
                     "provider_context" => %{
                       "connect_id" => connect["connect_id"],
                       "chat_id" => "oc_origin_ext_dm"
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

          {"GET", "/open-apis/im/v1/chats/oc_dm_ext", _, _} ->
            %{
              "code" => 0,
              "data" => %{"chat_id" => "oc_dm_ext", "external" => true, "chat_mode" => "p2p"}
            }

          {"POST", "/open-apis/im/v1/messages", _query, body} ->
            SystemsRuntime.Proc.send(owner, {:lark_sent, provider, body})
            %{"code" => 0, "data" => %{"message_id" => "om_sent_1"}}
        end)

        # Internal DM with omitted chat_id succeeds.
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

        # Mixed/external group with omitted chat_id succeeds!
        assert {:ok, _} =
                 Provider.call_api(
                   op_ctx.router_agent_id,
                   provider,
                   "#{provider}.send_message",
                   %{
                     "connect_id" => connect["connect_id"],
                     "params" => %{"text" => "hello mixed group"},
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

        assert_received {:lark_sent, ^provider, %{"receive_id" => "oc_grp_ext"}}

        # External p2p DM with omitted chat_id is rejected with zero sends.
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
                           "chat_id" => "oc_dm_ext"
                         }
                       }
                     }
                   }
                 )

        refute_received {:lark_sent, ^provider, _}
      end
    end

    test "Feishu and Lark classify_conversation allows group chats regardless of external flag, enforces p2p external check, and fails closed on API error" do
      op_ctx = seed_group_and_router(operator: true)

      for provider <- ~w(feishu lark) do
        connect = seed_feishu_connect(op_ctx, provider)

        FakeFeishuApi.set_handler(fn
          {"GET", "/open-apis/im/v1/chats/oc_grp_ext", _, _} ->
            %{
              "code" => 0,
              "data" => %{"chat_id" => "oc_grp_ext", "external" => true, "chat_mode" => "group"}
            }

          {"GET", "/open-apis/im/v1/chats/oc_p2p_ext", _, _} ->
            %{
              "code" => 0,
              "data" => %{"chat_id" => "oc_p2p_ext", "external" => true, "chat_mode" => "p2p"}
            }

          {"GET", "/open-apis/im/v1/chats/oc_p2p_unknown", _, _} ->
            %{"code" => 0, "data" => %{"chat_id" => "oc_p2p_unknown", "chat_mode" => "p2p"}}

          {"GET", "/open-apis/im/v1/chats/oc_missing_mode", _, _} ->
            %{"code" => 0, "data" => %{"chat_id" => "oc_missing_mode", "external" => false}}

          {"GET", "/open-apis/im/v1/chats/oc_err", _, _} ->
            %{"code" => 99_991_400, "msg" => "rate limited"}
        end)

        assert OperatorAudience.classify_conversation(connect, "oc_grp_ext") == :internal_only
        assert OperatorAudience.classify_conversation(connect, "oc_p2p_ext") == :external
        assert OperatorAudience.classify_conversation(connect, "oc_p2p_unknown") == :unknown
        assert OperatorAudience.classify_conversation(connect, "oc_missing_mode") == :unknown
        assert OperatorAudience.classify_conversation(connect, "oc_err") == :unknown
      end
    end

    test "Slack classify_slack_channel honors tight deadline_ms without crashing" do
      op_ctx = seed_group_and_router(operator: true)
      connect = seed_slack_connect(op_ctx)
      expired = SystemsClock.monotonic_time(:millisecond) - 10

      assert :unknown =
               OperatorAudience.classify_slack_channel(
                 connect,
                 "G_MPIM_DEADLINE",
                 deadline_ms: expired,
                 fetch_channel: fn ->
                   %{"id" => "G_MPIM_DEADLINE", "is_group" => true, "is_mpim" => true}
                 end,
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

    test "handle_slack_event rejects guest/external app_mention with {:error, :ignored} and keeps receipt on replay" do
      op_ctx = seed_group_and_router(operator: true)

      connect =
        seed_slack_connect(op_ctx, %{
          "signing_secret" => "slack_sec_evt",
          "oauth_completed_at" => 1
        })

      FakeSlackApi.route("users.info", fn %{"user" => uid} ->
        %{
          "ok" => true,
          "user" => %{"id" => uid, "team_id" => "T0INT", "is_ultra_restricted" => true}
        }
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
          "user" => "U_GUEST",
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

    test "handle_slack_interaction blocks guest/external user button press with {:error, {:ignored, :external_chat}} and zero Slack writes" do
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

      FakeSlackApi.route("users.info", fn %{"user" => uid} ->
        %{
          "ok" => true,
          "user" => %{"id" => uid, "team_id" => "T0INT", "is_restricted" => true}
        }
      end)

      payload = %{
        "type" => "block_actions",
        "api_app_id" => app_id,
        "trigger_id" => "trig_1",
        "team" => %{"id" => "T0INT"},
        "user" => %{"id" => "U_GUEST"},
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
    test "Slack, Feishu, and Lark Task Card updates are blocked for external 1:1 DMs and allowed for mixed/external groups" do
      op_ctx = seed_group_and_router(operator: true)
      slack_connect = seed_slack_connect(op_ctx)
      feishu_connect = seed_feishu_connect(op_ctx, "feishu")
      lark_connect = seed_feishu_connect(op_ctx, "lark")

      FakeSlackApi.route("conversations.info", fn
        %{"channel" => "D_CARD_EXT"} ->
          %{
            "ok" => true,
            "channel" => %{"id" => "D_CARD_EXT", "is_im" => true, "user" => "U_GUEST"}
          }

        %{"channel" => "C_CARD_MIXED"} ->
          %{
            "ok" => true,
            "channel" => %{"id" => "C_CARD_MIXED", "is_channel" => true, "is_ext_shared" => true}
          }
      end)

      FakeSlackApi.route("users.info", fn %{"user" => "U_GUEST"} ->
        %{
          "ok" => true,
          "user" => %{"id" => "U_GUEST", "team_id" => "T0INT", "is_ultra_restricted" => true}
        }
      end)

      slack_dm_rec = %{
        "participant_actor_type" => "provider",
        "agent_group_id" => op_ctx.group_id,
        "conversation_id" => "cnv1_card_slack",
        "message_id" => "msg_card_slack",
        "participant_provider" => "slack",
        "participant_payload" => %{
          "projection" => "slack_task_card",
          "connect_id" => slack_connect["connect_id"],
          "channel_id" => "D_CARD_EXT",
          "thread_ts" => "1700000000.000100",
          "card_message_ts" => "1700000000.000200",
          "task_id" => "tsk_1"
        }
      }

      assert {:error, :external_chat, false} = SalixIM.ConversationDelivery.deliver(slack_dm_rec)
      assert FakeSlackApi.calls("chat.postMessage") == []
      assert FakeSlackApi.calls("chat.update") == []

      # Mixed/ext-shared Slack channel passes authorize_delivery.
      assert :ok ==
               OperatorAudience.authorize_delivery(
                 op_ctx.group_id,
                 slack_connect,
                 "slack",
                 %{"channel_id" => "C_CARD_MIXED"}
               )

      owner = SystemsRuntime.Proc.self()

      FakeFeishuApi.set_handler(fn
        {"GET", "/open-apis/im/v1/chats/oc_card_ext_dm", _, _} ->
          %{
            "code" => 0,
            "data" => %{"chat_id" => "oc_card_ext_dm", "external" => true, "chat_mode" => "p2p"}
          }

        {"GET", "/open-apis/im/v1/chats/oc_card_mixed_grp", _, _} ->
          %{
            "code" => 0,
            "data" => %{
              "chat_id" => "oc_card_mixed_grp",
              "external" => true,
              "chat_mode" => "group"
            }
          }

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
            "chat_id" => "oc_card_ext_dm",
            "source_message_id" => "om_src_1",
            "card_message_id" => "om_card_1",
            "task_id" => "tsk_1"
          }
        }

        assert {:error, :external_chat, false} = SalixIM.ConversationDelivery.deliver(rec)

        assert :ok ==
                 OperatorAudience.authorize_delivery(
                   op_ctx.group_id,
                   connect,
                   provider,
                   %{"chat_id" => "oc_card_mixed_grp"}
                 )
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
    test "operator Feishu/Lark progress card allows mixed/external groups, blocks external p2p DMs and actor abandons without retry, ordinary Swarm uses zero audience reads" do
      op_ctx = seed_group_and_router(operator: true)
      ord_ctx = seed_group_and_router(operator: false)
      feishu_op = seed_feishu_connect(op_ctx, "feishu")
      lark_op = seed_feishu_connect(op_ctx, "lark")
      feishu_ord = seed_feishu_connect(ord_ctx, "feishu")

      chat_external = :atomics.new(1, signed: false)
      write_counter = :atomics.new(1, signed: false)
      audience_read_counter = :atomics.new(1, signed: false)

      FakeFeishuApi.set_handler(fn
        {"GET", "/open-apis/im/v1/chats/oc_prog_grp", _, _} ->
          :atomics.add(audience_read_counter, 1, 1)

          %{
            "code" => 0,
            "data" => %{
              "chat_id" => "oc_prog_grp",
              "external" => true,
              "chat_mode" => "group"
            }
          }

        {"GET", "/open-apis/im/v1/chats/oc_prog_op", _, _} ->
          :atomics.add(audience_read_counter, 1, 1)
          external? = :atomics.get(chat_external, 1) == 1

          %{
            "code" => 0,
            "data" => %{
              "chat_id" => "oc_prog_op",
              "external" => external?,
              "chat_mode" => "p2p"
            }
          }

        {"GET", "/open-apis/im/v1/chats/oc_prog_ord" <> _, _, _} ->
          :atomics.add(audience_read_counter, 1, 1)
          %{"code" => 0, "data" => %{"chat_id" => "oc_prog_ord", "external" => false}}

        {"POST", "/open-apis/im/v1/messages/" <> _, _, _} ->
          :atomics.add(write_counter, 1, 1)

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
          :atomics.add(write_counter, 1, 1)
          %{"code" => 0, "data" => %{}}
      end)

      for {provider, connect} <- [{"feishu", feishu_op}, {"lark", lark_op}] do
        # Mixed/external group chat -> progress card post & patch allowed!
        :atomics.put(chat_external, 1, 3)
        :atomics.put(write_counter, 1, 0)

        grp_target = %{
          "group_id" => op_ctx.group_id,
          "connect_id" => connect["connect_id"],
          "provider" => provider,
          "chat_id" => "oc_prog_grp",
          "agent_id" => op_ctx.router_agent_id
        }

        assert {:ok, "om_card_1"} =
                 SalixIM.LarkSuiteProgressCardClient.post(
                   grp_target,
                   %{"message_id" => "om_grp_1", "thread" => false},
                   %{"schema" => "2.0"},
                   "pc-grp-#{provider}"
                 )

        assert :ok =
                 SalixIM.LarkSuiteProgressCardClient.patch(
                   grp_target,
                   "om_card_1",
                   %{"schema" => "2.0"}
                 )

        assert :atomics.get(write_counter, 1) == 2

        # Internal p2p DM -> allowed; once p2p DM is external -> blocked!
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

        # External p2p DM: patch, post, and react all return {:error, :failed} with zero writes.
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
