defmodule SalixIM.GroupTriageTest do
  @moduledoc """
  Feishu and Lark group triage end to end: a verified callback through
  `SalixIM.ProviderHTTP` (Feishu) or `SalixIM.LarkInbound` (Lark), the debounce
  batch, `SalixIM.GroupTriage.Worker.process_once/1`, and the provider
  writes, against a local Plug standing in for the open platform. The model is
  a test evaluator.
  """

  use SystemsClock.Case, async: false
  import ExUnit.CaptureLog

  alias SalixIM.{LarkInbound, GroupTriage, GroupTriageTask, LarkThreads, ProviderHTTP}
  alias SalixIM.Provider.LarkSuite.Message
  alias SalixIM.GroupTriage.Worker
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{CasRecord, Keys, Repo}
  alias SalixStore.GroupTriage, as: Store

  @bot "ou_bot"
  @chat "oc_rd"

  defmodule Platform do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> %{routes: %{}, requests: []} end, name: __MODULE__)

    def route(path, data), do: Agent.update(__MODULE__, &put_in(&1, [:routes, path], data))

    def requests(path),
      do:
        Agent.get(__MODULE__, &Enum.filter(Enum.reverse(&1.requests), fn r -> r.path == path end))

    def writes,
      do:
        Agent.get(
          __MODULE__,
          &Enum.filter(Enum.reverse(&1.requests), fn r -> r.method == "POST" end)
        )

    def init(opts), do: opts

    def call(conn, _opts) do
      conn = fetch_query_params(conn)
      {:ok, raw, conn} = read_body(conn)
      path = String.replace_prefix(conn.request_path, "/open-apis", "")

      request = %{
        method: conn.method,
        path: path,
        body: if(raw == "", do: nil, else: Jason.decode!(raw))
      }

      Agent.update(__MODULE__, &%{&1 | requests: [request | &1.requests]})

      {status, body} =
        case Agent.get(__MODULE__, &Map.get(&1.routes, path)) do
          nil -> {400, %{"code" => 232_011, "msg" => "no access"}}
          data -> {200, %{"code" => 0, "msg" => "success", "data" => data}}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
    end
  end

  # The model: what the test put under `:lark_triage_test_decision`, a
  # function of the request and the archive identity.
  defmodule Evaluator do
    @moduledoc false
    def evaluate(request, identity) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_owner),
        {:evaluated, request, identity}
      )

      SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_decision).(request, identity)
    end
  end

  # The Swarm's Router runs on CMFT, or its CMFT mode cannot be read now.
  defmodule RouterVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :router}
  end

  # The model behind the release's evaluator, answering a set text.
  defmodule ReviewModel do
    @moduledoc false
    def resolve(_agent), do: {:ok, %{"credential_scope" => "tenant"}}

    def complete(_messages, _tools, _opts) do
      {:final, SystemsRuntime.fetch_env!(:salix_im, :review_model_text)}
    end
  end

  # An AI colleague.
  defmodule OperatorVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :operator}
  end

  defmodule PausedVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :paused}
  end

  defmodule UnreadableVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:error, :cft_unavailable}
  end

  defmodule NoWorker do
    @moduledoc false
    def delegate(_batch, _connect, _decision), do: {:error, :worker_unavailable}
  end

  defmodule Delegator do
    @moduledoc false
    def delegate(batch, _connect, decision) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_owner),
        {:delegated, batch.id, decision}
      )

      {:ok, "cnv1_triage_task"}
    end
  end

  # The investigation Task ends before its batch records it: its settlement
  # finds no `investigating` batch.
  defmodule RacingDelegator do
    @moduledoc false
    def delegate(batch, _connect, _decision) do
      # Refused, so its publication comes again.
      {:error, :batch_not_investigating} =
        SalixIM.GroupTriageTask.settle(
          %{
            "kind" => "agent_task",
            "status" => "ready_for_review",
            "agent_group_id" => batch.group_id,
            "conversation_id" => "cnv1_triage_task",
            "task_worker_agent_id" => "agt_triage_worker",
            "metadata" => %{"group_triage" => %{"batch_id" => batch.id}}
          },
          fn -> {:ok, []} end
        )

      {:ok, "cnv1_triage_task"}
    end
  end

  # One investigation Task per batch, named by the batch's thread.
  defmodule ThreadDelegator do
    @moduledoc false
    def delegate(batch, _connect, _decision), do: {:ok, batch.thread_key <> ":cnv1_task"}
  end

  setup do
    {:ok, _started} = Application.ensure_all_started(:req)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    Repo.query!(
      "WITH _s AS (DELETE FROM slack_group_triage_batches), _b AS (DELETE FROM lark_suite_triage_batches), _c AS (DELETE FROM lark_suite_triage_chats) DELETE FROM lark_suite_triage_sources"
    )

    keys = [
      :lark_api_base_url,
      :feishu_api_base_url,
      :lark_triage_test_owner,
      :lark_triage_test_decision
    ]

    previous = for key <- keys, do: {key, SystemsRuntime.get_env(:salix_im, key)}

    start_supervised!(Platform)
    port = BanditServer.start_plug!(Platform)
    base = "http://127.0.0.1:#{port}/open-apis"
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, base)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, base)
    SystemsRuntime.put_env(:salix_im, :lark_triage_test_owner, SystemsRuntime.Proc.self())
    SalixIM.Provider.Lark.API.reset_token_cache()

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> SystemsRuntime.delete_env(:salix_im, key)
        {key, value} -> SystemsRuntime.put_env(:salix_im, key, value)
      end)

      SalixIM.Provider.Lark.API.reset_token_cache()
    end)

    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = SalixStore.Ids.new_group_id(tenant)

    {:ok, _group} =
      CasRecord.create(Keys.ctl_group(group), %{
        "group_id" => group,
        "tenant_id" => tenant,
        "name" => "Triage Swarm",
        "router_conversation_id" => "cnv1_router_#{group}",
        "router_agent_id" => "agt_router_#{suffix}"
      })

    connects =
      Map.new(~w(feishu lark), fn provider ->
        connect = %{
          "provider" => provider,
          "tenant_id" => tenant,
          "group_id" => group,
          "connect_id" => "con_#{provider}_#{suffix}",
          "app_id" => "cli_#{provider}_#{suffix}",
          "app_name" => "研发助手",
          "app_secret" => "secret",
          "tenant_access_token" => "t-triage",
          "bot_open_id" => @bot,
          "events" => "socket",
          "status" => "connected",
          "created_at" => 1,
          "updated_at" => 1
        }

        {:ok, _created} =
          CasRecord.create(Keys.ctl_im_connect(group, connect["connect_id"]), connect)

        {:ok, _source} =
          Store.upsert_source(%{
            tenant_id: tenant,
            provider: provider,
            connect_id: connect["connect_id"],
            group_id: group,
            router_agent_id: "agt_router_#{suffix}",
            enabled: true
          })

        {:ok, _chat} =
          Store.add_or_enable_chat(%{
            tenant_id: tenant,
            provider: provider,
            connect_id: connect["connect_id"],
            group_id: group,
            chat_id: @chat,
            chat_name: "研发群",
            knowledge_project_id: "prj_rd"
          })

        {provider, connect}
      end)

    Platform.route("/contact/v3/users/ou_alice", %{"user" => %{"name" => "王小明"}})

    Platform.route("/im/v1/chats/#{@chat}", %{
      "chat_id" => @chat,
      "name" => "RD",
      "chat_status" => "normal"
    })

    {:ok, connects: connects, tenant: tenant}
  end

  defp decide(fun), do: SystemsRuntime.put_env(:salix_im, :lark_triage_test_decision, fun)

  defp envelope(id, opts \\ []) do
    message =
      %{
        "message_id" => id,
        "chat_id" => Keyword.get(opts, :chat, @chat),
        "chat_type" => "group",
        "message_type" => "text",
        "create_time" => Keyword.get(opts, :at, "1795080000000"),
        "content" => Jason.encode!(%{"text" => Keyword.get(opts, :text, "部署失败了，谁知道原因？")}),
        "mentions" => Keyword.get(opts, :mentions, [])
      }
      |> then(&if(t = opts[:thread], do: Map.put(&1, "thread_id", t), else: &1))

    %{
      "schema" => "2.0",
      "header" => %{
        "event_id" => "ev_" <> id,
        "event_type" => "im.message.receive_v1",
        "tenant_key" => "tk",
        "app_id" => "cli"
      },
      "event" => %{
        "sender" => %{
          "sender_id" => %{"open_id" => Keyword.get(opts, :sender, "ou_alice")},
          "sender_type" => "user"
        },
        "message" => message
      }
    }
  end

  # A message as the open platform lists it in a chat or thread page.
  defp listed(id, attrs \\ %{}) do
    Map.merge(
      %{
        "message_id" => id,
        "chat_id" => @chat,
        "msg_type" => "text",
        "create_time" => "1795080000000",
        "sender" => %{"id" => "ou_alice", "id_type" => "open_id", "sender_type" => "user"},
        "body" => %{"content" => Jason.encode!(%{"text" => "部署失败了"})}
      },
      attrs
    )
  end

  defp deliver("lark", connect, envelope), do: LarkInbound.handle_socket_event(connect, envelope)

  defp deliver("feishu", connect, envelope),
    do: ProviderHTTP.handle_feishu_socket_event(connect, envelope)

  defp batches,
    do:
      Repo.query!(
        "SELECT provider, message_ids, state FROM lark_suite_triage_batches ORDER BY inserted_at"
      ).rows

  # Past the debounce window of every batch the test made.
  defp later, do: [now: DateTime.add(SystemsClock.utc_now(), 60, :second)]

  defp run(opts \\ []),
    do:
      Worker.process_once(
        Keyword.merge(later() ++ [evaluator: Evaluator, private_investigation: true], opts)
      )

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: only ambient messages of a watched chat are triaged", %{connects: connects} do
      connect = connects[@provider]
      mention = [%{"key" => "@_user_1", "id" => %{"open_id" => @bot}, "name" => "研发助手"}]

      assert {:ok, _ack} = deliver(@provider, connect, envelope("om_ambient"))
      # Addressed to the bot: the Router's, not triage's.
      _ =
        deliver(
          @provider,
          connect,
          envelope("om_mention", mentions: mention, text: "@_user_1 帮看下")
        )

      # A chat nobody watches.
      assert {:ok, _ack} = deliver(@provider, connect, envelope("om_other", chat: "oc_other"))

      assert [[@provider, ["om_ambient"], "collecting"]] = batches()
    end

    test "#{provider}: a reply goes in the thread of the newest message and joins it",
         %{connects: connects} do
      connect = connects[@provider]

      Platform.route("/im/v1/messages/om_2", %{
        "items" => [%{"message_id" => "om_2", "chat_id" => @chat}]
      })

      Platform.route("/im/v1/messages/om_2/reply", %{
        "message_id" => "om_bot_reply",
        "chat_id" => @chat,
        "thread_id" => "omt_new"
      })

      # Read again right before the reply: the newest message is still there.
      Platform.route("/im/v1/messages", %{"items" => [listed("om_2")], "has_more" => false})

      decide(fn request, _identity ->
        assert [%{"sender_name" => "王小明", "text" => "部署失败了，谁知道原因？"}, _] = request["messages"]
        {:ok, %{"kind" => "reply", "text" => "看起来是镜像拉取超时，重试即可。"}}
      end)

      assert {:ok, _ack} = deliver(@provider, connect, envelope("om_1"))
      assert {:ok, _ack} = deliver(@provider, connect, envelope("om_2", text: "日志在这"))

      assert [{_id, "applied"}] = run()
      assert_received {:evaluated, _request, identity}
      assert identity.session_id =~ "lark_suite_triage:#{connect["connect_id"]}:ltb_"

      assert [%{body: body}] = Platform.requests("/im/v1/messages/om_2/reply")
      assert body["reply_in_thread"] == true
      assert is_binary(body["uuid"])

      # The bot's thread now reaches the Router, not triage.
      joined? =
        case @provider do
          "lark" ->
            LarkThreads.joined?(connect, @chat, "omt_new")

          "feishu" ->
            SalixIM.ProviderConnects.feishu_thread_participating?(connect, @chat, "omt_new")
        end

      assert joined?
      # Its delivery to the Router fails here (no Router Group in this test):
      # what matters is that triage did not take it.
      _ = deliver(@provider, connect, envelope("om_3", thread: "omt_new"))
      assert [[_, _, "applied"]] = batches()
    end

    test "#{provider}: a reaction marks the newest message; silence writes nothing",
         %{connects: connects} do
      connect = connects[@provider]
      Platform.route("/im/v1/messages/om_1/reactions", %{"reaction_id" => "r1"})
      Platform.route("/im/v1/messages", %{"items" => [listed("om_1")], "has_more" => false})

      decide(fn _request, _identity ->
        {:ok, %{"kind" => "reaction", "emoji_type" => "thumbsup"}}
      end)

      deliver(@provider, connect, envelope("om_1"))
      assert [{_id, "applied"}] = run()

      assert [%{body: %{"reaction_type" => %{"emoji_type" => "THUMBSUP"}}}] =
               Platform.requests("/im/v1/messages/om_1/reactions")

      decide(fn _request, _identity ->
        {:ok, %{"kind" => "silence", "reason_code" => "already_handled"}}
      end)

      deliver(@provider, connect, envelope("om_9", thread: "omt_quiet"))
      writes = length(Platform.writes())
      assert [{_id, "applied"}] = run()
      assert length(Platform.writes()) == writes
    end
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: a Swarm whose Router runs on CMFT hands the batch to the Router without evaluating or writing",
         %{connects: connects} do
      connect = connects[@provider]
      owner = SystemsRuntime.Proc.self()

      decide(fn _request, _identity -> flunk("group triage does not evaluate a CMFT Swarm") end)

      handoff = fn group_id, content, metadata, source_id ->
        SystemsRuntime.Proc.send(owner, {:router_handoff, group_id, content, metadata, source_id})
        {:ok, :queued}
      end

      assert {:ok, _ack} = deliver(@provider, connect, envelope("om_1"))
      assert {:ok, _ack} = deliver(@provider, connect, envelope("om_2", text: "日志在这"))
      writes = length(Platform.writes())

      assert [{batch_id, "applied"}] =
               run(voice_port: RouterVoice, router_handoff: handoff)

      assert_received {:router_handoff, group_id, content, metadata, source_id}
      assert group_id == connect["group_id"]
      assert source_id == "im_provider:#{@provider}:#{connect["connect_id"]}:triage:#{batch_id}"
      assert content =~ "部署失败了，谁知道原因？"
      assert content =~ "日志在这"

      assert %{"provider" => @provider, "chat_id" => @chat, "message_id" => "om_2"} = metadata

      refute_received {:evaluated, _request, _identity}
      assert length(Platform.writes()) == writes
      assert [[_, _, "applied"]] = batches()
    end
  end

  # An AI colleague's Group: group triage only hears it, and wakes its
  # Router.

  # The thread pages as the platform lists them when read again: the target
  # of thread `omt_<x>` is `om_<x>`, last. `get_chat` answers `chat`.
  defp colleague_platform(at, chat) do
    owner = SystemsRuntime.Proc.self()

    fn _provider, _agent, _connect, op, params ->
      case op do
        "get_thread_replies" ->
          target = "om_" <> String.replace_prefix(params["thread_id"], "omt_", "")
          {:ok, %{"messages" => [Message.normalize(listed(target, %{"create_time" => at}))]}}

        "get_chat" ->
          chat

        "get_user" ->
          case chat do
            {:ok, %{"external" => false}} ->
              {:ok,
               %{
                 "user" => %{
                   "open_id" => params["user_id"],
                   "status" => %{"is_activated" => true, "is_frozen" => false}
                 }
               }}

            {:ok, %{"external" => true}} ->
              {:error, :external}

            other ->
              other
          end

        "list_chat_members" ->
          case chat do
            {:ok, %{"external" => false}} ->
              {:ok, %{"items" => [%{"member_id" => "ou_alice"}]}}

            other ->
              other
          end

        op when op in ["send_message", "add_reaction"] ->
          SystemsRuntime.Proc.send(owner, {:wrote, op, params})
          {:ok, %{"message_id" => "om_bot"}}

        _read ->
          {:error, :unavailable}
      end
    end
  end

  defp colleague_handoff(answer \\ {:ok, :queued}) do
    owner = SystemsRuntime.Proc.self()

    fn group_id, content, metadata, source_id, opts ->
      SystemsRuntime.Proc.send(
        owner,
        {:router_handoff, group_id, content, metadata, source_id, opts}
      )

      answer
    end
  end

  defp knowledge_seams do
    owner = SystemsRuntime.Proc.self()

    [
      knowledge_scope: {:ok, %{project_id: "prj_rd", agent_id: "agt_rd"}},
      context_reader: fn _project_id, _opts ->
        SystemsRuntime.Proc.send(owner, :knowledge_read)
        {:ok, []}
      end,
      context_writer: fn _project_id, _agent_id, _batch_id, _candidates ->
        SystemsRuntime.Proc.send(owner, :knowledge_written)
        {:ok, %{}}
      end
    ]
  end

  defp team_group(connect, tenant) do
    {:ok, _group} =
      CasRecord.update(Keys.ctl_group(connect["group_id"]), fn rec ->
        Map.merge(rec, %{
          "group_id" => connect["group_id"],
          "tenant_id" => tenant,
          "name" => "研发效能组",
          "description" => "内部发布平台排查",
          "router_conversation_id" => "cnv1_router_#{connect["group_id"]}",
          "router_agent_id" => "agt_router"
        })
      end)
  end

  defp candidates(request),
    do: [
      %{
        "kind" => "project_fact",
        "subject" => "部署",
        "value" => "每周一",
        "confidence" => "explicit",
        "source_message_ids" => [hd(request["messages"])["message_id"]]
      }
    ]

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: an AI colleague's batch is only heard: any answer but silence or wake fails, and nothing is written or kept",
         %{connects: connects, tenant: tenant} do
      connect = connects[@provider]
      team_group(connect, tenant)
      at = Integer.to_string(SystemsClock.system_time(:millisecond))
      inside = colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}})

      opts =
        [
          voice_port: OperatorVoice,
          provider_call: inside,
          router_handoff: colleague_handoff(),
          task_delegator: Delegator
        ] ++ knowledge_seams()

      for {decision, n} <-
            Enum.with_index([
              %{"kind" => "reply", "text" => "看起来是镜像拉取超时，重试即可。"},
              %{"kind" => "reaction", "emoji_type" => "thumbsup"},
              %{"kind" => "delegate", "task_title" => "查部署", "task_prompt" => "查镜像拉取"},
              %{"kind" => "answer", "text" => "wake"}
            ]) do
        decide(fn request, _identity ->
          {:ok, Map.put(decision, "context_candidates", candidates(request))}
        end)

        deliver(@provider, connect, envelope("om_#{n}", thread: "omt_#{n}", at: at))
        assert [{id, "failed"}] = run(opts)
        assert error(id) == ["failed", "invalid_decision"]
      end

      # Silence that also offers knowledge has a field a wake-up answer does
      # not have: it fails, and nothing is kept.
      decide(fn request, _identity ->
        {:ok,
         %{
           "kind" => "silence",
           "reason_code" => "ambient_chatter",
           "context_candidates" => candidates(request)
         }}
      end)

      deliver(@provider, connect, envelope("om_c", thread: "omt_c", at: at))
      assert [{id, "failed"}] = run(opts)
      assert error(id) == ["failed", "invalid_decision"]

      decide(fn _request, _identity ->
        {:ok, %{"kind" => "silence", "reason_code" => "ambient_chatter"}}
      end)

      deliver(@provider, connect, envelope("om_s", thread: "omt_s", at: at))
      assert [{id, "applied"}] = run(opts)
      assert row(id) == ["applied", "silence", "ambient_chatter"]

      assert_received {:evaluated, request, _identity}
      assert request["mode"] == "operator_wake"
      assert request["team_context"]["description"] == "内部发布平台排查"

      for key <- ~w(team_knowledge expression_context allowed_emoji capabilities),
          do: refute(Map.has_key?(request, key))

      refute_received {:wrote, _op, _params}
      refute_received {:router_handoff, _, _, _, _, _}
      refute_received {:delegated, _id, _decision}
      refute_received :knowledge_read
      refute_received :knowledge_written
    end

    test "#{provider}: a wake-up hands the batch to the Router unaddressed, with the facts read at the hand-off",
         %{connects: connects, tenant: tenant} do
      connect = connects[@provider]
      team_group(connect, tenant)
      at = Integer.to_string(SystemsClock.system_time(:millisecond))
      decide(fn _request, _identity -> {:ok, %{"kind" => "wake"}} end)

      # From a CFT node of an earlier release, in a chat without outside members.
      inside = colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}})
      deliver(@provider, connect, envelope("om_lead", thread: "omt_lead", at: at))

      assert [{id, "applied"}] =
               run(
                 voice_port: OperatorVoice,
                 provider_call: inside,
                 router_handoff: colleague_handoff()
               )

      assert row(id) == ["applied", "delegate", "operator_wake"]
      assert_received {:router_handoff, group_id, content, metadata, source_id, [assigned: false]}
      assert group_id == connect["group_id"]
      assert source_id == "im_provider:#{@provider}:#{connect["connect_id"]}:triage:#{id}"
      assert %{"message_id" => "om_lead", "chat_id" => @chat} = metadata
      assert content =~ "(target message: om_lead)"
      assert content =~ "- om_lead someone (ou_alice): 部署失败了，谁知道原因？"
      refute content =~ "outside the organization"
      refute content =~ "Post"

      assert_received {:evaluated, _inside, _identity}

      # Confirmed, when a sender is unreadable: silenced before evaluation with
      # zero evaluator calls and zero Router handoffs.
      unknown = colleague_platform(at, {:error, :forbidden})
      deliver(@provider, connect, envelope("om_op", thread: "omt_op", at: at))

      assert [{id, "applied"}] =
               run(
                 voice_port: OperatorVoice,
                 provider_call: unknown,
                 router_handoff: colleague_handoff()
               )

      assert row(id) == ["applied", "silence", "audience_unknown"]
      refute_received {:router_handoff, _, _, _, _, _}
      refute_received {:evaluated, _, _}

      # Confirmed, when a sender is external: silenced before evaluation.
      outside = colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => true}})
      deliver(@provider, connect, envelope("om_ext", thread: "omt_ext", at: at))

      assert [{id, "applied"}] =
               run(
                 voice_port: OperatorVoice,
                 provider_call: outside,
                 router_handoff: colleague_handoff()
               )

      assert row(id) == ["applied", "silence", "external_chat"]
      refute_received {:router_handoff, _, _, _, _, _}
      refute_received {:evaluated, _, _}

      # Router enqueue rejects audience change: hand-off settles stale.
      deliver(@provider, connect, envelope("om_aud", thread: "omt_aud", at: at))

      assert [{id, "stale"}] =
               run(
                 voice_port: OperatorVoice,
                 provider_call: inside,
                 router_handoff: colleague_handoff({:error, {:ignored, :external_chat}})
               )

      assert row(id) == ["stale", "delegate", "audience_changed"]

      # Paused while the Router took it in: the hand-off is stale.
      deliver(@provider, connect, envelope("om_p", thread: "omt_p", at: at))

      assert [{id, "stale"}] =
               run(
                 voice_port: OperatorVoice,
                 provider_call: inside,
                 router_handoff: colleague_handoff({:error, {:ignored, :swarm_paused}})
               )

      assert row(id) == ["stale", "delegate", "paused"]
      refute_received {:wrote, _op, _params}
    end
  end

  # Answers the voices of `:group_triage_test_voices` in turn, then the last
  # one again; `:unreadable` cannot be read.
  defmodule TurningVoice do
    @moduledoc false
    def triage_voice(_group_id) do
      voice =
        case SystemsRuntime.get_env(:salix_im, :group_triage_test_voices) do
          [voice] ->
            voice

          [voice | rest] ->
            SystemsRuntime.put_env(:salix_im, :group_triage_test_voices, rest)
            voice
        end

      if voice == :unreadable, do: {:error, :unavailable}, else: {:ok, voice}
    end
  end

  defp voices(list) do
    SystemsRuntime.put_env(:salix_im, :group_triage_test_voices, list)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :group_triage_test_voices) end)
  end

  test "who speaks is read again at the hand-off: a wake-up goes only to a colleague still listening",
       %{connects: connects} do
    connect = connects["lark"]
    at = Integer.to_string(SystemsClock.system_time(:millisecond))
    inside = colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}})
    decide(fn _request, _identity -> {:ok, %{"kind" => "wake"}} end)

    for {later, reason} <- [triage: "voice_changed", paused: "paused", router: "cmft_router"] do
      voices([:operator, later])
      deliver("lark", connect, envelope("om_#{later}", thread: "omt_#{later}", at: at))

      assert [{id, "stale"}] =
               run(
                 voice_port: TurningVoice,
                 provider_call: inside,
                 router_handoff: colleague_handoff()
               )

      assert row(id) == ["stale", "delegate", reason]
    end

    refute_received {:router_handoff, _, _, _, _, _}
  end

  test "a newer batch stored while the chat is read again stops the wake-up", %{
    connects: connects
  } do
    connect = connects["lark"]
    now = SystemsClock.system_time(:millisecond)
    at = Integer.to_string(now)
    SystemsRuntime.put_env(:salix_im, :group_triage_test_reads, 0)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :group_triage_test_reads) end)

    # The second read of the thread is the one right before the grant: a
    # person writes again then, after the batch was found fresh.
    provider_call = fn _provider, _agent, _connect, op, params ->
      case op do
        "get_thread_replies" ->
          reads = SystemsRuntime.get_env(:salix_im, :group_triage_test_reads) + 1
          SystemsRuntime.put_env(:salix_im, :group_triage_test_reads, reads)

          if reads == 2 do
            {:ok, _ack} =
              deliver(
                "lark",
                connect,
                envelope("om_again",
                  thread: params["thread_id"],
                  at: Integer.to_string(now + 1_000)
                )
              )
          end

          {:ok, %{"messages" => [Message.normalize(listed("om_q", %{"create_time" => at}))]}}

        "get_chat" ->
          {:ok, %{"chat_id" => @chat, "external" => false}}

        "get_user" ->
          {:ok,
           %{
             "user" => %{
               "open_id" => params["user_id"],
               "status" => %{"is_activated" => true, "is_frozen" => false}
             }
           }}

        "list_chat_members" ->
          {:ok, %{"items" => [%{"member_id" => "ou_alice"}]}}

        _other ->
          {:error, :unavailable}
      end
    end

    decide(fn _request, _identity -> {:ok, %{"kind" => "wake"}} end)
    deliver("lark", connect, envelope("om_q", thread: "omt_q", at: at))

    assert [{id, "stale"}] =
             run(
               voice_port: OperatorVoice,
               provider_call: provider_call,
               router_handoff: colleague_handoff()
             )

    assert row(id) == ["stale", "delegate", "superseded"]
    refute_received {:router_handoff, _, _, _, _, _}
  end

  test "a long batch keeps its target message whole in the wake-up, and drops the earliest first",
       %{connects: connects} do
    connect = connects["lark"]
    now = SystemsClock.system_time(:millisecond)
    long = fn n -> String.duplicate("日志#{n}", 555) end

    for n <- 1..3 do
      deliver(
        "lark",
        connect,
        envelope("om_e#{n}", thread: "omt_t", text: long.(n), at: Integer.to_string(now + n))
      )
    end

    at = Integer.to_string(now + 10)
    deliver("lark", connect, envelope("om_t", thread: "omt_t", text: "谁能看下部署？", at: at))
    inside = colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}})
    decide(fn _request, _identity -> {:ok, %{"kind" => "wake"}} end)

    assert [{_id, "applied"}] =
             run(
               voice_port: OperatorVoice,
               provider_call: inside,
               router_handoff: colleague_handoff()
             )

    assert_received {:router_handoff, _group, content, _metadata, _source, _opts}
    assert byte_size(content) <= 8_000
    assert content =~ "- om_t someone (ou_alice): 谁能看下部署？"
    assert content =~ "[earlier messages truncated]"
    # The nearest earlier message is kept, the earliest is dropped.
    assert content =~ "om_e3"
    refute content =~ "om_e1"
    [_header, messages | _rest] = String.split(content, "\n", parts: 2) ++ [""]
    [messages | _] = String.split(messages, "\n\n")
    assert byte_size(messages) <= 8_000
  end

  test "a target message too long alone is cut and marked, and the wake-up stays within 8,000 bytes",
       %{connects: connects} do
    connect = connects["lark"]
    at = Integer.to_string(SystemsClock.system_time(:millisecond))
    deliver("lark", connect, envelope("om_big", thread: "omt_big", at: at))

    # Ingest keeps at most 4,000 bytes of a text; a row with a longer one
    # (12,000 bytes here) still gives a bounded wake-up.
    Repo.query!(
      "UPDATE lark_suite_triage_batches SET messages_json = " <>
        "jsonb_set(messages_json, '{0,text}', to_jsonb($1::text))",
      [String.duplicate("部署失败", 1_000)]
    )

    inside = colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}})
    decide(fn _request, _identity -> {:ok, %{"kind" => "wake"}} end)

    assert [{_id, "applied"}] =
             run(
               voice_port: OperatorVoice,
               provider_call: inside,
               router_handoff: colleague_handoff()
             )

    assert_received {:router_handoff, _group, content, _metadata, _source, _opts}
    [_header, rest] = String.split(content, "\n", parts: 2)
    [messages | _] = String.split(rest, "\n\n")
    assert messages =~ "- om_big someone (ou_alice): 部署失败"
    assert String.ends_with?(messages, " [truncated]")
    refute messages =~ "[earlier messages truncated]"
    assert byte_size(content) <= 8_000
    assert String.valid?(content)
  end

  test "a Group that becomes an AI colleague's while group triage works writes nothing and keeps nothing",
       %{connects: connects, tenant: tenant} do
    connect = connects["lark"]
    team_group(connect, tenant)
    at = Integer.to_string(SystemsClock.system_time(:millisecond))
    inside = colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}})

    opts =
      [voice_port: TurningVoice, provider_call: inside, task_delegator: Delegator] ++
        knowledge_seams()

    # A reply evaluated as group triage's own, granted after the Group became
    # an AI colleague's: nothing is written.
    decide(fn request, _identity ->
      {:ok, %{"kind" => "reply", "text" => "重试即可。", "context_candidates" => candidates(request)}}
    end)

    voices([:triage, :operator])
    deliver("lark", connect, envelope("om_r", thread: "omt_r", at: at))
    assert [{id, "stale"}] = run(opts)
    assert row(id) == ["stale", "reply", "operator"]

    # Silence with a fact: the knowledge write reads the voice again, and an
    # AI colleague's Group, or one that cannot be read, keeps nothing.
    decide(fn request, _identity ->
      {:ok,
       %{
         "kind" => "silence",
         "reason_code" => "no_useful_addition",
         "context_candidates" => candidates(request)
       }}
    end)

    for {later, n} <- Enum.with_index([:operator, :unreadable]) do
      voices([:triage, later])
      deliver("lark", connect, envelope("om_k#{n}", thread: "omt_k#{n}", at: at))
      assert [{id, "applied"}] = run(opts)
      assert row(id) == ["applied", "silence", "no_useful_addition"]
    end

    refute_received :knowledge_written

    # An investigation started as group triage's own is dropped once the
    # Group is an AI colleague's.
    decide(fn _request, _identity ->
      {:ok, %{"kind" => "delegate", "task_title" => "查部署", "task_prompt" => "查镜像拉取"}}
    end)

    voices([:triage])
    deliver("lark", connect, envelope("om_i", thread: "omt_i", at: at))
    assert [{id, "applied"}] = run(opts)
    assert :ok = settle(connect, id, ~s({"kind":"reply","text":"镜像仓库限流，已恢复。"}))
    voices([:operator])
    assert [{^id, "stale"}] = run(opts)
    assert row(id) == ["stale", "delegate", "operator"]

    refute_received {:wrote, _op, _params}
  end

  # Control: a Group of group triage's own still keeps what it learns.
  test "a Group that still speaks through group triage keeps a fact it heard", %{
    connects: connects,
    tenant: tenant
  } do
    connect = connects["lark"]
    team_group(connect, tenant)
    at = Integer.to_string(SystemsClock.system_time(:millisecond))
    inside = colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}})

    decide(fn request, _identity ->
      {:ok,
       %{
         "kind" => "silence",
         "reason_code" => "no_useful_addition",
         "context_candidates" => candidates(request)
       }}
    end)

    voices([:triage])
    deliver("lark", connect, envelope("om_k", thread: "omt_k", at: at))

    assert [{_id, "applied"}] =
             run([voice_port: TurningVoice, provider_call: inside] ++ knowledge_seams())

    assert_received :knowledge_written
  end

  test "a paused AI colleague evaluates nothing and writes nothing", %{connects: connects} do
    owner = SystemsRuntime.Proc.self()
    decide(fn _request, _identity -> flunk("a paused colleague evaluates nothing") end)

    handoff = fn _group_id, _content, _metadata, _source_id ->
      SystemsRuntime.Proc.send(owner, :router_handoff)
      {:ok, :queued}
    end

    deliver("lark", connects["lark"], envelope("om_1"))
    writes = length(Platform.writes())
    assert [{id, "applied"}] = run(voice_port: PausedVoice, router_handoff: handoff)
    assert row(id) == ["applied", "silence", "paused"]
    assert length(Platform.writes()) == writes
    refute_received :router_handoff
    refute_received {:evaluated, _request, _identity}
  end

  test "an unreadable CMFT mode keeps the batch for a later retry; a newer batch does not supersede it",
       %{connects: connects} do
    owner = SystemsRuntime.Proc.self()
    decide(fn _request, _identity -> flunk("group triage does not evaluate without the mode") end)
    assert {:ok, _ack} = deliver("lark", connects["lark"], envelope("om_1"))
    writes = length(Platform.writes())

    assert [{_batch_id, "retry"}] = run(voice_port: UnreadableVoice)

    refute_received {:evaluated, _request, _identity}
    assert length(Platform.writes()) == writes
    assert [["lark", ["om_1"], "claimed"]] = batches()

    # Someone writes again while the claim waits; once the mode reads, the
    # Router gets both batches.
    assert {:ok, _ack} = deliver("lark", connects["lark"], envelope("om_2", text: "还在吗"))

    handoff = fn _group_id, content, _metadata, source_id ->
      SystemsRuntime.Proc.send(owner, {:router_handoff, content, source_id})
      {:ok, :queued}
    end

    past_lease = [now: DateTime.add(SystemsClock.utc_now(), 300, :second)]

    assert [{_, "applied"}, {_, "applied"}] =
             Worker.process_once(
               past_lease ++
                 [evaluator: Evaluator, voice_port: RouterVoice, router_handoff: handoff]
             )

    assert_received {:router_handoff, first, _}
    assert_received {:router_handoff, second, _}
    assert Enum.any?([first, second], &(&1 =~ "部署失败了"))
    assert Enum.any?([first, second], &(&1 =~ "还在吗"))
    assert length(Platform.writes()) == writes
  end

  test "a tick claims only the batches it starts at once; the rest stay unleased for another node",
       %{connects: connects} do
    connect = connects["lark"]
    owner = SystemsRuntime.Proc.self()

    for i <- 1..8 do
      {:ok, _chat} =
        Store.add_or_enable_chat(%{
          tenant_id: connect["tenant_id"],
          provider: "lark",
          connect_id: connect["connect_id"],
          group_id: connect["group_id"],
          chat_id: "oc_due_#{i}",
          chat_name: "群 #{i}"
        })

      assert {:ok, _ack} =
               deliver("lark", connect, envelope("om_due_#{i}", chat: "oc_due_#{i}"))
    end

    # Each evaluation sees how many batches are leased while it runs.
    decide(fn _request, _identity ->
      leased =
        Repo.query!(
          "SELECT state, lease_holder, count(*) FROM lark_suite_triage_batches " <>
            "GROUP BY state, lease_holder ORDER BY state, lease_holder"
        ).rows

      SystemsRuntime.Proc.send(owner, {:leased, leased})
      {:ok, %{"kind" => "silence", "reason_code" => "already_handled"}}
    end)

    first = run(holder: "node-a")
    assert length(first) == 4
    assert Enum.all?(first, fn {_id, state} -> state == "applied" end)

    # The first evaluation runs before any batch settles: node-a leased
    # only the 4 batches it started, and the other 4 were not leased.
    assert_received {:leased, [["claimed", "node-a", 4], ["collecting", nil, 4]]}

    second = run(holder: "node-b")
    assert length(second) == 4
    assert Enum.all?(second, fn {_id, state} -> state == "applied" end)

    ids = Enum.map(first ++ second, &elem(&1, 0))
    assert length(Enum.uniq(ids)) == 8
    assert run(holder: "node-c") == []

    assert Enum.sort(Enum.map(batches(), fn [_provider, [id], state] -> {id, state} end)) ==
             Enum.sort(for i <- 1..8, do: {"om_due_#{i}", "applied"})

    assert Platform.writes() == []
  end

  test "a person writing again while the model thinks makes the batch stale", %{
    connects: connects
  } do
    connect = connects["lark"]
    deliver("lark", connect, envelope("om_1"))

    decide(fn _request, _identity ->
      # The second message reaches Lark during the evaluation.
      {:ok, _ack} = deliver("lark", connect, envelope("om_2"))
      {:ok, %{"kind" => "reply", "text" => "回复"}}
    end)

    assert [{_id, "stale"}] = run()
    assert Platform.writes() == []

    # The newer batch is evaluated on its own.
    decide(fn _request, _identity ->
      {:ok, %{"kind" => "silence", "reason_code" => "no_useful_addition"}}
    end)

    assert [{_id, "applied"}] = run()
  end

  test "a chat paused while the model thinks gets no reaction", %{
    connects: connects,
    tenant: tenant
  } do
    connect = connects["feishu"]
    deliver("feishu", connect, envelope("om_1"))

    decide(fn _request, _identity ->
      {:ok, _chat} = Store.set_chat_enabled(tenant, "feishu", connect["connect_id"], @chat, false)
      {:ok, %{"kind" => "reaction", "emoji_type" => "OK"}}
    end)

    # The pause stales the claimed batch at once: its claim is gone, and
    # nothing is written.
    assert [{id, "unsettled"}] = run()
    assert Platform.writes() == []
    assert row(id) == ["stale", nil, "source_disabled"]

    # A paused chat collects nothing more.
    deliver("feishu", connect, envelope("om_2"))
    assert [[_, _, "stale"]] = batches()
  end

  test "a delegation investigates in private, and without a Worker nothing is sent", %{
    connects: connects
  } do
    connect = connects["lark"]

    decide(fn _request, _identity ->
      {:ok, %{"kind" => "delegate", "task_title" => "排查部署失败", "task_prompt" => "查镜像拉取超时"}}
    end)

    deliver("lark", connect, envelope("om_1"))
    assert [{id, "applied"}] = run(task_delegator: Delegator)
    assert_received {:delegated, ^id, %{task_title: "排查部署失败"}}

    deliver("lark", connect, envelope("om_2", thread: "omt_2"))
    assert [{_id, "applied"}] = run(task_delegator: NoWorker)
    assert Platform.writes() == []

    assert [["cnv1_triage_task", "investigating"], [nil, "worker_unavailable"]] =
             Repo.query!(
               "SELECT task_conversation_id, reason_code FROM lark_suite_triage_batches ORDER BY inserted_at"
             ).rows
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: an investigation answers once, only with a finding the chat still waits for",
         %{connects: connects} do
      connect = connects[@provider]
      now = SystemsClock.system_time(:millisecond)
      at = Integer.to_string(now)
      owner = SystemsRuntime.Proc.self()

      decide(fn _request, _identity ->
        {:ok, %{"kind" => "delegate", "task_title" => "查部署", "task_prompt" => "查镜像拉取"}}
      end)

      # Each thread's page as the platform lists it when it is read again.
      pages = %{
        "omt_ok" => [listed("om_ok", %{"create_time" => at})],
        "omt_deleted" => [listed("om_deleted", %{"create_time" => at, "deleted" => true})],
        "omt_edited" => [listed("om_edited", %{"create_time" => at, "updated" => true})],
        # Another bot (or this one) answered in the thread.
        "omt_bot" => [
          listed("om_bot_reply", %{
            "create_time" => Integer.to_string(now + 1_000),
            "sender" => %{"id" => "cli_other", "id_type" => "app_id", "sender_type" => "app"}
          }),
          listed("om_bot", %{"create_time" => at})
        ],
        # Written in the same millisecond, listed newest first before the target.
        "omt_same_ms" => [
          listed("om_same_ms_reply", %{"create_time" => at}),
          listed("om_same_ms", %{"create_time" => at})
        ],
        "omt_answered" => [
          listed("om_answered", %{"create_time" => at}),
          listed("om_human", %{"create_time" => Integer.to_string(now + 1_000)})
        ],
        "omt_paused" => [listed("om_paused", %{"create_time" => at})],
        # The platform refused the read: the local index, without edits or recalls.
        "omt_cached" => {:local_index, [listed("om_cached", %{"create_time" => at})]}
      }

      provider_call = fn _provider, _agent, _connect, op, params ->
        case op do
          "get_thread_replies" ->
            case pages[params["thread_id"]] do
              # The bot may no longer read the chat.
              nil ->
                {:error, %{"code" => 230_027}}

              {:local_index, page} ->
                {:ok,
                 %{"messages" => Enum.map(page, &Message.normalize/1), "source" => "local_index"}}

              page ->
                {:ok, %{"messages" => Enum.map(page, &Message.normalize/1)}}
            end

          op when op in ["send_message", "add_reaction"] ->
            SystemsRuntime.Proc.send(owner, {:wrote, op, params})
            {:ok, %{"message_id" => "om_bot"}}

          _read ->
            {:error, :unavailable}
        end
      end

      for name <- ~w(ok deleted edited answered unreadable bot same_ms cached) do
        deliver(@provider, connect, envelope("om_" <> name, thread: "omt_" <> name, at: at))
      end

      # Two ticks: each claims one batch per concurrency slot.
      started =
        run(task_delegator: Delegator, provider_call: provider_call) ++
          run(task_delegator: Delegator, provider_call: provider_call)

      assert length(started) == 8 and Enum.all?(started, &match?({_, "applied"}, &1))
      # Starting an investigation writes nothing: no receipt, card or thread binding.
      refute_received {:wrote, _op, _params}

      ids = batch_ids()

      for {_thread, id} <- ids do
        assert reason(id) == "investigating"
        assert :ok = settle(connect, id, ~s({"kind":"reply","text":"镜像仓库限流，已恢复。"}))
        # A settlement asked again changes nothing.
        assert :ok = settle(connect, id, ~s({"kind":"silence","reason_code":"already_handled"}))
        assert reason(id) == "investigation_ready"
      end

      # The chat could not be read when the Tasks were made, so they were made
      # for a chat with outside members: their drafts need no internal chat.
      # Two ticks: each claims one batch per concurrency slot.
      tick = fn ->
        run(
          provider_call: provider_call,
          investigation_external: true,
          now: DateTime.from_unix!(now + 60_000, :millisecond)
        )
      end

      settled = tick.() ++ tick.()

      assert Map.new(settled) == %{
               ids["omt_ok"] => "applied",
               ids["omt_deleted"] => "stale",
               ids["omt_edited"] => "stale",
               ids["omt_answered"] => "stale",
               ids["omt_unreadable"] => "stale",
               ids["omt_bot"] => "stale",
               ids["omt_same_ms"] => "stale",
               ids["omt_cached"] => "stale"
             }

      # Only the thread whose question still stands gets the one reply.
      assert_received {:wrote, "send_message", %{"reply_to" => "om_ok", "text" => "镜像仓库限流，已恢复。"}}

      refute_received {:wrote, _op, _params}

      assert row(ids["omt_ok"]) == ["applied", "reply", "investigation_replied"]

      for thread <-
            ~w(omt_deleted omt_edited omt_answered omt_unreadable omt_bot omt_same_ms omt_cached) do
        assert row(ids[thread]) == ["stale", "delegate", "target_changed"], thread
      end

      assert run(provider_call: provider_call) == []

      # An admin pauses the chat while one investigation runs: it never answers.
      deliver(@provider, connect, envelope("om_paused", thread: "omt_paused", at: at))
      assert [{paused, "applied"}] = run(task_delegator: Delegator, provider_call: provider_call)

      {:ok, _chat} =
        Store.set_chat_enabled(
          connect["tenant_id"],
          @provider,
          connect["connect_id"],
          @chat,
          false
        )

      assert :ok = settle(connect, paused, ~s({"kind":"reply","text":"镜像仓库限流"}))
      assert row(paused) == ["stale", "delegate", "source_disabled"]
      assert run(provider_call: provider_call) == []
      refute_received {:wrote, _op, _params}
    end

    test "#{provider}: an investigation that finds nothing, fails or comes too late writes nothing",
         %{connects: connects} do
      connect = connects[@provider]
      now = SystemsClock.system_time(:millisecond)
      at = Integer.to_string(now)
      owner = SystemsRuntime.Proc.self()

      decide(fn _request, _identity ->
        {:ok, %{"kind" => "delegate", "task_title" => "查部署", "task_prompt" => "查镜像拉取"}}
      end)

      provider_call = fn _provider, _agent, _connect, op, params ->
        case op do
          "get_thread_replies" ->
            page = [listed("om_" <> params["thread_id"], %{"create_time" => at})]
            {:ok, %{"messages" => Enum.map(page, &Message.normalize/1)}}

          op when op in ["send_message", "add_reaction"] ->
            SystemsRuntime.Proc.send(owner, {:wrote, op, params})
            {:ok, %{}}

          _read ->
            {:error, :unavailable}
        end
      end

      for name <- ~w(quiet garbled failed stopped late braced retracted fenced_retracted) do
        deliver(@provider, connect, envelope("om_" <> name, thread: name, at: at))
      end

      # Two ticks: each claims one batch per concurrency slot.
      assert length(
               run(task_delegator: Delegator, provider_call: provider_call) ++
                 run(task_delegator: Delegator, provider_call: provider_call)
             ) == 8

      ids = batch_ids()

      assert :ok =
               settle(
                 connect,
                 ids["quiet"],
                 ~s({"kind":"silence","reason_code":"already_handled"})
               )

      assert :ok = settle(connect, ids["garbled"], "我查到了，是镜像仓库的问题")
      assert :ok = settle(connect, ids["failed"], "", "failed")
      assert :ok = GroupTriageTask.stopped(task(connect, ids["stopped"], "active"), :crashed)
      assert :ok = settle(connect, ids["late"], ~s({"kind":"reply","text":"镜像仓库限流"}))

      # Braces in the prose before it, or a code fence around it, keep the decision.
      assert :ok =
               settle(
                 connect,
                 ids["braced"],
                 ~s(查了 {"env":"prod"} 的配置。\n\n```json\n{"kind":"reply","text":"镜像仓库限流"}\n```)
               )

      assert reason(ids["braced"]) == "investigation_ready"

      # A draft taken back after the JSON is no final decision.
      assert :ok =
               settle(
                 connect,
                 ids["retracted"],
                 ~s({"kind":"reply","text":"已恢复"}\n撤回初稿，仍未核实，请保持静默)
               )

      assert :ok =
               settle(
                 connect,
                 ids["fenced_retracted"],
                 ~s(```json\n{"kind":"reply","text":"已恢复"}\n```\n以上作废)
               )

      assert reason(ids["retracted"]) == "investigation_silent"
      assert reason(ids["fenced_retracted"]) == "investigation_silent"

      assert reason(ids["quiet"]) == "investigation_silent"
      assert reason(ids["garbled"]) == "investigation_silent"
      assert reason(ids["failed"]) == "investigation_failed"
      assert reason(ids["stopped"]) == "investigation_failed"

      too_late = DateTime.from_unix!(now + 16 * 60_000, :millisecond)
      settled = Map.new(run(provider_call: provider_call, now: too_late))
      assert settled == %{ids["late"] => "stale", ids["braced"] => "stale"}
      assert reason(ids["late"]) == "investigation_expired"
      refute_received {:wrote, _op, _params}
    end

    test "#{provider}: a Task that ends before its batch records it still settles the batch",
         %{connects: connects} do
      connect = connects[@provider]
      now = SystemsClock.system_time(:millisecond)
      at = Integer.to_string(now)
      owner = SystemsRuntime.Proc.self()

      decide(fn _request, _identity ->
        {:ok, %{"kind" => "delegate", "task_title" => "查部署", "task_prompt" => "查镜像拉取"}}
      end)

      # A top-level message; someone replies in its own thread before the
      # answer. The chat's page lists thread roots only, as the platform does.
      root = listed("om_top", %{"create_time" => at, "thread_id" => "omt_top"})

      reply =
        listed("om_top_reply", %{
          "create_time" => Integer.to_string(now + 1_000),
          "thread_id" => "omt_top",
          "root_id" => "om_top"
        })

      provider_call = fn _provider, _agent, _connect, op, params ->
        case op do
          "get_chat_history" ->
            {:ok, %{"messages" => [Message.normalize(root)]}}

          "get_thread_replies" when :erlang.map_get("thread_id", params) == "omt_top" ->
            {:ok, %{"messages" => Enum.map([reply, root], &Message.normalize/1)}}

          op when op in ["send_message", "add_reaction"] ->
            SystemsRuntime.Proc.send(owner, {:wrote, op, params})
            {:ok, %{}}

          _read ->
            {:error, :unavailable}
        end
      end

      # The Task as the store reads it once the batch recorded it.
      read = fn group_id, "cnv1_triage_task" ->
        [batch_id] = Map.values(batch_ids())
        task = %{task(connect, batch_id, "ready_for_review") | "agent_group_id" => group_id}

        {:ok, task,
         fn ->
           {:ok,
            [
              %{
                "actor_type" => "agent",
                "agent_id" => "agt_triage_worker",
                "seq" => 3,
                "content" => [%{"type" => "text", "text" => ~s({"kind":"reply","text":"限流"})}]
              }
            ]}
         end}
      end

      deliver(@provider, connect, envelope("om_top", at: at))

      assert [{id, "applied"}] =
               run(
                 task_delegator: RacingDelegator,
                 provider_call: provider_call,
                 investigation_reader: read
               )

      assert reason(id) == "investigation_ready"

      # Checked again before the answer: someone replied in its thread.
      assert [{^id, "stale"}] = run(provider_call: provider_call)
      assert row(id) == ["stale", "delegate", "target_changed"]
      refute_received {:wrote, _op, _params}
    end
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: a pause that commits while the chat is read again stops the write",
         %{connects: connects} do
      connect = connects[@provider]
      now = SystemsClock.system_time(:millisecond)
      at = Integer.to_string(now)
      owner = SystemsRuntime.Proc.self()
      tenant = connect["tenant_id"]

      pause = %{
        "omt_chat" => fn ->
          Store.set_chat_enabled(tenant, @provider, connect["connect_id"], @chat, false)
        end,
        "omt_source" => fn ->
          Store.upsert_source(%{
            tenant_id: tenant,
            provider: @provider,
            connect_id: connect["connect_id"],
            group_id: connect["group_id"],
            router_agent_id: "agt_router",
            enabled: false
          })
        end
      }

      provider_call = fn _provider, _agent, _connect, op, params ->
        case op do
          "get_thread_replies" ->
            # The pause commits while the platform answers the read.
            {:ok, _paused} = pause[params["thread_id"]].()
            target = "om_" <> String.replace_prefix(params["thread_id"], "omt_", "")
            {:ok, %{"messages" => [Message.normalize(listed(target, %{"create_time" => at}))]}}

          op when op in ["send_message", "add_reaction"] ->
            SystemsRuntime.Proc.send(owner, {:wrote, op, params})
            {:ok, %{}}

          _read ->
            {:error, :unavailable}
        end
      end

      for {kind, decision} <- [
            {"chat", %{"kind" => "reply", "text" => "镜像仓库限流"}},
            {"source", %{"kind" => "reaction", "emoji_type" => "THUMBSUP"}}
          ] do
        decide(fn _request, _identity -> {:ok, decision} end)
        deliver(@provider, connect, envelope("om_" <> kind, thread: "omt_" <> kind, at: at))
        assert [{id, _unsettled}] = run(provider_call: provider_call)
        assert row(id) == ["stale", nil, "source_disabled"]
        # The chat is on again for the source's case.
        {:ok, _chat} =
          Store.set_chat_enabled(tenant, @provider, connect["connect_id"], @chat, true)
      end

      refute_received {:wrote, _op, _params}
    end

    test "#{provider}: until private investigations are switched on, a delegation stays silent",
         %{connects: connects} do
      decide(fn _request, _identity ->
        {:ok, %{"kind" => "delegate", "task_title" => "查部署", "task_prompt" => "查镜像拉取"}}
      end)

      deliver(@provider, connects[@provider], envelope("om_off"))
      assert [{id, "applied"}] = run(task_delegator: Delegator, private_investigation: false)
      refute_received {:delegated, _id, _decision}
      assert row(id) == ["applied", "delegate", "investigation_off"]
      assert Platform.writes() == []
    end

    test "#{provider}: the sweep settles an investigation its first check missed, and ends the rest",
         %{connects: connects} do
      connect = connects[@provider]
      now = SystemsClock.system_time(:millisecond)
      at = Integer.to_string(now)
      reads = :counters.new(1, [])

      decide(fn _request, _identity ->
        {:ok, %{"kind" => "delegate", "task_title" => "查部署", "task_prompt" => "查镜像拉取"}}
      end)

      for name <- ~w(flaky gone running) do
        deliver(@provider, connect, envelope("om_" <> name, thread: name, at: at))
      end

      # The Tasks as the store reads them: `flaky` ended, but its first read
      # fails; `gone` no longer exists; `running` is still at work.
      read = fn _group_id, task_id ->
        [thread, _] = String.split(task_id, ":")
        batch_id = batch_ids()[thread]

        case thread do
          "flaky" ->
            :counters.add(reads, 1, 1)

            if :counters.get(reads, 1) == 1 do
              {:error, :timeout}
            else
              {:ok, %{task(connect, batch_id, "ready_for_review") | "conversation_id" => task_id},
               fn -> {:ok, [worker_result(~s({"kind":"reply","text":"限流"}))]} end}
            end

          "gone" ->
            {:error, :not_found}

          "running" ->
            {:ok, %{task(connect, batch_id, "active") | "conversation_id" => task_id},
             fn -> {:ok, []} end}
        end
      end

      start = DateTime.from_unix!(now + 9_000, :millisecond)

      assert length(run(task_delegator: ThreadDelegator, investigation_reader: read, now: start)) ==
               3

      ids = batch_ids()
      assert reason(ids["flaky"]) == "investigating"

      # The next check, 30 s later, reads the Tasks again.
      check = DateTime.add(start, 31, :second)

      run(
        investigation_reader: read,
        now: check,
        provider_call: fn _, _, _, _, _ -> {:error, :no} end
      )

      assert reason(ids["flaky"]) == "investigation_ready"
      assert reason(ids["gone"]) == "investigation_failed"
      assert reason(ids["running"]) == "investigating"

      # Fifteen minutes after its batch was due, it ends unanswered.
      run(investigation_reader: read, now: DateTime.add(start, 16, :minute))
      assert row(ids["running"]) == ["stale", "delegate", "investigation_expired"]
    end
  end

  for {provider, thread} <- [{"feishu", ""}, {"lark", "omt_1"}, {"lark", ""}, {"feishu", "omt_1"}] do
    @provider provider
    @thread thread

    test "#{provider}#{if thread != "", do: " thread", else: " chat"}: recent context keeps the newest ten of one millisecond" do
      batch = %{
        id: "ltb_ctx",
        provider: @provider,
        router_agent_id: "agt_router",
        chat_id: @chat,
        thread_key: @thread,
        message_ids: ["om_now"],
        messages_json: [%{"message_id" => "om_now", "sent_at_ms" => 1_795_080_001_000}]
      }

      # Eleven earlier messages of one millisecond, newest first, as the page lists them.
      page =
        for n <- 11..1//-1 do
          %{
            "message_id" => "om_#{n}",
            "create_time" => "1795080000000",
            "sender" => %{"name" => "同事", "sender_type" => "user"},
            "text" => "第 #{n} 条"
          }
        end

      read = fn _provider, _agent, _connect, _op, _params -> {:ok, %{"messages" => page}} end

      assert Enum.map(
               GroupTriage.LarkSuite.recent_context(batch, %{}, provider_call: read),
               & &1["message_id"]
             ) == Enum.map(2..11, &"om_#{&1}")
    end
  end

  test "a top-level target's own thread is read again, matched by message id" do
    batch = %{
      id: "ltb_top",
      provider: "lark",
      router_agent_id: "agt_router",
      chat_id: @chat,
      thread_key: "",
      target_message_id: "om_top",
      message_ids: ["om_top"]
    }

    root = listed("om_top", %{"thread_id" => "omt_top"})
    reply = listed("om_reply", %{"create_time" => "1795080001000", "thread_id" => "omt_top"})

    # The thread lists its root with fields the chat's page leaves out.
    read = fn thread ->
      fn _provider, _agent, _connect, op, _params ->
        case op do
          "get_chat_history" ->
            {:ok, %{"messages" => [Message.normalize(root)]}}

          "get_thread_replies" ->
            page = Enum.map(thread, &Message.normalize/1)
            {:ok, %{"messages" => Enum.map(page, &Map.put(&1, "thread_message_position", 0))}}
        end
      end
    end

    assert GroupTriage.LarkSuite.current?(batch, %{}, provider_call: read.([root]))
    refute GroupTriage.LarkSuite.current?(batch, %{}, provider_call: read.([reply, root]))
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: a chat with outside members, or one whose chat info cannot be read, still reads and writes unified workspace knowledge",
         %{connects: connects, tenant: tenant} do
      connect = connects[@provider]
      owner = SystemsRuntime.Proc.self()

      {:ok, _group} =
        CasRecord.update(Keys.ctl_group(connect["group_id"]), fn rec ->
          Map.merge(rec, %{
            "group_id" => connect["group_id"],
            "tenant_id" => tenant,
            "name" => "研发效能组",
            "description" => "内部发布平台排查",
            "router_conversation_id" => "cnv1_router_#{connect["group_id"]}",
            "router_agent_id" => "agt_router"
          })
        end)

      reader = fn _project_id, _opts ->
        SystemsRuntime.Proc.send(owner, :knowledge_read)

        {:ok,
         [
           %{
             kind: "project_fact",
             payload: %{
               "knowledge_scope" => "project",
               "subject" => "部署失败",
               "value" => "内部镜像仓库限流"
             }
           }
         ]}
      end

      writer = fn _project_id, _agent_id, _batch_id, _candidates ->
        SystemsRuntime.Proc.send(owner, :knowledge_written)
        {:ok, %{}}
      end

      # A durable fact stated in the very message, grounded on its id.
      decide(fn request, _identity ->
        {:ok,
         %{
           "kind" => "silence",
           "reason_code" => "no_useful_addition",
           "context_candidates" => [
             %{
               "kind" => "project_fact",
               "subject" => "部署",
               "value" => "每周一",
               "confidence" => "explicit",
               "source_message_ids" => [hd(request["messages"])["message_id"]]
             }
           ]
         }}
      end)

      knowledge = [
        knowledge_scope: {:ok, %{project_id: "prj_rd", agent_id: "agt_rd"}},
        context_reader: reader,
        context_writer: writer
      ]

      for {answer, n} <- [
            {{:ok, %{"chat_id" => @chat, "external" => true}}, 1},
            {{:error, :forbidden}, 2}
          ] do
        provider_call = fn _provider, _agent, _connect, op, _params ->
          if op == "get_chat", do: answer, else: {:error, :unavailable}
        end

        deliver(@provider, connect, envelope("om_ext#{n}", thread: "omt_ext#{n}"))
        assert [{_id, "applied"}] = run([provider_call: provider_call] ++ knowledge)
        assert_received {:evaluated, request, _identity}
        refute Map.has_key?(request, "team_context")
        assert [%{"value" => "内部镜像仓库限流"}] = request["team_knowledge"]
        assert_received :knowledge_read
        assert_received :knowledge_written
      end

      # Known to have no outside members: the knowledge is also read and written.
      inside = fn _provider, _agent, _connect, op, _params ->
        if op == "get_chat",
          do: {:ok, %{"chat_id" => @chat, "external" => false}},
          else: {:error, :unavailable}
      end

      deliver(@provider, connect, envelope("om_in", thread: "omt_in"))
      assert [{_id, "applied"}] = run([provider_call: inside] ++ knowledge)
      assert_received {:evaluated, request, _identity}
      assert request["team_context"]["description"] == "内部发布平台排查"
      assert [%{"value" => "内部镜像仓库限流"}] = request["team_knowledge"]
      assert_received :knowledge_read
      assert_received :knowledge_written
    end
  end

  defp worker_result(text),
    do: %{
      "actor_type" => "agent",
      "agent_id" => "agt_triage_worker",
      "seq" => 3,
      "content" => [%{"type" => "text", "text" => text}]
    }

  defp batch_ids,
    do:
      Map.new(
        Repo.query!("SELECT thread_key, id FROM lark_suite_triage_batches").rows,
        &List.to_tuple/1
      )

  defp task(connect, batch_id, status),
    do: %{
      "kind" => "agent_task",
      "status" => status,
      "agent_group_id" => connect["group_id"],
      "conversation_id" => "cnv1_triage_task",
      "task_worker_agent_id" => "agt_triage_worker",
      "metadata" => %{
        "group_triage" => %{"provider" => connect["provider"], "batch_id" => batch_id}
      }
    }

  # The investigation Task settles with its Worker's last result `text`.
  defp settle(connect, batch_id, text, status \\ "ready_for_review") do
    GroupTriageTask.settle(task(connect, batch_id, status), fn ->
      {:ok,
       [
         %{
           "actor_type" => "agent",
           "agent_id" => "agt_triage_worker",
           "seq" => 3,
           "content" => [%{"type" => "text", "text" => text}]
         }
       ]}
    end)
  end

  defp reason(id), do: id |> row() |> List.last()

  defp error(id),
    do:
      hd(
        Repo.query!(
          "SELECT state, error_code FROM lark_suite_triage_batches WHERE id = $1",
          [id]
        ).rows
      )

  defp row(id),
    do:
      hd(
        Repo.query!(
          "SELECT state, decision_kind, reason_code FROM lark_suite_triage_batches WHERE id = $1",
          [id]
        ).rows
      )

  test "an owner-only connect is never triaged", %{connects: connects} do
    connect = Map.merge(connects["lark"], %{"owner_only" => true, "owner_open_id" => "ou_alice"})

    assert :ok =
             GroupTriage.LarkSuite.observe_ambient(
               "lark",
               connect,
               envelope("om_1")["event"]["message"],
               %{
                 "sender_type" => "user",
                 "sender_id" => %{"open_id" => "ou_alice"}
               }
             )

    assert batches() == []
  end

  test "message_text extracts readable text from interactive cards and falls back to [interactive]" do
    card_v2 = %{
      "message_type" => "interactive",
      "content" =>
        Jason.encode!(%{
          "header" => %{"title" => %{"tag" => "plain_text", "content" => "线上告警：支付超时"}},
          "elements" => [
            %{"tag" => "markdown", "content" => "P99 延迟超过 5s"},
            %{"tag" => "div", "text" => %{"tag" => "lark_md", "content" => "请研发排查"}}
          ]
        })
    }

    extracted = GroupTriage.LarkSuite.message_text(card_v2)
    assert extracted =~ "线上告警：支付超时"
    assert extracted =~ "P99 延迟超过 5s"
    assert extracted =~ "请研发排查"

    webhook_card = %{
      "message_type" => "interactive",
      "content" =>
        Jason.encode!(%{
          "title" => "工单通知",
          "elements" => [
            [%{"tag" => "text", "text" => "客户反馈无法登录"}]
          ]
        })
    }

    assert GroupTriage.LarkSuite.message_text(webhook_card) =~ "工单通知"
    assert GroupTriage.LarkSuite.message_text(webhook_card) =~ "客户反馈无法登录"

    empty_card = %{"message_type" => "interactive", "content" => Jason.encode!(%{})}
    assert GroupTriage.LarkSuite.message_text(empty_card) == "[interactive]"
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: evaluation includes bounded redacted recent_context and team_context, and degrades on history failure",
         %{connects: connects, tenant: tenant} do
      connect = connects[@provider]
      group_id = connect["group_id"]

      {:ok, _group} =
        CasRecord.update(Keys.ctl_group(group_id), fn rec ->
          Map.merge(rec, %{
            "group_id" => group_id,
            "tenant_id" => tenant,
            "name" => "研发效能组",
            "description" => "负责 CI/CD 与发布平台排查",
            "router_conversation_id" => "cnv1_router_#{group_id}",
            "router_agent_id" => "agt_router"
          })
        end)

      history =
        for i <- 1..12 do
          %{
            "message_id" => "om_hist_#{i}",
            "create_time" => Integer.to_string(1_795_079_000_000 + i * 1_000),
            "sender" => %{"name" => "同事#{i}", "sender_type" => "user"},
            "text" =>
              if(i == 12,
                do: "token Bearer sk-secret-999 " <> String.duplicate("x", 600),
                else: "历史消息 #{i}"
              )
          }
        end ++
          [
            %{
              "message_id" => "om_cur_1",
              "create_time" => "1795080000000",
              "sender" => %{"name" => "王小明", "sender_type" => "user"},
              "text" => "当前消息"
            }
          ]

      provider_call = fn _prov, _agent_id, _conn, op, params ->
        case op do
          "get_chat_history" ->
            assert params["chat_id"] == @chat
            {:ok, %{"messages" => history}}

          "get_user" ->
            {:ok, %{"user" => %{"name" => "王小明"}}}

          # The chat has no outside members: the team's description is shared.
          "get_chat" ->
            {:ok, %{"chat_id" => @chat, "external" => false}}

          _ ->
            {:error, :unexpected}
        end
      end

      decide(fn _request, _identity ->
        {:ok, %{"kind" => "silence", "reason_code" => "ambient_chatter"}}
      end)

      assert {:ok, _ack} = deliver(@provider, connect, envelope("om_cur_1", text: "当前消息"))
      assert [{_id, "applied"}] = run(provider_call: provider_call)
      assert_received {:evaluated, request, _identity}

      assert is_list(request["recent_context"])
      assert length(request["recent_context"]) == 10
      refute Enum.any?(request["recent_context"], &(&1["message_id"] == "om_cur_1"))
      last_ctx = List.last(request["recent_context"])
      assert last_ctx["message_id"] == "om_hist_12"
      refute last_ctx["text"] =~ "sk-secret-999"
      assert last_ctx["text"] =~ "[Bearer-credential withheld]"
      assert byte_size(last_ctx["text"]) <= 500
      assert request["team_context"] == %{"name" => "研发效能组", "description" => "负责 CI/CD 与发布平台排查"}

      # History failure degrades gracefully to empty list without failing evaluation.
      failing_call = fn _prov, _agent_id, _conn, op, _params ->
        case op do
          "get_chat_history" -> {:error, :timeout}
          "get_user" -> {:ok, %{"user" => %{"name" => "王小明"}}}
          _ -> {:error, :unexpected}
        end
      end

      assert {:ok, _ack} = deliver(@provider, connect, envelope("om_cur_2", text: "第二条"))
      assert [{_id, "applied"}] = run(provider_call: failing_call)
      assert_received {:evaluated, request2, _identity}
      assert request2["recent_context"] == []
    end

    test "#{provider}: observes org custom emojis from reaction events and history sampling, preserving exact casing",
         %{connects: connects} do
      connect = connects[@provider]
      Platform.route("/im/v1/messages/om_custom_1/reactions", %{"reaction_id" => "r_custom"})

      Platform.route("/im/v1/messages", %{"items" => [listed("om_custom_1")], "has_more" => false})

      # Bot's own reaction (operator_type: app or user_id == bot) is ignored.
      bot_reaction_event = %{
        "schema" => "2.0",
        "header" => %{
          "event_id" => "ev_react_bot",
          "event_type" => "im.message.reaction.created_v1",
          "tenant_key" => "tk",
          "app_id" => connect["app_id"]
        },
        "event" => %{
          "message_id" => "om_prev_1",
          "operator_type" => "app",
          "reaction_type" => %{"emoji_type" => "BotOnlyEmoji"}
        }
      }

      human_reaction_event = %{
        "schema" => "2.0",
        "header" => %{
          "event_id" => "ev_react_human",
          "event_type" => "im.message.reaction.created_v1",
          "tenant_key" => "tk",
          "app_id" => connect["app_id"]
        },
        "event" => %{
          "message_id" => "om_prev_1",
          "operator_type" => "user",
          "user_id" => %{"open_id" => "ou_alice"},
          "reaction_type" => %{"emoji_type" => "ShipIt"}
        }
      }

      assert {:ok, _ack} = deliver(@provider, connect, bot_reaction_event)
      assert {:ok, _ack} = deliver(@provider, connect, human_reaction_event)

      # Evaluator receives expanded standard palette + observed org custom emoji.
      decide(fn request, _identity ->
        ctx = request["expression_context"]
        assert "JIAYI" in ctx["standard_emojis"]
        assert "Fire" in ctx["standard_emojis"]
        assert "ShipIt" in ctx["custom_emojis"]
        refute "BotOnlyEmoji" in ctx["custom_emojis"]
        assert "ShipIt" in request["allowed_emoji"]
        assert Enum.any?(ctx["observed_reactions"], &(&1["emoji"] == "ShipIt"))
        # Case-insensitive input resolves to exact stored casing "ShipIt".
        {:ok, %{"kind" => "reaction", "emoji_type" => "shipit"}}
      end)

      assert {:ok, _ack} = deliver(@provider, connect, envelope("om_custom_1", text: "发布成功"))
      assert [{_id, "applied"}] = run()

      assert [%{body: %{"reaction_type" => %{"emoji_type" => "ShipIt"}}}] =
               Platform.requests("/im/v1/messages/om_custom_1/reactions")

      # Unobserved emoji is rejected by validation and writes nothing.
      decide(fn _request, _identity ->
        {:ok, %{"kind" => "reaction", "emoji_type" => "ImaginaryOrgEmoji"}}
      end)

      writes_before = length(Platform.writes())
      assert {:ok, _ack} = deliver(@provider, connect, envelope("om_custom_2", text: "测试"))
      assert [{_id, "failed"}] = run()
      assert length(Platform.writes()) == writes_before

      # Bounded lazy list_reactions sampling discovers org emojis from recent history
      # and caches the sample timestamp so the next batch within TTL does not re-poll.
      owner = SystemsRuntime.Proc.self()

      sampling_call = fn _prov, _agent_id, _conn, op, params ->
        case op do
          "get_chat_history" ->
            {:ok,
             %{
               "messages" => [
                 %{
                   "message_id" => "om_hist_react",
                   "create_time" => "1795079500000",
                   "sender" => %{"name" => "同事", "sender_type" => "user"},
                   "text" => "上线啦"
                 }
               ]
             }}

          "list_reactions" ->
            SystemsRuntime.Proc.send(owner, {:sampled_reactions, params["message_id"]})

            {:ok,
             %{
               "reactions" => [
                 %{
                   "reaction_type" => %{"emoji_type" => "TeamRocket"},
                   "operator" => %{"operator_type" => "user", "operator_id" => "ou_alice"}
                 },
                 %{
                   "reaction_type" => %{"emoji_type" => "BotSampleIgnored"},
                   "operator" => %{"operator_type" => "app", "operator_id" => @bot}
                 }
               ]
             }}

          "get_user" ->
            {:ok, %{"user" => %{"name" => "王小明"}}}

          _ ->
            {:error, :unexpected}
        end
      end

      decide(fn request, _identity ->
        assert "TeamRocket" in request["expression_context"]["custom_emojis"]
        refute "BotSampleIgnored" in request["expression_context"]["custom_emojis"]
        {:ok, %{"kind" => "silence", "reason_code" => "ambient_chatter"}}
      end)

      assert {:ok, _ack} = deliver(@provider, connect, envelope("om_sample_1", text: "第一批"))
      assert [{_id, "applied"}] = run(provider_call: sampling_call)
      assert_received {:sampled_reactions, "om_hist_react"}

      # Second batch within sample TTL uses cached custom emojis without calling list_reactions again.
      assert {:ok, _ack} = deliver(@provider, connect, envelope("om_sample_2", text: "第二批"))
      assert [{_id, "applied"}] = run(provider_call: sampling_call)
      refute_received {:sampled_reactions, _}
    end
  end

  for {name, raw} <- [
        {"extra fields", ~s({"kind":"wake","text":"unexpected field"})},
        {"prose surrounding an object", ~s(decision: {"kind":"wake"})},
        {"malformed model output", "non-json"}
      ] do
    @review_text raw
    test "invalid wake decision: #{name}", %{connects: connects} do
      previous = SystemsRuntime.get_env(:salix_agent, :llm)
      SystemsRuntime.put_env(:salix_agent, :llm, ReviewModel)
      SystemsRuntime.put_env(:salix_im, :review_model_text, @review_text)

      on_exit(fn ->
        SystemsRuntime.delete_env(:salix_im, :review_model_text)

        if previous,
          do: SystemsRuntime.put_env(:salix_agent, :llm, previous),
          else: SystemsRuntime.delete_env(:salix_agent, :llm)
      end)

      decide(fn request, identity ->
        apply(SalixWeb.GroupTriageEvaluator, :evaluate, [
          request,
          identity,
          [analyze_llm: ReviewModel]
        ])
      end)

      connect = connects["lark"]
      at = Integer.to_string(SystemsClock.system_time(:millisecond))
      deliver("lark", connect, envelope("om_q", thread: "omt_q", at: at))

      [{id, _}] =
        run(
          voice_port: OperatorVoice,
          provider_call:
            colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
          router_handoff: colleague_handoff()
        )

      assert error(id) == ["failed", "invalid_decision"]
      refute_received {:router_handoff, _, _, _, _, _}
    end
  end

  test "a wake-up whose evaluation fails transiently retries once within 120s and fails terminally after the window",
       %{connects: connects} do
    decide(fn _request, _identity -> {:error, :model_failed} end)
    connect = connects["lark"]
    at = Integer.to_string(SystemsClock.system_time(:millisecond))
    deliver("lark", connect, envelope("om_q", thread: "omt_q", at: at))

    [{id, "retry"}] =
      run(
        voice_port: OperatorVoice,
        provider_call: colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
        router_handoff: colleague_handoff()
      )

    refute_received {:router_handoff, _, _, _, _, _}

    # After the 120s lease expires and past the 120s retry window, a second
    # failure settles terminally as failed/evaluation_failed (not invalid_decision).
    [{^id, "failed"}] =
      run(
        now: DateTime.add(SystemsClock.utc_now(), 190, :second),
        voice_port: OperatorVoice,
        provider_call: colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
        router_handoff: colleague_handoff()
      )

    assert error(id) == ["failed", "evaluation_failed"]
    refute_received {:router_handoff, _, _, _, _, _}
  end

  describe "evaluation failure observability and bounded transient retry" do
    test "transient :model_failed and :model_unavailable retry within 120s, recover once, or fail after 120s without leaking message plaintext",
         %{connects: connects} do
      sentinel = "SECRET_PLAINTEXT_SENTINEL_9911"
      connect = connects["lark"]
      at = Integer.to_string(SystemsClock.system_time(:millisecond))

      # 1. Ordinary triage path: transient :model_unavailable retries within window, then fails past window.
      decide(fn _request, _identity -> {:error, :model_unavailable} end)

      deliver(
        "lark",
        connect,
        envelope("om_obs_triage_fail",
          thread: "omt_obs_triage_fail",
          at: at,
          text: "check #{sentinel}"
        )
      )

      {[{triage_id, "retry"}], retry_log} =
        with_log(fn ->
          run(
            provider_call:
              colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}})
          )
        end)

      assert retry_log =~ "group_triage_evaluation_failed"
      assert retry_log =~ "provider=lark"
      assert retry_log =~ "batch_id=#{triage_id}"
      assert retry_log =~ "mode=triage"
      assert retry_log =~ "reason=model_unavailable"
      assert retry_log =~ "outcome=retry"
      refute retry_log =~ sentinel

      {[{^triage_id, "failed"}], fail_log} =
        with_log(fn ->
          run(
            now: DateTime.add(SystemsClock.utc_now(), 190, :second),
            provider_call:
              colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}})
          )
        end)

      assert error(triage_id) == ["failed", "evaluation_failed"]
      assert fail_log =~ "group_triage_evaluation_failed"
      assert fail_log =~ "mode=triage"
      assert fail_log =~ "reason=model_unavailable"
      assert fail_log =~ "outcome=failed"
      refute fail_log =~ sentinel

      # 2. operator_wake path: transient :model_failed retries once, then recovers after lease expiry with exactly one handoff.
      decide(fn _request, _identity -> {:error, :model_failed} end)

      deliver(
        "lark",
        connect,
        envelope("om_obs_op_recover",
          thread: "omt_obs_op_recover",
          at: at,
          text: "need help #{sentinel}"
        )
      )

      {[{op_id, "retry"}], op_retry_log} =
        with_log(fn ->
          run(
            voice_port: OperatorVoice,
            provider_call:
              colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
            router_handoff: colleague_handoff()
          )
        end)

      assert op_retry_log =~ "group_triage_evaluation_failed"
      assert op_retry_log =~ "mode=operator_wake"
      assert op_retry_log =~ "reason=model_failed"
      assert op_retry_log =~ "outcome=retry"
      refute op_retry_log =~ sentinel
      refute_received {:router_handoff, _, _, _, _, _}

      # On retry after lease expiry, the evaluator succeeds -> exactly one Router wake-up.
      decide(fn _request, _identity -> {:ok, %{"kind" => "wake"}} end)

      [{^op_id, "applied"}] =
        run(
          now: DateTime.add(SystemsClock.utc_now(), 190, :second),
          voice_port: OperatorVoice,
          provider_call:
            colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
          router_handoff: colleague_handoff()
        )

      assert_received {:router_handoff, _, _, _, _, _}
      refute_received {:router_handoff, _, _, _, _, _}

      assert run(
               now: DateTime.add(SystemsClock.utc_now(), 320, :second),
               voice_port: OperatorVoice
             ) ==
               []
    end

    test "deterministic errors (:invalid_model_answer, :evaluator_unconfigured, malformed decision) fail immediately without retry and emit observability",
         %{connects: connects} do
      sentinel = "SECRET_PLAINTEXT_SENTINEL_9911"
      connect = connects["lark"]
      at = Integer.to_string(SystemsClock.system_time(:millisecond))

      cases = [
        {"triage", nil, {:error, :invalid_model_answer}, :invalid_model_answer,
         "invalid_decision"},
        {"operator_wake", OperatorVoice, {:error, :invalid_model_answer}, :invalid_model_answer,
         "invalid_decision"},
        {"triage", nil, {:error, :evaluator_unconfigured}, :evaluator_unconfigured,
         "evaluation_failed"},
        {"operator_wake", OperatorVoice, {:error, :evaluator_unconfigured},
         :evaluator_unconfigured, "evaluation_failed"},
        {"triage", nil, {:ok, %{"kind" => "bogus"}}, :invalid_decision, "invalid_decision"},
        {"operator_wake", OperatorVoice, {:ok, %{"kind" => "reply", "text" => "no"}},
         :invalid_decision, "invalid_decision"}
      ]

      for {{mode, voice_port, eval_result, expected_reason, expected_code}, idx} <-
            Enum.with_index(cases, 1) do
        decide(fn _request, _identity -> eval_result end)
        msg_id = "om_det_#{idx}"

        deliver(
          "lark",
          connect,
          envelope(msg_id, thread: "omt_det_#{idx}", at: at, text: "payload #{sentinel}")
        )

        run_opts =
          [
            provider_call:
              colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
            router_handoff: colleague_handoff()
          ] ++ if(voice_port, do: [voice_port: voice_port], else: [])

        {[{id, "failed"}], log} = with_log(fn -> run(run_opts) end)

        assert error(id) == ["failed", expected_code]
        assert log =~ "group_triage_evaluation_failed"
        assert log =~ "mode=#{mode}"
        assert log =~ "reason=#{expected_reason}"
        assert log =~ "outcome=failed"
        refute log =~ sentinel
      end
    end

    test "transient error on a batch missing inserted_at fails closed immediately without retry",
         %{connects: connects} do
      connect = connects["lark"]
      at = Integer.to_string(SystemsClock.system_time(:millisecond))

      deliver("lark", connect, envelope("om_no_ins", thread: "omt_no_ins", at: at))
      {:ok, [claimed]} = Store.claim_due_batches("test-node-no-ins", 1, later())
      batch = Map.delete(claimed, :inserted_at)

      decide(fn _request, _identity -> {:error, :model_failed} end)

      {outcome, log} =
        with_log(fn ->
          GroupTriage.process_batch(batch,
            evaluator: Evaluator,
            voice_port: OperatorVoice,
            provider_call:
              colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}})
          )
        end)

      assert outcome == %{state: "failed", error_code: "evaluation_failed"}
      assert log =~ "group_triage_evaluation_failed"
      assert log =~ "mode=operator_wake"
      assert log =~ "reason=model_failed"
      assert log =~ "outcome=failed"
    end

    test "repeated Worker timeouts stop after 2 evaluator calls and fail terminally on the 3rd claim (> 240s) for both triage and operator_wake",
         %{connects: connects} do
      connect = connects["lark"]
      base_now = SystemsClock.utc_now()
      at = Integer.to_string(DateTime.to_unix(base_now, :millisecond))

      for {mode, voice_port, idx} <- [{"triage", nil, 1}, {"operator_wake", OperatorVoice, 2}] do
        calls = :atomics.new(1, signed: false)

        decide(fn _request, _identity ->
          :atomics.add(calls, 1, 1)

          receive do
            :never -> :ok
          end
        end)

        deliver(
          "lark",
          connect,
          envelope("om_timeout_#{idx}", thread: "omt_timeout_#{idx}", at: at)
        )

        common_opts =
          [
            batch_timeout_ms: 40,
            provider_call:
              colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
            router_handoff: colleague_handoff()
          ] ++ if(voice_port, do: [voice_port: voice_port], else: [])

        # Claim 1 (t + 60s): killed by Worker timeout, evaluator called once.
        {res1, log1} =
          with_log(fn ->
            run(Keyword.put(common_opts, :now, DateTime.add(base_now, 60, :second)))
          end)

        assert res1 == []
        assert log1 =~ "group_triage_batch_timed_out"
        assert :atomics.get(calls, 1) == 1

        # Claim 2 (t + 190s, lease expired, age <= 240s): killed again, evaluator called twice.
        {res2, log2} =
          with_log(fn ->
            run(Keyword.put(common_opts, :now, DateTime.add(base_now, 190, :second)))
          end)

        assert res2 == []
        assert log2 =~ "group_triage_batch_timed_out"
        assert :atomics.get(calls, 1) == 2

        # Claim 3 (t + 320s, lease expired, age > 240s): fails before calling evaluator.
        {[{id, "failed"}], log3} =
          with_log(fn ->
            run(Keyword.put(common_opts, :now, DateTime.add(base_now, 320, :second)))
          end)

        assert error(id) == ["failed", "evaluation_failed"]
        assert :atomics.get(calls, 1) == 2
        assert log3 =~ "group_triage_evaluation_failed"
        assert log3 =~ "mode=#{mode}"
        assert log3 =~ "reason=evaluation_expired"
        assert log3 =~ "outcome=failed"

        # Claim 4 (t + 450s): terminal batch is never claimed again.
        assert run(Keyword.put(common_opts, :now, DateTime.add(base_now, 450, :second))) == []
        assert :atomics.get(calls, 1) == 2

        refute_received {:wrote, _, _}
        refute_received {:router_handoff, _, _, _, _, _}
        assert Platform.writes() == []
      end
    end
  end

  describe "Stage-1 intake pre-gate across :triage, :operator, :router, external, and :paused" do
    test "silences :triage, :operator, and :router without calling evaluator or router_handoff, and fails open on :investigate or raise",
         %{connects: connects} do
      owner = SystemsRuntime.Proc.self()
      connect = connects["lark"]
      at = Integer.to_string(SystemsClock.system_time(:millisecond))

      silence_chatter_gate = fn request, identity ->
        SystemsRuntime.Proc.send(owner, {:gated, request, identity})
        {:silence, "ambient_chatter"}
      end

      silence_peer_gate = fn request, identity ->
        SystemsRuntime.Proc.send(owner, {:gated_peer, request, identity})
        {:silence, "no_useful_addition"}
      end

      raising_gate = fn _request, _identity -> raise "jev unavailable" end
      investigate_gate = fn _request, _identity -> :investigate end

      # 1a. :triage silenced by gate with ambient_chatter -> evaluator never called
      decide(fn _request, _identity ->
        SystemsRuntime.Proc.send(owner, :evaluator_called)
        {:ok, %{"kind" => "silence", "reason_code" => "ambient_chatter"}}
      end)

      deliver("lark", connect, envelope("om_gate_t1", thread: "omt_gate_t1", at: at, text: "收到"))

      assert [{_id, "applied"}] =
               run(
                 provider_call:
                   colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
                 intake_gate: silence_chatter_gate
               )

      assert_received {:gated, %{"provider" => "lark"}, %{session_id: "group_triage_gate:" <> _}}
      refute_received :evaluator_called

      # 1b. :triage gate returns no_useful_addition (peer coordination) -> STILL enters evaluator so knowledge candidates are preserved
      decide(fn _request, _identity ->
        SystemsRuntime.Proc.send(owner, :evaluator_called_for_peer)

        {:ok,
         %{
           "kind" => "silence",
           "reason_code" => "no_useful_addition",
           "context_candidates" => [
             %{
               "kind" => "decision",
               "confidence" => "explicit",
               "subject" => "release_owner",
               "value" => "Alice owns v2.5 release",
               "source_message_ids" => ["om_gate_t2"]
             }
           ]
         }}
      end)

      deliver(
        "lark",
        connect,
        envelope("om_gate_t2", thread: "omt_gate_t2", at: at, text: "Alice owns v2.5 release")
      )

      {:ok, [peer_batch]} = Store.claim_due_batches("w-peer", 1, later())

      peer_outcome =
        GroupTriage.process_batch(
          peer_batch,
          [
            evaluator: Evaluator,
            provider_call:
              colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
            intake_gate: silence_peer_gate
          ] ++ knowledge_seams()
        )

      assert_received {:gated_peer, _, _}
      assert_received :evaluator_called_for_peer
      assert peer_outcome.state == "applied"
      assert peer_outcome.decision_kind == "silence"
      assert [%{"subject" => "release_owner"}] = peer_outcome.context_write.candidates

      :ok = Store.complete_batch(peer_batch.id, "w-peer", peer_outcome, later())

      # Restore simple evaluator for remaining operator/router checks
      decide(fn _request, _identity ->
        SystemsRuntime.Proc.send(owner, :evaluator_called)
        {:ok, %{"kind" => "silence", "reason_code" => "ambient_chatter"}}
      end)

      # 2. :operator silenced by gate -> evaluator never called and router_handoff never called
      deliver(
        "lark",
        connect,
        envelope("om_gate_op1", thread: "omt_gate_op1", at: at, text: "好的")
      )

      assert [{_id, "applied"}] =
               run(
                 voice_port: OperatorVoice,
                 provider_call:
                   colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
                 router_handoff: colleague_handoff(),
                 intake_gate: silence_peer_gate
               )

      assert_received {:gated_peer, _, _}
      refute_received :evaluator_called
      refute_received {:router_handoff, _, _, _, _, _}

      # 3. :operator gate raises -> fails open to evaluator
      deliver(
        "lark",
        connect,
        envelope("om_gate_op2", thread: "omt_gate_op2", at: at, text: "帮查下")
      )

      assert [{_id, "applied"}] =
               run(
                 voice_port: OperatorVoice,
                 provider_call:
                   colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
                 router_handoff: colleague_handoff(),
                 intake_gate: raising_gate
               )

      assert_received :evaluator_called

      # 4. :router silenced by ambient_chatter -> router_handoff never called
      deliver("lark", connect, envelope("om_gate_r1", thread: "omt_gate_r1", at: at, text: "ok"))

      assert [{_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 provider_call:
                   colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
                 router_handoff: colleague_handoff(),
                 intake_gate: silence_chatter_gate
               )

      assert_received {:gated, _, _}
      refute_received {:router_handoff, _, _, _, _, _}

      # 4b. :router gate returns no_useful_addition -> settles silently without waking router_handoff
      deliver(
        "lark",
        connect,
        envelope("om_gate_r1b", thread: "omt_gate_r1b", at: at, text: "peer update")
      )

      assert [{r1b_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 provider_call:
                   colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
                 router_handoff: colleague_handoff(),
                 intake_gate: silence_peer_gate
               )

      assert_received {:gated_peer, _, _}
      refute_received {:router_handoff, _, _, _, _, _}
      assert row(r1b_id) == ["applied", "silence", "no_useful_addition"]

      # 5. :router gate returns :investigate -> proceeds to router_handoff
      deliver("lark", connect, envelope("om_gate_r2", thread: "omt_gate_r2", at: at, text: "警报"))

      assert [{_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 provider_call:
                   colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
                 router_handoff: colleague_handoff(),
                 intake_gate: investigate_gate
               )

      assert_received {:router_handoff, _, _, _, _, _}
    end

    test "LarkSuite recent_context annotates self_bot, other_bot, and human speaker roles" do
      batch = %{
        id: "ltb_role_1",
        provider: "feishu",
        chat_id: "oc_role_1",
        thread_key: "",
        router_agent_id: "agt_role_1",
        message_ids: ["om_cur"],
        messages_json: [%{"message_id" => "om_cur", "sent_at_ms" => 4_000}]
      }

      connect = %{"bot_open_id" => "ou_self_bot", "app_id" => "cli_self"}

      read = fn "feishu", _, _, "get_chat_history", _ ->
        {:ok,
         %{
           "messages" => [
             %{
               "message_id" => "om_3",
               "sent_at_ms" => 3_000,
               "sender_id" => "ou_human_1",
               "sender_type" => "user",
               "sender_name" => "Lin",
               "text" => "thanks"
             },
             %{
               "message_id" => "om_2",
               "sent_at_ms" => 2_000,
               "sender_id" => "cli_other_app",
               "sender_type" => "app",
               "sender_name" => "AlertBot",
               "text" => "build green"
             },
             %{
               "message_id" => "om_1",
               "sent_at_ms" => 1_000,
               "sender_id" => "ou_self_bot",
               "sender_type" => "app",
               "sender_name" => "Comma",
               "text" => "Should I merge?"
             }
           ]
         }}
      end

      ctx = GroupTriage.LarkSuite.recent_context(batch, connect, provider_call: read)
      assert Enum.map(ctx, & &1["speaker_role"]) == ["self_bot", "other_bot", "human"]
    end

    test "AI colleague external chat and :paused state never invoke the intake gate", %{
      connects: connects
    } do
      owner = SystemsRuntime.Proc.self()
      connect = connects["lark"]
      at = Integer.to_string(SystemsClock.system_time(:millisecond))

      spy_gate = fn _request, _identity ->
        SystemsRuntime.Proc.send(owner, :gate_called)
        :investigate
      end

      # External sender on AI colleague (:operator) must fail closed BEFORE intake gate
      deliver(
        "lark",
        connect,
        envelope("om_gate_ext", thread: "omt_gate_ext", at: at, text: "hi")
      )

      assert [{_id, "applied"}] =
               run(
                 voice_port: OperatorVoice,
                 provider_call:
                   colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => true}}),
                 router_handoff: colleague_handoff(),
                 intake_gate: spy_gate
               )

      refute_received :gate_called
      refute_received {:router_handoff, _, _, _, _, _}

      # :paused must silence BEFORE intake gate
      deliver(
        "lark",
        connect,
        envelope("om_gate_paused", thread: "omt_gate_paused", at: at, text: "hi")
      )

      assert [{_id, "applied"}] =
               run(
                 voice_port: PausedVoice,
                 provider_call:
                   colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}}),
                 router_handoff: colleague_handoff(),
                 intake_gate: spy_gate
               )

      refute_received :gate_called
      refute_received {:router_handoff, _, _, _, _, _}
    end

    test "CMFT :router rate limits bot-only batches once threshold is reached", %{
      connects: connects
    } do
      connect = connects["lark"]
      now_ms = SystemsClock.system_time(:millisecond)

      for i <- 0..1 do
        :ok =
          GroupTriage.store_ambient(
            "lark",
            connect["tenant_id"],
            connect["connect_id"],
            @chat,
            "omt_bot_limit_#{i}",
            %{
              message_id: "om_bot_limit_#{i}",
              sender_id: "cli_alert",
              sender_type: "app",
              sender_name: "AlertBot",
              text: "Automated alert #{i}",
              sent_at_ms: now_ms + i
            }
          )

        assert [{_id, "applied"}] =
                 run(
                   voice_port: RouterVoice,
                   provider_call:
                     colleague_platform(
                       Integer.to_string(now_ms),
                       {:ok, %{"chat_id" => @chat, "external" => false}}
                     ),
                   router_handoff: colleague_handoff(),
                   operator_bot_wake_limit: 2
                 )

        assert_received {:router_handoff, _, _, _, _, _}
      end

      :ok =
        GroupTriage.store_ambient(
          "lark",
          connect["tenant_id"],
          connect["connect_id"],
          @chat,
          "omt_bot_limit_2",
          %{
            message_id: "om_bot_limit_2",
            sender_id: "cli_alert",
            sender_type: "app",
            sender_name: "AlertBot",
            text: "Automated alert 2 (rate limited)",
            sent_at_ms: now_ms + 2
          }
        )

      assert [{limited_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 provider_call:
                   colleague_platform(
                     Integer.to_string(now_ms),
                     {:ok, %{"chat_id" => @chat, "external" => false}}
                   ),
                 router_handoff: colleague_handoff(),
                 operator_bot_wake_limit: 2
               )

      refute_received {:router_handoff, _, _, _, _, _}

      assert [["applied", "silence", "bot_rate_limited", nil]] ==
               Repo.query!(
                 "SELECT state, decision_kind, reason_code, error_code FROM lark_suite_triage_batches WHERE id = $1",
                 [limited_id]
               ).rows
    end
  end

  describe "cloud :operator in-memory read-only fork and LarkSuite effect_started_at fencing" do
    setup %{connects: connects} do
      connect = connects["lark"]

      on_exit(fn ->
        Repo.query!(
          "DELETE FROM lark_suite_triage_batches WHERE tenant_id = $1 AND connect_id = $2",
          [connect["tenant_id"], connect["connect_id"]]
        )
      end)

      :ok
    end

    test "Feishu/Lark stays on operator_wake by default when group_triage_fork_providers only enables slack",
         %{connects: connects} do
      connect = connects["lark"]
      now_ms = SystemsClock.system_time(:millisecond)
      owner = SystemsRuntime.Proc.self()

      :ok =
        GroupTriage.store_ambient(
          "lark",
          connect["tenant_id"],
          connect["connect_id"],
          @chat,
          "omt_fork_default_wake",
          %{
            message_id: "om_fork_default_wake",
            sender_id: "ou_alice",
            sender_name: "Alice",
            text: "staging deploy failing",
            sent_at_ms: now_ms
          }
        )

      SystemsRuntime.put_env(:salix_im, :lark_triage_test_decision, fn _req, _id ->
        {:ok, %{"kind" => "silence", "reason_code" => "no_useful_addition"}}
      end)

      fork = fn _req, _id, _opts ->
        SystemsRuntime.Proc.send(owner, :unexpected_fork_called)
        {:ok, %{"kind" => "reply", "text" => "should not run"}}
      end

      assert [{_id, "applied"}] =
               run(
                 voice_port: OperatorVoice,
                 fork_evaluator: fork,
                 provider_call:
                   colleague_platform(
                     Integer.to_string(now_ms),
                     {:ok, %{"chat_id" => @chat, "external" => false}}
                   )
               )

      refute_received :unexpected_fork_called
    end

    test "Feishu/Lark :operator fork reply posts once and records operator_fork_reply (Stage-1 effect_fence write off)",
         %{connects: connects} do
      connect = connects["lark"]
      now_ms = SystemsClock.system_time(:millisecond)

      :ok =
        GroupTriage.store_ambient(
          "lark",
          connect["tenant_id"],
          connect["connect_id"],
          @chat,
          "omt_fork_reply_1",
          %{
            message_id: "om_fork_reply_1",
            sender_id: "ou_alice",
            sender_name: "Alice",
            text: "staging deploy failing with exit 137",
            sent_at_ms: now_ms
          }
        )

      fork = fn request, _identity, _opts ->
        assert request["internal_chat?"] == true
        assert request["connect_id"] == connect["connect_id"]
        {:ok, %{"kind" => "reply", "text" => "Exit 137 is OOM; bump staging memory to 4Gi."}}
      end

      assert [{id, "applied"}] =
               run(
                 voice_port: OperatorVoice,
                 fork_evaluator: fork,
                 fork_providers: ~w(slack feishu lark),
                 fork_opts: [billing_context: %{"billing_account_id" => "acct_test"}],
                 provider_call:
                   colleague_platform(
                     Integer.to_string(now_ms),
                     {:ok, %{"chat_id" => @chat, "external" => false}}
                   )
               )

      assert_received {:wrote, "send_message", %{"reply_to" => "om_fork_reply_1"}}

      assert [
               [
                 "applied",
                 "reply",
                 "operator_fork_reply",
                 "Exit 137 is OOM; bump staging memory to 4Gi.",
                 nil
               ]
             ] =
               Repo.query!(
                 "SELECT state, decision_kind, reason_code, reply_text, effect_started_at FROM lark_suite_triage_batches WHERE id = $1",
                 [id]
               ).rows
    end

    test "Feishu/Lark :operator fork TOCTOU external member join settles stale/audience_changed with zero posts",
         %{connects: connects} do
      connect = connects["lark"]
      now_ms = SystemsClock.system_time(:millisecond)
      {:ok, ext_agent} = Agent.start_link(fn -> false end)

      :ok =
        GroupTriage.store_ambient(
          "lark",
          connect["tenant_id"],
          connect["connect_id"],
          @chat,
          "omt_fork_toctou_1",
          %{
            message_id: "om_fork_toctou_1",
            sender_id: "ou_alice",
            sender_name: "Alice",
            text: "what is our internal deploy checklist?",
            sent_at_ms: now_ms
          }
        )

      internal_platform =
        colleague_platform(
          Integer.to_string(now_ms),
          {:ok, %{"chat_id" => @chat, "external" => false}}
        )

      provider_call = fn provider, agent, conn, op, params ->
        case op do
          "get_chat" ->
            {:ok, %{"chat_id" => @chat, "external" => Agent.get(ext_agent, & &1)}}

          _other ->
            internal_platform.(provider, agent, conn, op, params)
        end
      end

      fork = fn request, _identity, _opts ->
        assert request["internal_chat?"] == true
        Agent.update(ext_agent, fn _ -> true end)
        {:ok, %{"kind" => "reply", "text" => "Secret internal checklist"}}
      end

      assert [{id, "stale"}] =
               run(
                 voice_port: OperatorVoice,
                 fork_evaluator: fork,
                 fork_providers: ~w(slack feishu lark),
                 fork_opts: [billing_context: %{"billing_account_id" => "acct_test"}],
                 provider_call: provider_call
               )

      refute_received {:wrote, "send_message", _}

      assert [["stale", "reply", "audience_changed", nil]] ==
               Repo.query!(
                 "SELECT state, decision_kind, reason_code, error_code FROM lark_suite_triage_batches WHERE id = $1",
                 [id]
               ).rows
    end

    test "Feishu/Lark :operator fork escalate hands off to Router and TOCTOU external change settles stale/audience_changed",
         %{connects: connects} do
      owner = SystemsRuntime.Proc.self()
      now_ms = SystemsClock.system_time(:millisecond)

      for {provider, idx} <- Enum.with_index(["feishu", "lark"], 1) do
        connect = connects[provider]
        summary = "Unowned staging alert on #{provider} needs Router investigation."

        :ok =
          GroupTriage.store_ambient(
            provider,
            connect["tenant_id"],
            connect["connect_id"],
            @chat,
            "omt_fork_esc_#{idx}",
            %{
              message_id: "om_fork_esc_#{idx}",
              sender_id: "ou_alice",
              sender_name: "Alice",
              text: "staging queue stuck, who owns this?",
              sent_at_ms: now_ms
            }
          )

        handoff = fn _group, content, _metadata, _source_id, enqueue_opts ->
          SystemsRuntime.Proc.send(owner, {:lark_fork_handoff, provider, content, enqueue_opts})
          {:ok, :queued}
        end

        fork = fn request, _identity, _opts ->
          assert request["internal_chat?"] == true
          {:ok, %{"kind" => "escalate", "summary" => summary}}
        end

        assert [{id, "applied"}] =
                 run(
                   voice_port: OperatorVoice,
                   fork_evaluator: fork,
                   fork_providers: ~w(slack feishu lark),
                   fork_opts: [billing_context: %{"billing_account_id" => "acct_test"}],
                   router_handoff: handoff,
                   provider_call:
                     colleague_platform(
                       Integer.to_string(now_ms),
                       {:ok, %{"chat_id" => @chat, "external" => false}}
                     )
                 )

        assert_received {:lark_fork_handoff, ^provider, content, enqueue_opts}
        assert Keyword.get(enqueue_opts, :assigned) == false
        assert content =~ summary

        assert [["applied", "delegate", "operator_fork_escalate", nil]] ==
                 Repo.query!(
                   "SELECT state, decision_kind, reason_code, error_code FROM lark_suite_triage_batches WHERE id = $1",
                   [id]
                 ).rows
      end

      # TOCTOU: internal chat becomes external before escalate handoff -> stale/audience_changed with zero Router handoff.
      for {provider, idx} <- Enum.with_index(["feishu", "lark"], 1) do
        connect = connects[provider]
        {:ok, ext_agent} = Agent.start_link(fn -> false end)

        :ok =
          GroupTriage.store_ambient(
            provider,
            connect["tenant_id"],
            connect["connect_id"],
            @chat,
            "omt_fork_esc_toctou_#{idx}",
            %{
              message_id: "om_fork_esc_toctou_#{idx}",
              sender_id: "ou_alice",
              sender_name: "Alice",
              text: "staging alert before external join",
              sent_at_ms: now_ms
            }
          )

        internal_platform =
          colleague_platform(
            Integer.to_string(now_ms),
            {:ok, %{"chat_id" => @chat, "external" => false}}
          )

        provider_call = fn p, agent, conn, op, params ->
          case op do
            "get_chat" ->
              {:ok, %{"chat_id" => @chat, "external" => Agent.get(ext_agent, & &1)}}

            _other ->
              internal_platform.(p, agent, conn, op, params)
          end
        end

        handoff = fn _group, _content, _metadata, _source_id, _enqueue_opts ->
          SystemsRuntime.Proc.send(owner, {:unexpected_handoff, provider})
          {:ok, :queued}
        end

        fork = fn request, _identity, _opts ->
          assert request["internal_chat?"] == true
          Agent.update(ext_agent, fn _ -> true end)
          {:ok, %{"kind" => "escalate", "summary" => "needs router help"}}
        end

        assert [{id, "stale"}] =
                 run(
                   voice_port: OperatorVoice,
                   fork_evaluator: fork,
                   fork_providers: ~w(slack feishu lark),
                   fork_opts: [billing_context: %{"billing_account_id" => "acct_test"}],
                   router_handoff: handoff,
                   provider_call: provider_call
                 )

        refute_received {:unexpected_handoff, ^provider}

        assert [["stale", "delegate", "audience_changed", nil]] ==
                 Repo.query!(
                   "SELECT state, decision_kind, reason_code, error_code FROM lark_suite_triage_batches WHERE id = $1",
                   [id]
                 ).rows
      end
    end

    test "LarkSuite effect_started_at fences crash recovery as effect_unknown so a reply is never sent twice",
         %{connects: connects} do
      connect = connects["lark"]
      t0 = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(t0, :millisecond)

      :ok =
        GroupTriage.store_ambient(
          "lark",
          connect["tenant_id"],
          connect["connect_id"],
          @chat,
          "",
          %{
            message_id: "om_fence_1",
            sender_id: "ou_lin",
            sender_name: "Lin",
            text: "need help with build",
            sent_at_ms: now_ms
          }
        )

      t_claim = DateTime.add(t0, 60, :second)
      assert {:ok, [claimed]} = Store.claim_due_batches("node_a", 10, now: t_claim)

      # Simulate a Stage-2 node writing effect_started_at before crashing.
      Repo.query!(
        "UPDATE lark_suite_triage_batches SET effect_started_at = $2 WHERE id = $1",
        [claimed.id, t_claim]
      )

      # Worker crashes before complete_batch; after lease expiry (120s), Stage-1
      # nodes must NOT re-claim this batch — they settle it as failed/effect_unknown.
      t_after_lease = DateTime.add(t_claim, 130, :second)
      assert {:ok, []} = Store.claim_due_batches("node_b", 10, now: t_after_lease)

      assert [["failed", "effect_unknown", effect_started_at]] =
               Repo.query!(
                 "SELECT state, error_code, effect_started_at FROM lark_suite_triage_batches WHERE id = $1",
                 [claimed.id]
               ).rows

      refute is_nil(effect_started_at)
    end

    test "LarkSuite ingress sets empty query_text for synthetic media types while preserving literal [image] text",
         %{connects: connects} do
      connect = connects["feishu"]
      sender = %{"sender_type" => "user", "sender_id" => %{"open_id" => "ou_lin"}}
      parent = SystemsRuntime.Proc.self()

      reader = fn _project_id, opts ->
        SystemsRuntime.Proc.send(parent, {:reader_called, opts[:query]})
        {:ok, []}
      end

      t0 = SystemsClock.utc_now()
      base_ms = DateTime.to_unix(t0, :millisecond)

      for {msg_type, idx} <- Enum.with_index(~w(image file audio media), 1) do
        :ok =
          GroupTriage.LarkSuite.observe_ambient(
            "feishu",
            connect,
            %{
              "chat_id" => @chat,
              "chat_type" => "group",
              "message_id" => "om_media_#{idx}",
              "message_type" => msg_type,
              "content" => Jason.encode!(%{"image_key" => "img_#{idx}"}),
              "create_time" => Integer.to_string(base_ms + idx * 1_000)
            },
            sender
          )

        assert {:ok, [batch]} =
                 Store.claim_due_batches("node_media_#{idx}", 10,
                   now: DateTime.add(t0, idx * 120, :second)
                 )

        [msg] = batch.messages_json
        assert msg["text"] == "[#{msg_type}]"
        assert msg["query_text"] == ""
        assert SalixIM.GroupTriage.Knowledge.batch_query(batch) == ""

        assert [] ==
                 SalixIM.GroupTriage.Knowledge.read_for_batch(
                   {:ok, %{project_id: "prj_1", agent_id: "agt_1"}},
                   batch,
                   context_reader: reader
                 )

        refute_received {:reader_called, _}
        Repo.query!("DELETE FROM lark_suite_triage_batches WHERE id = $1", [batch.id])
      end

      # User literally writes "[image]" in a text message: query_text is omitted and preserved.
      :ok =
        GroupTriage.LarkSuite.observe_ambient(
          "feishu",
          connect,
          %{
            "chat_id" => @chat,
            "chat_type" => "group",
            "message_id" => "om_literal_image",
            "message_type" => "text",
            "content" => Jason.encode!(%{"text" => "[image]"}),
            "create_time" => Integer.to_string(base_ms + 10_000)
          },
          sender
        )

      assert {:ok, [text_batch]} =
               Store.claim_due_batches("node_literal", 10, now: DateTime.add(t0, 600, :second))

      [text_msg] = text_batch.messages_json
      assert text_msg["text"] == "[image]"
      refute Map.has_key?(text_msg, "query_text")
      assert SalixIM.GroupTriage.Knowledge.batch_query(text_batch) == "[image]"
    end

    test "Standard CFT (:router) on LarkSuite passes durable_memory?: true to intake gate and includes knowledge_query",
         %{connects: connects} do
      connect = connects["feishu"]
      owner = SystemsRuntime.Proc.self()
      at = Integer.to_string(SystemsClock.system_time(:millisecond))

      gate = fn _request, _identity, gate_opts ->
        SystemsRuntime.Proc.send(owner, {:lark_gate_opts, gate_opts})
        :investigate
      end

      handoff = fn _group_id, _content, _metadata, _source_id, enqueue_opts ->
        SystemsRuntime.Proc.send(owner, {:lark_router_enqueue_opts, enqueue_opts})
        {:ok, :queued}
      end

      deliver("feishu", connect, envelope("om_cft_router_1", at: at, text: "发布窗口改到周五"))

      assert [{_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 intake_gate: gate,
                 router_handoff: handoff,
                 provider_call:
                   colleague_platform(at, {:ok, %{"chat_id" => @chat, "external" => false}})
               )

      assert_received {:lark_gate_opts, gate_opts}
      assert Keyword.get(gate_opts, :durable_memory?) == true
      assert_received {:lark_router_enqueue_opts, enqueue_opts}
      assert Keyword.get(enqueue_opts, :assigned) == false
      assert Keyword.get(enqueue_opts, :knowledge_query) == "发布窗口改到周五"
      refute Keyword.has_key?(enqueue_opts, :command_text)
    end
  end
end
