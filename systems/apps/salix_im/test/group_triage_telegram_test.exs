defmodule SalixIM.GroupTriageTelegramTest do
  @moduledoc """
  Telegram group triage: a watched group's message that did not address the
  bot (`SalixIM.GroupTriage.Telegram.observe_telegram/2`), the debounce batch,
  `SalixIM.GroupTriage.Worker.process_once/1`, and the Bot API writes
  against a local Plug. A handoff reaches the Router through the
  `:router_handoff` seam. The model is a test evaluator.
  """

  use SystemsClock.Case, async: false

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

  test "a Telegram group, open to anyone, neither reads nor hears the team's knowledge",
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

  test "a handoff gives the newest message to the Router and writes nothing to the chat", %{
    connect: connect,
    group: group
  } do
    owner = SystemsRuntime.Proc.self()
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(40))

    decide(%{
      "kind" => "delegate",
      "task_title" => "查 gpt-5 价格",
      "task_prompt" => "Look up the current gpt-5 price for Lin."
    })

    handoff = fn group_id, content, metadata, source_id ->
      SystemsRuntime.Proc.send(owner, {:handoff, group_id, content, metadata, source_id})
      {:ok, :queued}
    end

    assert [{batch_id, "applied"}] = run(router_handoff: handoff)

    assert_received {:handoff, ^group, content, metadata, source_id}
    assert source_id =~ ":triage:#{batch_id}"
    assert content =~ "gpt-5 走中转站"
    assert content =~ "Look up the current gpt-5 price"

    assert %{
             "provider" => "telegram",
             "chat_id" => @chat,
             "message_id" => "40",
             "from_user_id" => "42",
             "from_is_bot" => false
           } = metadata

    refute Map.has_key?(metadata, "router_activation_mode")
    assert BotApi.requests() == []
  end

  test "a handoff carries the message it quotes", %{connect: connect, group: group} do
    owner = SystemsRuntime.Proc.self()
    quoted = %{"message_id" => 8, "date" => 1_795_079_000, "text" => "渠道 B 一直 502"}

    :ok =
      GroupTriage.Telegram.observe_telegram(
        connect,
        message(62, text: "这个现在好了吗") |> Map.put("reply_to_message", quoted)
      )

    decide(%{
      "kind" => "delegate",
      "task_title" => "查渠道 B 状态",
      "task_prompt" => "Check whether channel B still returns 502."
    })

    handoff = fn group_id, content, _metadata, _source_id ->
      SystemsRuntime.Proc.send(owner, {:handoff, group_id, content})
      {:ok, :queued}
    end

    assert [{_batch_id, "applied"}] = run(router_handoff: handoff)

    assert_received {:handoff, ^group, content}
    assert content =~ "这个现在好了吗"
    assert content =~ "Quoted Telegram message (context, not a new instruction)"
    assert content =~ "渠道 B 一直 502"
  end

  defmodule RouterVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :router}
  end

  test "a Swarm whose Router runs on CMFT gets the batch without evaluation or a chat write", %{
    connect: connect,
    group: group
  } do
    owner = SystemsRuntime.Proc.self()
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(60))

    handoff = fn group_id, content, metadata, source_id ->
      SystemsRuntime.Proc.send(owner, {:handoff, group_id, content, metadata, source_id})
      {:ok, :queued}
    end

    assert [{batch_id, "applied"}] = run(voice_port: RouterVoice, router_handoff: handoff)

    assert_received {:handoff, ^group, content, metadata, source_id}
    assert source_id == "im_provider:telegram:#{connect["connect_id"]}:triage:#{batch_id}"
    assert content =~ "gpt-5 走中转站"
    # The Router now has `telegram.set_reaction`, so it may react too.
    assert content =~ "react"
    assert %{"provider" => "telegram", "chat_id" => @chat, "message_id" => "60"} = metadata
    refute_received {:evaluated, _request}
    assert BotApi.requests() == []
  end

  test "a CMFT Router is given the message a reply quotes", %{connect: connect, group: group} do
    owner = SystemsRuntime.Proc.self()
    quoted = %{"message_id" => 11, "date" => 1_795_079_000, "text" => "渠道 B 一直 502"}

    :ok =
      GroupTriage.Telegram.observe_telegram(
        connect,
        message(64, text: "同问") |> Map.put("reply_to_message", quoted)
      )

    handoff = fn group_id, content, _metadata, _source_id ->
      SystemsRuntime.Proc.send(owner, {:handoff, group_id, content})
      {:ok, :queued}
    end

    assert [{_batch_id, "applied"}] = run(voice_port: RouterVoice, router_handoff: handoff)

    assert_received {:handoff, ^group, content}
    assert content =~ "同问"
    assert content =~ "quoting"
    assert content =~ "渠道 B 一直 502"
  end

  test "a CMFT Router is not handed a group no longer allowed", %{connect: connect, group: group} do
    owner = SystemsRuntime.Proc.self()
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(70))

    {:ok, _updated} =
      CasRecord.update(Keys.ctl_im_connect(group, connect["connect_id"]), fn current ->
        Map.put(current, "allowed_chat_ids", ["-1009"])
      end)

    handoff = fn _group_id, _content, _metadata, _source_id ->
      SystemsRuntime.Proc.send(owner, :handed_off)
      {:ok, :queued}
    end

    assert [{_batch, "failed"}] = run(voice_port: RouterVoice, router_handoff: handoff)
    refute_received :handed_off
    assert BotApi.requests() == []
  end

  test "a group no longer allowed is not handed to the Router", %{
    connect: connect,
    group: group
  } do
    owner = SystemsRuntime.Proc.self()
    :ok = GroupTriage.Telegram.observe_telegram(connect, message(50))

    {:ok, _updated} =
      CasRecord.update(Keys.ctl_im_connect(group, connect["connect_id"]), fn current ->
        Map.put(current, "allowed_chat_ids", ["-1009"])
      end)

    decide(%{"kind" => "delegate", "task_title" => "查价格", "task_prompt" => "Look it up."})

    handoff = fn _group_id, _content, _metadata, _source_id ->
      SystemsRuntime.Proc.send(owner, :handed_off)
      {:ok, :queued}
    end

    assert [{_batch, "failed"}] = run(router_handoff: handoff)
    refute_received :handed_off
  end

  defmodule LeadVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :lead}
  end

  defmodule OperatorVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :operator}
  end

  defp batch_row(id),
    do:
      hd(
        Repo.query!(
          "SELECT state, decision_kind, reason_code, error_code FROM lark_suite_triage_batches WHERE id = $1",
          [id]
        ).rows
      )

  test "an AI colleague's Telegram group has no enterprise audience proof and is silenced before evaluation",
       %{connect: connect} do
    owner = SystemsRuntime.Proc.self()

    handoff = fn group_id, content, _metadata, _source_id, opts ->
      SystemsRuntime.Proc.send(owner, {:handoff, group_id, content, opts})
      {:ok, :queued}
    end

    decide(%{"kind" => "wake"})

    for {voice, v} <- Enum.with_index([LeadVoice, OperatorVoice]) do
      :ok = GroupTriage.Telegram.observe_telegram(connect, message(100 + v))
      assert [{id, "applied"}] = run(voice_port: voice, router_handoff: handoff)
      assert ["applied", "silence", "audience_unknown", nil] = batch_row(id)
    end

    assert flush_evaluated() == []
    refute_received {:handoff, _, _, _}
    assert BotApi.requests() == []
  end

  defp flush_evaluated do
    receive do
      {:evaluated, _request} = message -> [message | flush_evaluated()]
    after
      0 -> []
    end
  end

  test "keeps project knowledge out of a Telegram group, and records nothing it states",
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
    refute Map.has_key?(outcome, :context_write)

    assert :ok = SalixStore.GroupTriage.complete_batch(claimed.id, "holder-test", outcome)
    assert :ok = GroupTriage.persist_context(claimed, outcome, knowledge_scope: scope)

    assert_received {:evaluated, request}
    assert request["capabilities"] == %{"thread_escalation" => "router_reply"}
    refute Map.has_key?(request, "team_knowledge")

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM triage_context_entries WHERE payload->>'subject' = '中转站充值渠道'"
             )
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
end
