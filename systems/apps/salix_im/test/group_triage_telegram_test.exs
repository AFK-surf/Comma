defmodule SalixIM.GroupTriageTelegramTest do
  @moduledoc """
  Telegram group triage: a watched group's message that did not address the
  bot (`SalixIM.GroupTriage.Telegram.observe_telegram/2`), the debounce batch,
  `SalixIM.GroupTriage.Worker.process_once/1`, and the Bot API writes
  against a local Plug. A Telegram group is always external: nothing of it
  reaches the shared Router or the workspace knowledge. The model is a test
  evaluator.
  """

  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixIM.GroupTriage
  alias SalixIM.GroupTriage.Worker
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{CasRecord, Keys, Repo}
  alias SalixStore.GroupTriage, as: Store

  @chat "-1001"

  defmodule BotApi do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def requests, do: Agent.get(__MODULE__, &Enum.reverse/1)

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      method = conn.request_path |> String.split("/") |> List.last()
      Agent.update(__MODULE__, &[{method, Jason.decode!(raw)} | &1])
      body = %{"ok" => true, "result" => %{"message_id" => 77}}
      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
    end
  end

  defmodule Evaluator do
    @moduledoc false
    def evaluate(request, _identity) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_owner),
        {:evaluated, request}
      )

      {:ok, SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_decision)}
    end
  end

  defmodule Delegator do
    @moduledoc false
    def delegate(batch, _connect, _decision, opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_owner),
        {:delegated, batch.id, batch.group_id, batch.provider, batch.chat_id,
         opts[:external_chat]}
      )

      {:ok, "cnv1_telegram_task"}
    end
  end

  setup do
    {:ok, _started} = Application.ensure_all_started(:req)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    Repo.query!(
      "WITH _s AS (DELETE FROM slack_group_triage_batches), _b AS (DELETE FROM lark_suite_triage_batches), _c AS (DELETE FROM lark_suite_triage_chats) DELETE FROM lark_suite_triage_sources"
    )

    keys = [:telegram_api_base_url, :lark_triage_test_owner, :lark_triage_test_decision]
    previous = for key <- keys, do: {key, SystemsRuntime.get_env(:salix_im, key)}

    start_supervised!(BotApi)
    port = BanditServer.start_plug!(BotApi)
    SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, "http://127.0.0.1:#{port}")
    SystemsRuntime.put_env(:salix_im, :lark_triage_test_owner, SystemsRuntime.Proc.self())

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> SystemsRuntime.delete_env(:salix_im, key)
        {key, value} -> SystemsRuntime.put_env(:salix_im, key, value)
      end)
    end)

    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = SalixStore.Ids.new_group_id(tenant)
    router = "agt_router_#{suffix}"

    connect = %{
      "provider" => "telegram",
      "tenant_id" => tenant,
      "group_id" => group,
      "connect_id" => "con_tg_#{suffix}",
      "bot_token" => "123:abc",
      "bot_user_id" => "900",
      "bot_username" => "relay_bot",
      "can_read_all_group_messages" => false,
      "allowed_chat_ids" => [@chat],
      "status" => "connected",
      "created_at" => 1,
      "updated_at" => 1
    }

    {:ok, _group} =
      CasRecord.create(Keys.ctl_group(group), %{
        "group_id" => group,
        "tenant_id" => tenant,
        "name" => "Telegram Triage Swarm",
        "router_conversation_id" => "cnv1_router_#{group}",
        "router_agent_id" => router
      })

    {:ok, _created} = CasRecord.create(Keys.ctl_im_connect(group, connect["connect_id"]), connect)

    {:ok, _source} =
      Store.upsert_source(%{
        tenant_id: tenant,
        provider: "telegram",
        connect_id: connect["connect_id"],
        group_id: group,
        router_agent_id: router,
        enabled: true
      })

    {:ok, _chat} =
      Store.add_or_enable_chat(%{
        tenant_id: tenant,
        provider: "telegram",
        connect_id: connect["connect_id"],
        group_id: group,
        chat_id: @chat,
        chat_name: "中转站用户群"
      })

    {:ok, connect: connect, tenant: tenant, group: group, router: router}
  end

  defp message(id, opts \\ []) do
    %{
      "message_id" => id,
      "date" => 1_795_080_000,
      "text" => Keyword.get(opts, :text, "gpt-5 走中转站现在多少钱一百万 token？"),
      "chat" => %{"id" => Keyword.get(opts, :chat, -1001), "type" => "supergroup"},
      "from" => %{"id" => 42, "is_bot" => Keyword.get(opts, :bot, false), "first_name" => "Lin"}
    }
  end

  defp decide(decision),
    do: SystemsRuntime.put_env(:salix_im, :lark_triage_test_decision, decision)

  # The hand-off to the shared Router, which no Telegram group may reach.
  defp handoff_spy do
    owner = SystemsRuntime.Proc.self()

    fn _group_id, content, _metadata, _source_id ->
      SystemsRuntime.Proc.send(owner, {:handoff, content})
      {:ok, :queued}
    end
  end

  defp run(opts \\ []) do
    later = DateTime.add(SystemsClock.utc_now(), 60, :second)
    Worker.process_once([now: later, evaluator: Evaluator] ++ opts)
  end

  test "only a person's text in a watched group is batched, named by the message", %{
    connect: connect
  } do
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(10))
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(11, bot: true))
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(12, chat: -1002))
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(13, text: ""))

    decide(%{"kind" => "silence", "reason_code" => "ambient_chatter"})
    assert [{_batch, "applied"}] = run()

    assert_received {:evaluated, request}
    assert %{"provider" => "telegram", "recent_context" => []} = request
    assert [%{"message_id" => "10", "sender_name" => "Lin"}] = request["messages"]
    assert BotApi.requests() == []
  end

  test "a quoted earlier message reaches the evaluator as recent context", %{connect: connect} do
    quoted = %{
      "message_id" => 5,
      "date" => 1_795_079_000,
      "text" => "充值以后余额没变，订单号 A123",
      "from" => %{"id" => 7, "is_bot" => false, "first_name" => "Mo"}
    }

    :ok =
      GroupTriage.Telegram.observe_telegram(
        connect,
        message(60, text: "同问，这个怎么解决？") |> Map.put("reply_to_message", quoted)
      )

    decide(%{"kind" => "silence", "reason_code" => "ambient_chatter"})
    assert [{_batch, "applied"}] = run()

    assert_received {:evaluated, request}

    assert [
             %{
               "message_id" => "5",
               "sender_name" => "Mo",
               "text" => "充值以后余额没变，订单号 A123",
               "sent_at_ms" => 1_795_079_000_000
             }
           ] = request["recent_context"]

    assert [%{"message_id" => "60", "reply_to_message_id" => "5"}] = request["messages"]
  end

  test "a forum topic's first message is not a quote", %{connect: connect} do
    topic_start = %{
      "message_id" => 3,
      "date" => 1_795_079_000,
      "text" => "售后",
      "forum_topic_created" => %{"name" => "售后"}
    }

    :ok =
      GroupTriage.Telegram.observe_telegram(
        connect,
        message(61)
        |> Map.merge(%{
          "is_topic_message" => true,
          "message_thread_id" => 3,
          "reply_to_message" => topic_start
        })
      )

    decide(%{"kind" => "silence", "reason_code" => "ambient_chatter"})
    assert [{_batch, "applied"}] = run()

    assert_received {:evaluated, request}
    assert request["recent_context"] == []
    refute Map.has_key?(hd(request["messages"]), "reply_to_message_id")
  end

  test "a Telegram group reads no workspace knowledge and no team context",
       %{connect: connect} do
    owner = SystemsRuntime.Proc.self()
    quoted = %{"message_id" => 9, "date" => 1_795_079_000, "text" => "充值以后余额没变"}

    :ok =
      GroupTriage.Telegram.observe_telegram(
        connect,
        message(63, text: "同问") |> Map.put("reply_to_message", quoted)
      )

    reader = fn _project_id, opts ->
      SystemsRuntime.Proc.send(owner, {:knowledge_query, opts[:query]})
      {:ok, []}
    end

    decide(%{"kind" => "silence", "reason_code" => "ambient_chatter"})

    assert [{_batch, "applied"}] =
             run(
               knowledge_scope: {:ok, %{project_id: "prj_tg", agent_id: "agt_tg"}},
               context_reader: reader
             )

    refute_received {:knowledge_query, _query}
    assert_received {:evaluated, request}
    refute Map.has_key?(request, "team_knowledge")
    refute Map.has_key?(request, "team_context")
  end

  test "messages of one second are ordered by id: the batch holding the newest answers, a late older one does not",
       %{connect: connect} do
    # 98 and 100 share a second; 100 is the newest though "100" < "98" as text.
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(98))
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(100))
    decide(%{"kind" => "reply", "text" => "按官方价 8 折计。"})

    assert [{_first, "applied"}] = run()
    assert [{"sendMessage", body}] = BotApi.requests()
    assert body["reply_parameters"]["message_id"] == "100"

    # 99 of the same second arrives late: the batch that answered 100 is newer.
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(99))
    assert [{late, "stale"}] = run()
    assert [{"sendMessage", _body}] = BotApi.requests()

    assert %{rows: [["superseded"]]} =
             Repo.query!("SELECT reason_code FROM lark_suite_triage_batches WHERE id = $1", [late])
  end

  test "a reply answers the newest message as a Telegram reply", %{connect: connect} do
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(20))
    decide(%{"kind" => "reply", "text" => "按官方价 8 折计。"})

    assert [{_batch, "applied"}] = run()

    assert [{"sendMessage", body}] = BotApi.requests()
    assert %{"chat_id" => @chat, "reply_parameters" => %{"message_id" => "20"}} = body
    assert body["text"] =~ "8 折"
  end

  test "a reaction sets a Telegram emoji on the newest message", %{connect: connect} do
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(30))
    decide(%{"kind" => "reaction", "emoji_type" => "THUMBSUP"})

    assert [{_batch, "applied"}] = run()

    assert [{"setMessageReaction", body}] = BotApi.requests()

    assert %{"chat_id" => @chat, "message_id" => 30, "reaction" => [%{"emoji" => "👍"}]} =
             body
  end

  test "a delegation opens a private investigation; the shared Router gets nothing", %{
    connect: connect,
    group: group
  } do
    quoted = %{"message_id" => 8, "date" => 1_795_079_000, "text" => "渠道 B 一直 502"}

    :ok =
      GroupTriage.Telegram.observe_telegram(
        connect,
        message(40) |> Map.put("reply_to_message", quoted)
      )

    decide(%{
      "kind" => "delegate",
      "task_title" => "查 gpt-5 价格",
      "task_prompt" => "Look up the current gpt-5 price for Lin."
    })

    assert [{batch_id, "applied"}] =
             run(
               router_handoff: handoff_spy(),
               task_delegator: Delegator,
               private_investigation: true
             )

    assert_received {:delegated, ^batch_id, ^group, "telegram", @chat, true}
    refute_received {:handoff, _content}
    assert BotApi.requests() == []
  end

  test "a delegation with private investigations off is silent, not handed to the Router", %{
    connect: connect
  } do
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(41))
    decide(%{"kind" => "delegate", "task_title" => "查价格", "task_prompt" => "Look it up."})

    assert [{_batch, _state}] =
             run(
               router_handoff: handoff_spy(),
               task_delegator: Delegator,
               private_investigation: false
             )

    refute_received {:delegated, _, _, _, _, _}
    refute_received {:handoff, _content}
    assert BotApi.requests() == []
  end

  defmodule RouterVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :router}
  end

  test "a Swarm whose Router runs on CMFT is never handed a Telegram group's batch", %{
    connect: connect
  } do
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(60))

    assert [{batch_id, "stale"}] = run(voice_port: RouterVoice, router_handoff: handoff_spy())

    assert %{rows: [["audience_changed"]]} =
             Repo.query!("SELECT reason_code FROM lark_suite_triage_batches WHERE id = $1", [
               batch_id
             ])

    refute_received {:handoff, _content}
    refute_received {:evaluated, _request}
    assert BotApi.requests() == []
  end

  test "a group no longer allowed gets no investigation", %{connect: connect, group: group} do
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(50))

    {:ok, _updated} =
      CasRecord.update(Keys.ctl_im_connect(group, connect["connect_id"]), fn current ->
        Map.put(current, "allowed_chat_ids", ["-1009"])
      end)

    decide(%{"kind" => "delegate", "task_title" => "查价格", "task_prompt" => "Look it up."})

    assert [{_batch, "failed"}] = run(task_delegator: Delegator, private_investigation: true)
    refute_received {:delegated, _, _, _, _, _}
  end

  test "a Telegram group reads none of the project's knowledge and stores none of its own, even a grounded candidate",
       %{
         connect: connect
       } do
    Repo.query!("DELETE FROM triage_context_entries")
    project_id = "prj_shared_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    bft_agent_id = "bft_agt_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    scope = {:ok, %{project_id: project_id, agent_id: bft_agent_id}}

    # Seed one active Slack project fact and one active Slack personal preference.
    for {entry_id, kscope, owner, subject, value} <- [
          {
            "triage-context-slack-proj",
            "project",
            %{"kind" => "project", "id" => project_id},
            "中转站 gpt-5 计费",
            "按官方价 8 折计费"
          },
          {
            "triage-context-slack-person",
            "person",
            %{"kind" => "person", "id" => "slack-user://T1/U_ALICE"},
            "中转站 gpt-5 计费偏好",
            "个人更喜欢先测后发"
          }
        ] do
      Repo.query!(
        """
        INSERT INTO triage_context_entries
          (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
           state, payload, inserted_at, updated_at)
        VALUES ($1, $2, $3, 'project_fact', $4, $5, $6, 'active', $7, now(), now())
        """,
        [
          entry_id,
          project_id,
          bft_agent_id,
          SalixStore.Crypto.hex("sub:#{entry_id}"),
          SalixStore.Crypto.hex("val:#{entry_id}"),
          SalixStore.Crypto.hex("ev:#{entry_id}"),
          %{
            "schema" => "comma.triage-context-entry.v1",
            "entry_id" => entry_id,
            "kind" => "project_fact",
            "subject" => subject,
            "value" => value,
            "confidence" => "explicit",
            "knowledge_scope" => kscope,
            "scope_owner" => owner,
            "source_refs" => ["slack://T1/C1/1/1.000001"]
          }
        ]
      )
    end

    :ok = GroupTriage.Telegram.observe_telegram(connect, message(60))

    decide(%{
      "kind" => "reply",
      "text" => "中转站 gpt-5 按官方价 8 折计费。",
      "context_candidates" => [
        %{
          "kind" => "decision",
          "subject" => "中转站充值渠道",
          "value" => "统一走工单并附 Bearer tok-abc12345 校验",
          "confidence" => "explicit",
          "source_message_ids" => ["60"]
        },
        %{
          "kind" => "decision",
          "subject" => "Authorization",
          "value" => "需要管理员审批",
          "confidence" => "explicit",
          "source_message_ids" => ["60"]
        },
        %{
          "kind" => "project_fact",
          "subject" => "伪造来源",
          "value" => "这条不应入库",
          "confidence" => "explicit",
          "source_message_ids" => ["999"]
        }
      ]
    })

    # Running process_batch directly does not persist before Worker confirms lease ownership.
    later = DateTime.add(SystemsClock.utc_now(), 10, :second)

    [claimed] =
      SalixStore.GroupTriage.claim_due_batches("holder-test", 1, now: later)
      |> elem(1)

    outcome =
      GroupTriage.process_batch(claimed,
        evaluator: Evaluator,
        now: later,
        knowledge_scope: scope
      )

    assert outcome.state == "applied"
    refute outcome[:context_write]

    assert :ok = SalixStore.GroupTriage.complete_batch(claimed.id, "holder-test", outcome)
    assert :ok = GroupTriage.persist_context(claimed, outcome, knowledge_scope: scope)

    assert_received {:evaluated, request}
    assert request["capabilities"] == %{"thread_escalation" => "task_thread"}
    refute Map.has_key?(request, "team_knowledge")

    # Only the two seeded facts of other chats remain.
    assert %{rows: [[2]]} = Repo.query!("SELECT count(*) FROM triage_context_entries")
  end

  test "supports expanded standard emojis, admin available_reactions, and custom emoji reactions",
       %{connect: connect} do
    # 1. Expanded standard Telegram emoji works directly.
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(80))
    decide(%{"kind" => "reaction", "emoji_type" => "🔥"})

    assert [{_batch, "applied"}] = run()
    assert_received {:evaluated, request1}
    assert "🔥" in request1["expression_context"]["allowed_emojis"]

    assert [
             {"setMessageReaction",
              %{
                "chat_id" => @chat,
                "message_id" => 80,
                "reaction" => [%{"type" => "emoji", "emoji" => "🔥"}]
              }}
           ] = BotApi.requests()

    # 2. Admin-configured available_reactions restricts standard emojis and enables group custom_emoji_id.
    :ok =
      SalixIM.ProviderObservations.record_telegram_chat_info(connect, @chat, %{
        "id" => -1001,
        "type" => "supergroup",
        "title" => "中转站用户群",
        "sticker_set_name" => "team_stickers",
        "custom_emoji_sticker_set_name" => "team_custom_emojis",
        "available_reactions" => [
          %{"type" => "emoji", "emoji" => "🎉"},
          %{"type" => "custom_emoji", "custom_emoji_id" => "5368324170671202286"}
        ]
      })

    :ok = GroupTriage.Telegram.observe_telegram(connect, message(81))
    decide(%{"kind" => "reaction", "emoji_type" => "custom_emoji:5368324170671202286"})

    assert [{_batch, "applied"}] = run()
    assert_received {:evaluated, request2}
    ctx2 = request2["expression_context"]
    assert ctx2["standard_emojis"] == ["🎉"]
    assert ctx2["custom_emojis"] == ["custom_emoji:5368324170671202286"]
    assert ctx2["sticker_set_name"] == "team_stickers"
    assert ctx2["custom_emoji_sticker_set_name"] == "team_custom_emojis"

    assert {"setMessageReaction",
            %{
              "chat_id" => @chat,
              "message_id" => 81,
              "reaction" => [
                %{"type" => "custom_emoji", "custom_emoji_id" => "5368324170671202286"}
              ]
            }} = List.last(BotApi.requests())

    # Disallowed standard emoji when chat restricts available_reactions fails validation.
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(82))
    decide(%{"kind" => "reaction", "emoji_type" => "👍"})
    requests_before = length(BotApi.requests())
    assert [{_batch, "failed"}] = run()
    assert length(BotApi.requests()) == requests_before
  end

  test "inbound message_reaction update exposes custom emoji on that message without waking Router",
       %{connect: connect} do
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(90))

    # Human adds a custom emoji reaction to message 90.
    assert {:ok, :observed} =
             SalixIM.ProviderHTTP.handle_telegram_update(connect, %{
               "update_id" => 9001,
               "message_reaction" => %{
                 "chat" => %{"id" => -1001, "type" => "supergroup"},
                 "message_id" => 90,
                 "user" => %{"id" => 42, "is_bot" => false},
                 "new_reaction" => [
                   %{"type" => "custom_emoji", "custom_emoji_id" => "999000111222"}
                 ]
               }
             })

    # Bot's own reaction is ignored.
    assert {:ok, :observed} =
             SalixIM.ProviderHTTP.handle_telegram_update(connect, %{
               "update_id" => 9002,
               "message_reaction" => %{
                 "chat" => %{"id" => -1001, "type" => "supergroup"},
                 "message_id" => 90,
                 "user" => %{"id" => 900, "is_bot" => true},
                 "new_reaction" => [
                   %{"type" => "custom_emoji", "custom_emoji_id" => "888888888"}
                 ]
               }
             })

    decide(%{"kind" => "reaction", "emoji_type" => "custom_emoji:999000111222"})
    assert [{_batch, "applied"}] = run()
    assert_received {:evaluated, request}

    assert "custom_emoji:999000111222" in request["expression_context"]["custom_emojis"]
    refute "custom_emoji:888888888" in request["expression_context"]["custom_emojis"]

    assert [
             {"setMessageReaction",
              %{
                "chat_id" => @chat,
                "message_id" => 90,
                "reaction" => [%{"type" => "custom_emoji", "custom_emoji_id" => "999000111222"}]
              }}
           ] = BotApi.requests()
  end

  defmodule DeliverySpy do
    @moduledoc false
    @behaviour SalixIM.Ports.AgentDelivery

    @impl true
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(agent_id, payload, opts \\ []) do
      if pid = SystemsRuntime.get_env(:salix_im, :tg_triage_delivery_spy_pid) do
        SystemsRuntime.Proc.send(pid, {:router_delivery, agent_id, payload, opts})
      end

      {:ok, :queued}
    end
  end

  test "watched Telegram group skips context_only Router enqueue and an unwatched group's is ignored; bound Task topics keep their routing",
       %{connect: connect, tenant: tenant, group: group} do
    previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, DeliverySpy)
    SystemsRuntime.put_env(:salix_im, :tg_triage_delivery_spy_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      if previous_delivery,
        do: SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, previous_delivery),
        else: SystemsRuntime.delete_env(:salix_im, :agent_delivery_mod)

      SystemsRuntime.delete_env(:salix_im, :tg_triage_delivery_spy_pid)

      Repo.query!(
        "DELETE FROM lark_suite_triage_batches WHERE tenant_id = $1",
        [tenant]
      )
    end)

    router_agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "name" => "Router",
        "role" => "router"
      })

    worker_agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "name" => "Worker",
        "role" => "worker"
      })

    router_agent_id = router_agent["agent_id"]

    {:ok, _} =
      CasRecord.update(Keys.ctl_group(group), fn current ->
        current
        |> Map.put("router_agent_id", router_agent_id)
        |> Map.put("router_conversation_id", SalixStore.Ids.new_conversation_id())
      end)

    {:ok, _} =
      CasRecord.update(Keys.ctl_im_connect(group, connect["connect_id"]), fn current ->
        Map.put(current, "allowed_chat_ids", [@chat, "-1002"])
      end)

    connect = Map.put(connect, "allowed_chat_ids", [@chat, "-1002"])

    assert GroupTriage.Telegram.watched_chat?(connect, message(100))
    refute GroupTriage.Telegram.watched_chat?(connect, message(101, chat: -1002))

    # 1. Watched Telegram group unmentioned message -> GroupTriage only, zero Router context_only.
    watched_update = %{
      "update_id" => 9101,
      "message" => message(100, text: "群里讨论下明天的发版窗口")
    }

    assert {:ok, :queued} = SalixIM.ProviderHTTP.handle_telegram_update(connect, watched_update)

    # Unknown bare slash command in a watched group also stays context_only:
    # observed by GroupTriage, never creating a PrivacyCftRouter binding or waking Router.
    watched_bare_cmd = %{
      "update_id" => 91011,
      "message" => message(1001, text: "/order_lookup 12345")
    }

    assert {:ok, :queued} = SalixIM.ProviderHTTP.handle_telegram_update(connect, watched_bare_cmd)

    assert %{rows: [[@chat, ["100", "1001"]]]} =
             Repo.query!(
               "SELECT chat_id, message_ids FROM lark_suite_triage_batches WHERE tenant_id = $1 AND provider = 'telegram'",
               [tenant]
             )

    assert :none = SalixStore.PrivacyCftBindings.get(group, connect["connect_id"], @chat)
    refute_received {:router_delivery, ^router_agent_id, _, _}

    # 2. Unwatched Telegram group unmentioned message and unknown bare slash command -> ignored.
    unwatched_update = %{
      "update_id" => 9102,
      "message" => message(101, chat: -1002, text: "未监听群的普通消息")
    }

    assert {:error, {:ignored, :external_chat}} =
             SalixIM.ProviderHTTP.handle_telegram_update(connect, unwatched_update)

    unwatched_bare_cmd = %{
      "update_id" => 91021,
      "message" => message(1011, chat: -1002, text: "/order_lookup 12345")
    }

    assert {:error, {:ignored, :external_chat}} =
             SalixIM.ProviderHTTP.handle_telegram_update(connect, unwatched_bare_cmd)

    assert :none = SalixStore.PrivacyCftBindings.get(group, connect["connect_id"], "-1002")
    refute_received {:router_delivery, ^router_agent_id, _, _}

    # A message to the bot in either group enters that group's own Task.
    for {id, chat} <- [{102, -1002}, {103, -1001}] do
      assert {:ok, :queued} =
               SalixIM.ProviderHTTP.handle_telegram_update(connect, %{
                 "update_id" => 9200 + id,
                 "message" => message(id, chat: chat, text: "@relay_bot order of #{chat}")
               })
    end

    refute_received {:router_delivery, ^router_agent_id, _, _}

    assert [{:ok, one}, {:ok, two}] =
             for(
               chat <- ["-1002", @chat],
               do: SalixStore.PrivacyCftBindings.get(group, connect["connect_id"], chat)
             )

    assert one["external"] and two["external"]
    assert one["conversation_id"] != two["conversation_id"]

    # A private chat reaches the Router only when an admin named it.
    private = fn id, chat ->
      %{
        "update_id" => 9400 + id,
        "message" => %{
          "message_id" => id,
          "date" => 1_795_080_000,
          "chat" => %{"id" => chat, "type" => "private"},
          "from" => %{"id" => chat, "is_bot" => false},
          "text" => "private #{chat}"
        }
      }
    end

    {:ok, _} =
      CasRecord.update(Keys.ctl_im_connect(group, connect["connect_id"]), fn current ->
        Map.put(current, "allowed_chat_ids", [@chat, "-1002", "5001"])
      end)

    named = Map.put(connect, "allowed_chat_ids", [@chat, "-1002", "5001"])
    assert {:ok, :queued} = SalixIM.ProviderHTTP.handle_telegram_update(named, private.(1, 5001))
    settle_receive({:router_delivery, ^router_agent_id, payload, _opts})
    assert payload.content =~ "private 5001"

    {:ok, _} =
      CasRecord.update(
        Keys.ctl_im_connect(group, connect["connect_id"]),
        &Map.delete(&1, "allowed_chat_ids")
      )

    open = Map.delete(connect, "allowed_chat_ids")
    assert {:ok, :queued} = SalixIM.ProviderHTTP.handle_telegram_update(open, private.(2, 5002))
    refute_received {:router_delivery, ^router_agent_id, _, _}

    assert {:ok, %{"chat_type" => "p2p", "external" => true}} =
             SalixStore.PrivacyCftBindings.get(group, connect["connect_id"], "5002")

    {:ok, _} =
      CasRecord.update(
        Keys.ctl_im_connect(group, connect["connect_id"]),
        &Map.put(&1, "allowed_chat_ids", [@chat, "-1002"])
      )

    # 3. Bound Telegram Task topic unmentioned message -> routes into the bound Task, not intercepted.
    managed_connect = %{
      "provider" => "telegram",
      "tenant_id" => tenant,
      "group_id" => group,
      "connect_id" => "con_tg_managed_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      "managed_by" => "comma_product",
      "managed_peer_id" => "42001",
      "bot_token" => "123:managed",
      "bot_user_id" => "901",
      "bot_username" => "managed_bot",
      "status" => "connected",
      "created_at" => 1,
      "updated_at" => 1
    }

    {:ok, _} =
      CasRecord.create(Keys.ctl_im_connect(group, managed_connect["connect_id"]), managed_connect)

    task_id = SalixStore.Ids.new_conversation_id()

    assert {:ok, _} =
             SalixIM.TaskConversationInput.create_with_id(
               group,
               task_id,
               router_agent_id,
               worker_agent["agent_id"],
               %{
                 "title" => "Bound Topic Task",
                 "content" => "Initial task work",
                 "schedule" => %{"schedule_id" => nil, "command" => "Initial task work"},
                 "initial_message_attrs" => %{
                   "kind" => "message",
                   "actor_type" => "agent",
                   "agent_id" => router_agent_id,
                   "content" => "Initial task work"
                 }
               }
             )

    topic_id = "777"

    {:ok, _route} =
      CasRecord.create(
        Keys.ctl_im_telegram_topic_route(
          managed_connect["bot_user_id"],
          managed_connect["managed_peer_id"],
          topic_id
        ),
        %{
          "conversation_id" => task_id,
          "group_id" => group,
          "connect_id" => managed_connect["connect_id"],
          "chat_id" => managed_connect["managed_peer_id"],
          "message_thread_id" => topic_id
        }
      )

    topic_update = %{
      "update_id" => 9103,
      "message" => %{
        "message_id" => 102,
        "date" => 1_795_080_100,
        "text" => "Continue the bound task",
        "is_topic_message" => true,
        "message_thread_id" => 777,
        "chat" => %{"id" => 42_001, "type" => "private"},
        "from" => %{"id" => 42_001, "is_bot" => false, "first_name" => "Lin"}
      }
    }

    assert {:ok, :queued} =
             SalixIM.ProviderHTTP.handle_telegram_update(managed_connect, topic_update)

    refute_received {:router_delivery, ^router_agent_id, _, _}

    assert {:ok, task_messages} =
             SalixIM.Conversations.list_group_conversation_messages(group, task_id, limit: 32)

    assert Enum.map_join(
             task_messages,
             "\n",
             &SalixIM.ConversationMessage.text_content(&1["content"])
           ) =~ "Continue the bound task"
  end

  defp task_said(group, conversation_id) do
    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(group, conversation_id, limit: 32)

    for %{"actor_type" => "provider_user"} = message <- messages,
        do: SalixIM.ConversationMessage.text_content(message["content"])
  end

  defp answer(group, conversation_id, text) do
    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group, conversation_id)

    {:ok, %{"participants" => participants}} =
      SalixIM.Conversations.list_group_conversation_participants(group, conversation_id)

    # Every chat Participant of the Task would get the answer.
    assert [chat] = Enum.filter(participants, &(&1["actor_type"] == "provider"))
    worker = Enum.find(participants, &(&1["role_label"] == "worker"))

    message = %{
      "message_id" =>
        "msg_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
      "seq" => 9,
      "participant_id" => worker["participant_id"],
      "actor_type" => "agent",
      "agent_id" => worker["agent_id"],
      "content" => [%{"type" => "text", "text" => text}],
      "metadata" => %{},
      "created_at" => 1
    }

    before = length(BotApi.requests())

    assert {:ok, _receipt} =
             task
             |> SalixIM.ConversationMessage.delivery_record(message, chat, 1)
             |> Map.put("participant_actor_type", "provider")
             |> Map.put("participant_provider", "telegram")
             |> SalixIM.ConversationDelivery.deliver()

    BotApi.requests()
    |> Enum.drop(before)
    |> Enum.filter(fn {method, _params} -> method == "sendMessage" end)
    |> Enum.map(fn {_method, params} ->
      {to_string(params["chat_id"]),
       params["message_thread_id"] && to_string(params["message_thread_id"])}
    end)
  end

  test "an outside forum: each topic is answered in that topic, with what a message quotes", %{
    connect: connect,
    tenant: tenant,
    group: group
  } do
    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "name" => "Router",
        "role" => "router"
      })

    {:ok, _} =
      CasRecord.update(
        Keys.ctl_group(group),
        &Map.put(&1, "router_agent_id", router["agent_id"])
      )

    tell = fn id, text, attrs ->
      message = Map.merge(message(id, text: "@relay_bot " <> text), attrs)

      assert {:ok, :queued} =
               SalixIM.ProviderHTTP.handle_telegram_update(connect, %{
                 "update_id" => 9500 + id,
                 "message" => message
               })
    end

    topic = fn id -> %{"is_topic_message" => true, "message_thread_id" => id} end

    quoting = fn id, text ->
      %{
        "reply_to_message" => %{
          "message_id" => id,
          "text" => text,
          "from" => %{"id" => 43, "is_bot" => false, "first_name" => "Wei"}
        }
      }
    end

    # Two topics in turn, then the chat outside any topic.
    tell.(1, "first in 77", topic.(77))
    tell.(2, "first in 88", topic.(88))

    tell.(
      3,
      "is it still true?",
      Map.merge(
        topic.(77),
        quoting.(50, "order 20261 ships Monday " <> String.duplicate("x", 5_000) <> "END")
      )
    )

    tell.(4, "second in 88", topic.(88))

    # A reply in a chat without topics carries a thread id that is no topic.
    tell.(5, "outside topics", Map.merge(%{"message_thread_id" => 51}, quoting.(51, "earlier")))

    [t77, t88, general] =
      for place <- [@chat <> "/77", @chat <> "/88", @chat] do
        assert {:ok, %{"status" => "active", "external" => true, "chat_id" => @chat} = binding} =
                 SalixStore.PrivacyCftBindings.get(group, connect["connect_id"], place)

        binding["conversation_id"]
      end

    assert [first, follow_up] = task_said(group, t77)
    assert first =~ "first in 77"
    assert follow_up =~ "is it still true?"
    assert follow_up =~ "order 20261 ships Monday"
    refute follow_up =~ "END"

    assert ["@relay_bot first in 88", "@relay_bot second in 88"] = task_said(group, t88)
    assert [outside] = task_said(group, general)
    assert outside =~ "earlier"

    assert answer(group, t88, "for 88") == [{@chat, "88"}]
    assert answer(group, t77, "for 77") == [{@chat, "77"}]
    assert answer(group, general, "for all") == [{@chat, nil}]

    # One topic retired leaves the other as it is.
    {:ok, retired} =
      SalixStore.PrivacyCftBindings.get(group, connect["connect_id"], @chat <> "/77")

    assert :ok = SalixIM.PrivacyCftRouter.retire(retired)
    assert :none = SalixStore.PrivacyCftBindings.get(group, connect["connect_id"], @chat <> "/77")
    assert answer(group, t88, "still here") == [{@chat, "88"}]
  end

  test "trusted_internal_chat_ids marks a Telegram group internal for triage and PrivacyCftRouter",
       %{group: group, connect: connect, router: router_agent_id} do
    batch = %{id: "tgb_1", chat_id: @chat, router_agent_id: router_agent_id}
    assert GroupTriage.Telegram.external_chat?(batch, connect, [])

    trusted_connect = Map.put(connect, "trusted_internal_chat_ids", [@chat])
    refute GroupTriage.Telegram.external_chat?(batch, trusted_connect, [])

    metadata = %{
      "provider" => "telegram",
      "connect_id" => connect["connect_id"],
      "chat_id" => @chat,
      "chat_type" => "supergroup",
      "message_id" => "901",
      "from_user_id" => "43"
    }

    group_record = %{"group_id" => group, "project_kind" => "standard"}

    # Without trusted_internal_chat_ids, PrivacyCftRouter intercepts the external group.
    refute SalixIM.PrivacyCftRouter.take(group_record, metadata, "im_provider:tg:901",
             trusted_source_text: "hello"
           ) == :none

    {:ok, _} =
      SalixStore.CasRecord.update(
        SalixStore.Keys.ctl_im_connect(group, connect["connect_id"]),
        &Map.put(&1, "trusted_internal_chat_ids", [@chat])
      )

    # With trusted_internal_chat_ids, PrivacyCftRouter lets the group pass straight to the Router.
    assert :none =
             SalixIM.PrivacyCftRouter.take(group_record, metadata, "im_provider:tg:902",
               trusted_source_text: "trusted group hello"
             )
  end
end
