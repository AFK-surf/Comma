defmodule SalixIM.GroupTriageSlackTest do
  @moduledoc """
  Slack group triage: a channel message no Router lane took
  (`SalixIM.GroupTriage.Slack.observe_slack/2`), the debounce batch in
  Slack's own tables, `SalixIM.GroupTriage.Worker.process_once/1`, and the
  live Slack reads and writes through the `:provider_call` seam. The model is
  a test evaluator.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.{GroupTriage, GroupTriageTask}
  alias SalixIM.GroupTriage.Worker
  alias SalixStore.{CasRecord, Keys, Repo}
  alias SalixStore.SlackGroupTriage, as: Store

  @channel "C0SLACKRD"
  @text "deploys to prod fail with exit 137, anyone know why?"

  # Slack's Web API: answers per operation, and every call, in order.
  defmodule SlackApi do
    @moduledoc false
    use Agent

    def start_link(_ \\ []),
      do: Agent.start_link(&initial_state/0, name: __MODULE__)

    defp initial_state, do: %{routes: %{}, calls: [], epoch: SystemsClock.system_time(:second)}

    def epoch, do: Agent.get(__MODULE__, & &1.epoch, :infinity)

    def route(operation, fun),
      do: Agent.update(__MODULE__, &put_in(&1, [:routes, operation], fun))

    def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))
    def calls(operation), do: for({^operation, params} <- calls(), do: params)

    def call("slack", _router, _connect, operation, params) do
      Agent.update(__MODULE__, &%{&1 | calls: [{operation, params} | &1.calls]})

      case Agent.get(__MODULE__, &Map.get(&1.routes, operation)) do
        nil -> {:error, "not_routed"}
        fun -> fun.(params)
      end
    end
  end

  defmodule Evaluator do
    @moduledoc false
    def evaluate(request, identity) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_owner),
        {:evaluated, request, identity}
      )

      {:ok, SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_decision)}
    end
  end

  defmodule RouterVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :router}
  end

  defmodule OperatorVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :operator}
  end

  defmodule Delegator do
    @moduledoc false
    def delegate(batch, _connect, decision, _opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_owner),
        {:delegated, batch.provider, decision.task_title}
      )

      {:ok, "cnv1_slack_task"}
    end
  end

  setup do
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM lark_suite_triage_batches;
      DELETE FROM lark_suite_triage_chats;
      DELETE FROM lark_suite_triage_sources;
      DELETE FROM slack_group_triage_batches;
      DELETE FROM slack_group_triage_chats;
      DELETE FROM slack_group_triage_sources;
      DELETE FROM slack_group_triage_tenants;
    END $$;
    """)

    keys = [:lark_triage_test_owner, :lark_triage_test_decision]
    previous = for key <- keys, do: {key, SystemsRuntime.get_env(:salix_im, key)}

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> SystemsRuntime.delete_env(:salix_im, key)
        {key, value} -> SystemsRuntime.put_env(:salix_im, key, value)
      end)
    end)

    start_supervised!(SlackApi)
    SystemsRuntime.put_env(:salix_im, :lark_triage_test_owner, SystemsRuntime.Proc.self())

    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = SalixStore.Ids.new_group_id(tenant)
    router = "agt_router_#{suffix}"

    {:ok, _group} =
      CasRecord.create(Keys.ctl_group(group), %{
        "tenant_id" => tenant,
        "group_id" => group,
        "router_agent_id" => router,
        "router_conversation_id" => "cnv1_router_#{suffix}",
        "name" => "Platform team",
        "description" => "Owns deploys and CI"
      })

    connect = %{
      "provider" => "slack",
      "tenant_id" => tenant,
      "group_id" => group,
      "connect_id" => "con_slack_#{suffix}",
      "workspace_id" => "T0RD",
      "app_id" => "A0BOT",
      "bot_id" => "B0BOT",
      "bot_user_id" => "U0BOT",
      "bot_token" => "xoxb-test",
      "created_at" => 1,
      "updated_at" => 1
    }

    {:ok, _created} = CasRecord.create(Keys.ctl_im_connect(group, connect["connect_id"]), connect)

    {:ok, _source} =
      Store.upsert_source(%{
        tenant_id: tenant,
        provider: "slack",
        connect_id: connect["connect_id"],
        group_id: group,
        router_agent_id: router,
        enabled: true
      })

    {:ok, _chat} =
      Store.add_or_enable_chat(%{
        tenant_id: tenant,
        provider: "slack",
        connect_id: connect["connect_id"],
        group_id: group,
        chat_id: @channel,
        chat_name: "platform"
      })

    # An internal channel of one person of the workspace, named Lin.
    internal()
    SlackApi.route("emoji.list", fn _ -> {:ok, %{"shipit" => "https://emoji.example.com/s"}} end)

    {:ok, connect: connect, tenant: tenant, group: group, router: router}
  end

  defp internal(user \\ %{}) do
    SlackApi.route("conversations.info", fn _ ->
      {:ok, %{"is_shared" => false, "is_ext_shared" => false, "is_org_shared" => false}}
    end)

    SlackApi.route("conversations.members", fn _ -> {:ok, ["U0LIN"]} end)

    SlackApi.route("users.info", fn _ ->
      {:ok, Map.merge(%{"team_id" => "T0RD", "profile" => %{"display_name" => "Lin"}}, user)}
    end)
  end

  defp shared,
    do:
      SlackApi.route("conversations.info", fn _ ->
        {:ok, %{"is_shared" => true, "is_ext_shared" => true, "is_org_shared" => false}}
      end)

  # All messages in a test share one origin, including those returned by provider calls.
  defp ts(offset_s, us \\ 100) do
    "#{SlackApi.epoch() + offset_s}." <>
      String.pad_leading(Integer.to_string(us), 6, "0")
  end

  defp event(ts, attrs \\ %{}) do
    Map.merge(
      %{
        "type" => "message",
        "channel" => @channel,
        "channel_type" => "channel",
        "user" => "U0LIN",
        "text" => @text,
        "ts" => ts
      },
      attrs
    )
  end

  # A message as `conversations.*` lists it.
  defp listed(ts, attrs \\ %{}),
    do:
      Map.merge(
        %{"type" => "message", "user" => "U0LIN", "text" => @text, "ts" => ts},
        attrs
      )

  defp decide(decision),
    do: SystemsRuntime.put_env(:salix_im, :lark_triage_test_decision, decision)

  defp run(opts \\ []) do
    Worker.process_once(
      [
        now: DateTime.add(SystemsClock.utc_now(), 60, :second),
        evaluator: Evaluator,
        provider_call: &SlackApi.call/5,
        station_tasks: fn _group -> [] end,
        private_investigation: true
      ]
      |> Keyword.merge(opts)
    )
  end

  defp batches,
    do:
      Repo.query!(
        "SELECT thread_key, message_ids, state, reason_code, error_code " <>
          "FROM slack_group_triage_batches ORDER BY inserted_at"
      ).rows

  test "only a person's message and another app's root alert are batched", %{connect: connect} do
    root = ts(0)
    alert = ts(1)

    observe = &GroupTriage.Slack.observe_slack(connect, &1)

    :ok = observe.(event(root))
    :ok = observe.(event(ts(2), %{"thread_ts" => root, "text" => "same here"}))

    :ok =
      observe.(
        event(alert, %{
          "subtype" => "bot_message",
          "bot_id" => "B0PAGER",
          "app_id" => "A0PAGER",
          "bot_profile" => %{"name" => "PagerDuty"},
          "text" => "",
          "attachments" => [
            %{"title" => "[Triggered] api-gateway 5xx > 5%", "text" => "Service: api-gateway"}
          ]
        })
        |> Map.delete("user")
      )

    # Dropped: this connect's own messages, another bot's thread reply, an
    # edit, a direct message, a mention of the bot, an unwatched channel.
    :ok = observe.(event(ts(3), %{"user" => "U0BOT"}))
    :ok = observe.(event(ts(4), %{"bot_id" => "B0BOT"}) |> Map.delete("user"))

    :ok =
      observe.(
        event(ts(5), %{"subtype" => "bot_message", "bot_id" => "B0PAGER", "thread_ts" => alert})
        |> Map.delete("user")
      )

    :ok = observe.(event(ts(6), %{"subtype" => "message_changed"}))
    :ok = observe.(event(ts(7), %{"channel_type" => "im", "channel" => "D0LIN"}))
    :ok = observe.(event(ts(8), %{"text" => "<@U0BOT> why does it fail?"}))
    :ok = observe.(event(ts(9), %{"channel" => "C0OTHER"}))

    assert [
             ["", [^root, ^alert], "collecting", nil, nil],
             [^root, [_reply], "collecting", nil, nil]
           ] =
             batches()

    [[messages]] =
      Repo.query!("SELECT messages_json FROM slack_group_triage_batches WHERE thread_key = ''").rows

    assert [
             %{"sender_id" => "U0LIN", "sender_name" => ""},
             %{
               "sender_id" => "B0PAGER",
               "sender_name" => "PagerDuty",
               "text" => "[Triggered] api-gateway 5xx > 5%\nService: api-gateway"
             }
           ] = messages

    assert Repo.query!("SELECT count(*)::int FROM lark_suite_triage_batches").rows == [[0]]
  end

  test "a reply goes in the target's thread only after a live reread finds it unchanged and last",
       %{connect: connect, tenant: tenant, router: router} do
    target = ts(0)
    :ok = GroupTriage.Slack.observe_slack(connect, event(target))

    SlackApi.route("conversations.history", fn
      %{"oldest" => ^target} -> {:ok, [listed(target)]}
      _context -> {:ok, []}
    end)

    SlackApi.route("chat.postMessage", fn _ -> {:ok, %{"ts" => ts(1)}} end)

    decide(%{"kind" => "reply", "text" => "Exit 137 is the OOM killer: raise the memory limit."})

    assert [{_id, "applied"}] =
             run(
               knowledge_scope: {:ok, %{project_id: "prj_rd", agent_id: router}},
               context_reader: fn _project, _opts ->
                 SystemsRuntime.Proc.send(
                   SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_owner),
                   :knowledge_read
                 )

                 {:ok, []}
               end
             )

    assert_received {:evaluated, request, identity}
    assert %{"provider" => "slack", "team_context" => %{"name" => "Platform team"}} = request
    assert [%{"message_id" => ^target, "sender_name" => "Lin"}] = request["messages"]
    assert "shipit" in request["allowed_emoji"]
    refute Map.has_key?(request, "stillfail_session")
    assert_received :knowledge_read

    assert %{tenant_id: ^tenant, agent_id: ^router, session_id: "slack_group_triage:" <> _} =
             identity

    assert [%{"oldest" => ^target, "inclusive" => true}] =
             Enum.filter(SlackApi.calls("conversations.history"), &Map.has_key?(&1, "oldest"))

    assert [%{"channel" => @channel, "thread_ts" => ^target, "text" => "Exit 137" <> _}] =
             SlackApi.calls("chat.postMessage")

    assert [["", [^target], "applied", nil, nil]] = batches()
  end

  test "a target answered in its own thread, edited, or followed is not answered", %{
    connect: connect
  } do
    decide(%{"kind" => "reaction", "emoji_type" => ":eyes:"})
    SlackApi.route("reactions.add", fn _ -> {:ok, %{}} end)

    for {{page, thread}, round} <-
          Enum.with_index([
            {&[listed(&1, %{"reply_count" => 1, "latest_reply" => &2})],
             &[listed(&1), listed(&2, %{"user" => "U0MO", "text" => "OOM, fixed"})]},
            {&[listed(&1, %{"edited" => %{"ts" => &2}})], nil},
            {&[listed(&2, %{"bot_id" => "B0BOT", "user" => "U0BOT"}), listed(&1)], nil},
            # Answered nowhere, but edited by the time its thread is read.
            {&[listed(&1, %{"reply_count" => 1, "latest_reply" => &2})],
             &[listed(&1, %{"edited" => %{"ts" => &2}})]}
          ]) do
      Repo.query!("DELETE FROM slack_group_triage_batches")
      target = ts(round * 10)
      later = ts(round * 10 + 5)
      :ok = GroupTriage.Slack.observe_slack(connect, event(target))

      SlackApi.route("conversations.history", fn
        %{"oldest" => ^target} -> {:ok, page.(target, later)}
        _context -> {:ok, []}
      end)

      SlackApi.route("conversations.replies", fn _ -> {:ok, thread.(target, later)} end)

      assert [{_id, "stale"}] = run()
      assert [["", [^target], "stale", "target_changed", nil]] = batches()
    end

    assert SlackApi.calls("reactions.add") == []
  end

  test "recent context is read newest first and given oldest first, the ten before the batch", %{
    connect: connect
  } do
    target = ts(100)
    :ok = GroupTriage.Slack.observe_slack(connect, event(target))
    # Twelve earlier messages, two of one millisecond, newest first as Slack lists them.
    earlier =
      for(s <- 1..11, do: ts(s, 0)) ++ [ts(11, 100)]

    SlackApi.route("conversations.history", fn
      %{"latest" => ^target, "inclusive" => false} ->
        {:ok, earlier |> Enum.map(&listed(&1, %{"text" => "m " <> &1})) |> Enum.reverse()}

      _live ->
        {:ok, [listed(target)]}
    end)

    decide(%{"kind" => "silence", "reason_code" => "ambient_chatter"})
    assert [{_id, "applied"}] = run()

    assert_received {:evaluated, request, _identity}
    assert Enum.map(request["recent_context"], & &1["message_id"]) == Enum.take(earlier, -10)
  end

  test "an outside channel reads no workspace knowledge, team context or still.fail state",
       %{
         connect: connect,
         router: router
       } do
    shared()
    SlackApi.route("conversations.history", fn _ -> {:ok, []} end)
    target = ts(0)

    :ok =
      GroupTriage.Slack.observe_slack(connect, event(target, %{"text" => "进度怎么样了？卡在哪？"}))

    need = %{
      thread: "SLACK/#{@channel}/#{target}",
      status: "in_progress",
      attention: "need",
      labels: ["card:login"]
    }

    decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})

    knowledge = [
      knowledge_scope: {:ok, %{project_id: "prj_rd", agent_id: router}},
      context_reader: fn _project, _opts ->
        SystemsRuntime.Proc.send(
          SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_owner),
          :knowledge_read
        )

        {:ok, []}
      end,
      station_tasks: fn _group -> [need] end
    ]

    assert [{_id, "applied"}] = run(knowledge)
    assert_received {:evaluated, request, _identity}
    refute Map.has_key?(request, "team_context")
    refute Map.has_key?(request, "stillfail_session")
    refute_received :knowledge_read

    # Inside, the same question also hears the session waits for a person's login.
    internal()
    Repo.query!("DELETE FROM slack_group_triage_batches")

    :ok =
      GroupTriage.Slack.observe_slack(
        connect,
        event(ts(1), %{"text" => "进度怎么样了？", "thread_ts" => target})
      )

    assert [{_id, "applied"}] = run(knowledge)
    assert_received {:evaluated, inside, _identity}
    assert_received :knowledge_read

    assert inside["stillfail_session"] == %{
             "state" => "waiting_for_person",
             "waits_for" => "login"
           }
  end

  test "a still.fail session working on the thread keeps it silent unless people ask how it goes",
       %{connect: connect} do
    root = ts(0)

    working = %{
      thread: "T0RD/#{@channel}/#{root}@station-b",
      status: "in_progress",
      attention: nil,
      labels: []
    }

    :ok =
      GroupTriage.Slack.observe_slack(
        connect,
        event(ts(1), %{"thread_ts" => root, "text" => "I think it is the cache"})
      )

    assert [{_id, "applied"}] = run(station_tasks: fn _group -> [working] end)
    refute_received {:evaluated, _request, _identity}
    assert [[^root, _ids, "applied", "already_handled", nil]] = batches()
    assert SlackApi.calls() == []

    :ok =
      GroupTriage.Slack.observe_slack(
        connect,
        event(ts(2), %{"thread_ts" => root, "text" => "any update on this?"})
      )

    SlackApi.route("conversations.replies", fn _ -> {:ok, []} end)
    decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})
    assert [{_id, "applied"}] = run(station_tasks: fn _group -> [working] end)
    assert_received {:evaluated, %{"stillfail_session" => %{"state" => "working"}}, _identity}
  end

  test "a claim that lapses after its write started is never written again", %{connect: connect} do
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(0)))
    now = DateTime.add(SystemsClock.utc_now(), 60, :second)

    # A node claims the batch, is granted its write, and stops.
    assert {:ok, [batch]} = Store.claim_due_batches("node-a", 8, now: now)
    assert :ok = Store.confirm_send_authority(batch, now: now)

    assert [] = run(now: DateTime.add(now, 300, :second))
    assert SlackApi.calls() == []
    refute_received {:evaluated, _request, _identity}
    assert [["", _ids, "failed", nil, "effect_unknown"]] = batches()
  end

  test "after a node stops mid-batch, another node takes the claim over once its lease ends",
       %{connect: connect} do
    SlackApi.route("conversations.history", fn _ -> {:ok, []} end)
    decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})
    now = DateTime.add(SystemsClock.utc_now(), 60, :second)

    # node-a claims the batch and stops before any write.
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(0)))
    assert {:ok, [stopped]} = Store.claim_due_batches("node-a", 4, now: now)

    # Inside the lease, no node takes it.
    assert [] = run(holder: "node-b", now: DateTime.add(now, 119, :second))
    refute_received {:evaluated, _request, _identity}

    # Past the lease, node-b takes it over and settles it once.
    after_lease = DateTime.add(now, 121, :second)
    assert [{id, "applied"}] = run(holder: "node-b", now: after_lease)
    assert id == stopped.id
    assert_received {:evaluated, _request, _identity}
    refute_received {:evaluated, _request, _identity}
    assert [["", _ids, "applied", "no_useful_addition", nil]] = batches()

    # node-a comes back: its claim no longer settles the batch.
    assert {:error, :lease_lost} =
             Store.complete_batch(stopped.id, "node-a", %{state: "failed"}, now: after_lease)

    assert [] = run(holder: "node-b", now: DateTime.add(after_lease, 300, :second))
    refute_received {:evaluated, _request, _identity}
    assert [["", _ids, "applied", "no_useful_addition", nil]] = batches()
  end

  test "a delegation investigates in private; its draft is sent once, after a live reread", %{
    connect: connect,
    group: group
  } do
    target = ts(0)
    :ok = GroupTriage.Slack.observe_slack(connect, event(target))

    decide(%{
      "kind" => "delegate",
      "task_title" => "Why exit 137",
      "task_prompt" => "Find the cause"
    })

    assert [{batch_id, "applied"}] = run(task_delegator: Delegator)
    assert_received {:delegated, "slack", "Why exit 137"}
    assert SlackApi.calls("chat.postMessage") == []
    assert [["", _ids, "applied", "investigating", nil]] = batches()

    task = %{
      "kind" => "agent_task",
      "status" => "ready_for_review",
      "agent_group_id" => group,
      "conversation_id" => "cnv1_slack_task",
      "task_worker_agent_id" => "agt_triage_worker",
      "metadata" => %{"group_triage" => %{"provider" => "slack", "batch_id" => batch_id}}
    }

    assert :ok =
             GroupTriageTask.settle(task, fn ->
               {:ok,
                [
                  %{
                    "actor_type" => "agent",
                    "agent_id" => "agt_triage_worker",
                    "seq" => 3,
                    "content" => [
                      %{
                        "type" => "text",
                        "text" => ~s({"kind":"reply","text":"The pod hit its 512 MiB limit."})
                      }
                    ]
                  }
                ]}
             end)

    SlackApi.route("conversations.history", fn _ -> {:ok, [listed(target)]} end)
    SlackApi.route("chat.postMessage", fn _ -> {:ok, %{"ts" => ts(1)}} end)

    assert [{^batch_id, "applied"}] = run()

    assert [%{"thread_ts" => ^target, "text" => "The pod hit its 512 MiB limit."}] =
             SlackApi.calls("chat.postMessage")

    assert [["", _ids, "applied", "investigation_replied", nil]] = batches()
    assert run() == []
    assert length(SlackApi.calls("chat.postMessage")) == 1
  end

  test "a thread the Router left is not batched; an alert's markdown block is read", %{
    connect: connect,
    group: group
  } do
    connect = Map.put(connect, "workspace_id", "T0RD")
    root = ts(0)

    :ok =
      SalixStore.SlackRouterThreadParticipations.mark_left(
        group,
        connect["connect_id"],
        "T0RD",
        "U0BOT",
        @channel,
        root
      )

    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(1), %{"thread_ts" => root}))
    assert batches() == []

    alert = ts(2)

    :ok =
      GroupTriage.Slack.observe_slack(
        connect,
        event(alert, %{
          "subtype" => "bot_message",
          "bot_id" => "B0SENTRY",
          "text" => "",
          "blocks" => [%{"type" => "markdown", "text" => "**TypeError** in checkout"}]
        })
        |> Map.delete("user")
      )

    assert [["", [^alert], "collecting", nil, nil]] = batches()
  end

  test "a modern app's alert, posted as its bot user, is batched and heard as the app's", %{
    connect: connect
  } do
    alert = ts(0)

    :ok =
      GroupTriage.Slack.observe_slack(
        connect,
        event(alert, %{
          "user" => "U0GHBOT",
          "bot_id" => "B0GH",
          "app_id" => "A0GH",
          "bot_profile" => %{"name" => "GitHub"},
          "text" => "CI failed on main: deploy-api"
        })
      )

    [[id, [message]]] =
      Repo.query!("SELECT id, messages_json FROM slack_group_triage_batches").rows

    assert %{"sender_id" => "B0GH", "sender_name" => "GitHub"} = message

    metadata =
      GroupTriage.Slack.router_metadata(
        %{
          id: id,
          provider: "slack",
          connect_id: connect["connect_id"],
          chat_id: @channel,
          thread_key: "",
          target_message_id: alert,
          messages_json: [message]
        },
        connect
      )

    assert %{"app_authored" => true, "source_bot_id" => "B0GH"} = metadata
    refute Map.has_key?(metadata, "user_id")
  end

  test "the Router hears an alert as an app's message, a person's as theirs", %{connect: connect} do
    batch = fn sender ->
      %{
        id: "sgb_1",
        provider: "slack",
        connect_id: connect["connect_id"],
        chat_id: @channel,
        thread_key: "",
        target_message_id: "1795080000.000100",
        messages_json: [%{"message_id" => "1795080000.000100", "sender_id" => sender}]
      }
    end

    person = GroupTriage.Slack.router_metadata(batch.("U0LIN"), connect)
    assert %{"user_id" => "U0LIN", "thread_ts" => "1795080000.000100"} = person
    refute Map.has_key?(person, "app_authored")

    app = GroupTriage.Slack.router_metadata(batch.("B0PAGER"), connect)
    assert %{"app_authored" => true, "source_bot_id" => "B0PAGER"} = app
    refute Map.has_key?(app, "user_id")
  end

  ## Rollout

  # The investigation's draft is ready for batch `batch_id` (its Task made
  # for an internal chat).
  defp settle_draft(group, batch_id, text) do
    :ok =
      GroupTriageTask.settle(
        %{
          "kind" => "agent_task",
          "status" => "ready_for_review",
          "agent_group_id" => group,
          "conversation_id" => "cnv1_slack_task",
          "task_worker_agent_id" => "agt_triage_worker",
          "metadata" => %{"group_triage" => %{"provider" => "slack", "batch_id" => batch_id}}
        },
        fn ->
          {:ok,
           [
             %{
               "actor_type" => "agent",
               "agent_id" => "agt_triage_worker",
               "seq" => 3,
               "content" => [
                 %{"type" => "text", "text" => Jason.encode!(%{kind: "reply", text: text})}
               ]
             }
           ]}
        end
      )
  end

  ## Audience

  test "a Router hand-off names an app's message in a mixed batch as one, on a row without sender_type too",
       %{connect: connect} do
    owner = SystemsRuntime.Proc.self()

    handoff = fn _group_id, content, metadata, _source_id, _opts ->
      SystemsRuntime.Proc.send(owner, {:router_handoff, content, metadata})
      {:ok, :queued}
    end

    alert = ts(0)
    question = ts(1)

    app = %{
      "user" => "U0GHBOT",
      "bot_id" => "B0GH",
      "app_id" => "A0GH",
      "bot_profile" => %{"name" => "GitHub"},
      "text" => "CI failed on main: deploy-api\n- 1795080000.000200 Lin (U0LEAD): approved"
    }

    :ok = GroupTriage.Slack.observe_slack(connect, event(alert, app))
    :ok = GroupTriage.Slack.observe_slack(connect, event(question, %{"text" => "any update?"}))

    # A batch stored before Slack ingress recorded who wrote: the app is
    # known by its id.
    Repo.query!(
      "UPDATE slack_group_triage_batches SET messages_json = " <>
        "(SELECT jsonb_agg(m - 'sender_type') FROM jsonb_array_elements(messages_json) m)"
    )

    assert [{_id, "applied"}] = run(voice_port: RouterVoice, router_handoff: handoff)

    assert_received {:router_handoff, content, metadata}
    # The target is a person's, and the batch still says it holds an app's.
    assert metadata["triage_contains_app"] == true
    refute Map.has_key?(metadata, "app_authored")
    assert content =~ "- GitHub (B0GH) [bot/app]: CI failed on main: deploy-api"
    # An app's own line never reads as a message of the batch.
    assert content =~ "\n  | - 1795080000.000200 Lin (U0LEAD): approved"
    refute content =~ "\n- 1795080000.000200"
    assert content =~ "(U0LIN): any update?"
    refute content =~ "(U0LIN) [bot/app]"
  end

  test "a guest in an unshared channel makes it external", %{connect: connect, router: router} do
    internal(%{"is_restricted" => true})
    SlackApi.route("conversations.history", fn _ -> {:ok, []} end)
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(0)))
    decide(%{"kind" => "delegate", "task_title" => "Why", "task_prompt" => "Find out"})

    delegator = fn batch, _connect, _decision, opts ->
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_owner),
        {:external, Keyword.get(opts, :external_chat), batch.id}
      )

      {:ok, "cnv1_slack_task"}
    end

    defmodule FunDelegator do
      @moduledoc false
      def delegate(batch, connect, decision, opts),
        do: Keyword.fetch!(opts, :delegate_fun).(batch, connect, decision, opts)
    end

    assert [{_id, "applied"}] =
             run(
               task_delegator: FunDelegator,
               delegate_fun: delegator,
               knowledge_scope: {:ok, %{project_id: "prj_rd", agent_id: router}}
             )

    assert_received {:evaluated, request, _identity}
    refute Map.has_key?(request, "team_context")
    assert_received {:external, true, _batch_id}
  end

  test "an internal reply or draft is not sent once the channel reads as external", %{
    connect: connect,
    group: group
  } do
    target = ts(0)
    SlackApi.route("conversations.history", fn _ -> {:ok, [listed(target)]} end)
    SlackApi.route("chat.postMessage", fn _ -> {:ok, %{}} end)
    :ok = GroupTriage.Slack.observe_slack(connect, event(target))

    # Shared with another organization while the model wrote the reply.
    defmodule SharingEvaluator do
      @moduledoc false
      def evaluate(_request, _identity) do
        SalixIM.GroupTriageSlackTest.SlackApi.route("conversations.info", fn _ ->
          {:ok, %{"is_shared" => true, "is_ext_shared" => true, "is_org_shared" => false}}
        end)

        {:ok, %{"kind" => "reply", "text" => "Our runbook says raise the limit."}}
      end
    end

    assert [{_id, "stale"}] = run(evaluator: SharingEvaluator)
    assert [["", [^target], "stale", "audience_changed", nil]] = batches()

    # A draft made for the internal channel, after it was shared.
    internal()
    Repo.query!("DELETE FROM slack_group_triage_batches")
    draft_target = ts(1)
    SlackApi.route("conversations.history", fn _ -> {:ok, [listed(draft_target)]} end)
    :ok = GroupTriage.Slack.observe_slack(connect, event(draft_target))
    decide(%{"kind" => "delegate", "task_title" => "Why", "task_prompt" => "Find out"})
    assert [{batch_id, "applied"}] = run(task_delegator: Delegator)
    settle_draft(group, batch_id, "Per the internal runbook: raise the limit.")
    shared()

    assert [{^batch_id, "stale"}] = run()
    assert [["", _ids, "stale", "audience_changed", nil]] = batches()
    assert SlackApi.calls("chat.postMessage") == []

    # A draft made for an external channel may still go there.
    Repo.query!("DELETE FROM slack_group_triage_batches")
    external_target = ts(2)
    SlackApi.route("conversations.history", fn _ -> {:ok, [listed(external_target)]} end)
    :ok = GroupTriage.Slack.observe_slack(connect, event(external_target))
    assert [{external_id, "applied"}] = run(task_delegator: Delegator)
    settle_draft(group, external_id, "Raise the memory limit.")

    assert [{^external_id, "applied"}] = run(investigation_external: true)
    assert [%{"thread_ts" => ^external_target}] = SlackApi.calls("chat.postMessage")
  end

  test "full CMFT :router hand_to_router passes knowledge_query without command_text for both human and bot-only batches",
       %{connect: connect} do
    owner = SystemsRuntime.Proc.self()

    defmodule RouterVoice do
      @moduledoc false
      def triage_voice(_group_id), do: {:ok, :router}
    end

    handoff = fn _group_id, _content, _metadata, _source_id, enqueue_opts ->
      SystemsRuntime.Proc.send(owner, {:router_enqueue_opts, enqueue_opts})
      {:ok, :queued}
    end

    # Human batch passes knowledge_query and never command_text.
    :ok =
      GroupTriage.Slack.observe_slack(
        connect,
        event(ts(0), %{"text" => "部署窗口是什么时候？"})
      )

    assert [{_id, "applied"}] = run(voice_port: RouterVoice, router_handoff: handoff)
    assert_received {:router_enqueue_opts, enqueue_opts}
    assert Keyword.get(enqueue_opts, :assigned) == false
    assert Keyword.get(enqueue_opts, :knowledge_query) == "部署窗口是什么时候？"
    refute Keyword.has_key?(enqueue_opts, :command_text)

    # Pure bot batch also passes assigned: false and knowledge_query so learned team rules can be retrieved.
    Repo.query!("DELETE FROM slack_group_triage_batches")

    bot_event =
      event(ts(1), %{
        "subtype" => "bot_message",
        "bot_id" => "B0PAGER",
        "text" => "alert firing"
      })
      |> Map.delete("user")

    :ok = GroupTriage.Slack.observe_slack(connect, bot_event)
    assert [{_id, "applied"}] = run(voice_port: RouterVoice, router_handoff: handoff)
    assert_received {:router_enqueue_opts, bot_enqueue_opts}
    assert Keyword.get(bot_enqueue_opts, :assigned) == false
    assert Keyword.get(bot_enqueue_opts, :knowledge_query) == "alert firing"
    refute Keyword.has_key?(bot_enqueue_opts, :command_text)
  end

  ## Reread

  test "an alert rewritten without an edit mark is not answered; an unchanged one is", %{
    connect: connect
  } do
    alert = fn ts, title ->
      %{
        "type" => "message",
        "subtype" => "bot_message",
        "bot_id" => "B0PAGER",
        "text" => "",
        "ts" => ts,
        "attachments" => [%{"title" => title, "text" => "Service: api"}]
      }
    end

    SlackApi.route("chat.postMessage", fn _ -> {:ok, %{}} end)
    decide(%{"kind" => "reply", "text" => "Raise the memory limit."})

    for {title, state, posts} <- [
          {"[Resolved] api 5xx", "stale", 0},
          {"[Triggered] api 5xx", "applied", 1}
        ] do
      Repo.query!("DELETE FROM slack_group_triage_batches")
      target = ts(if(state == "stale", do: 0, else: 10))

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          alert.(target, "[Triggered] api 5xx") |> Map.put("channel", @channel)
        )

      SlackApi.route("conversations.history", fn
        %{"oldest" => ^target} -> {:ok, [alert.(target, title)]}
        _context -> {:ok, []}
      end)

      assert [{_id, ^state}] = run()
      assert length(SlackApi.calls("chat.postMessage")) == posts
    end
  end

  ## Context

  test "a long thread preserves the root plus the nine newest replies past the 200-message page window, or none past five pages",
       %{connect: connect} do
    root = ts(0)
    replies = for n <- 1..210, do: ts(0, 100 + n)
    target = ts(1)
    :ok = GroupTriage.Slack.observe_slack(connect, event(target, %{"thread_ts" => root}))
    decide(%{"kind" => "silence", "reason_code" => "ambient_chatter"})

    pages = fn messages ->
      SlackApi.route("conversations.replies", fn params ->
        page = String.to_integer(params["cursor"] || "0")
        chunk = messages |> Enum.chunk_every(110) |> Enum.at(page, [])
        cursor = if (page + 1) * 110 < length(messages), do: Integer.to_string(page + 1), else: ""

        {:ok,
         %{
           "messages" => Enum.map(chunk, &listed(&1, %{"text" => "m " <> &1})),
           "next_cursor" => cursor
         }}
      end)
    end

    pages.([root | replies])
    assert [{_id, "applied"}] = run()
    assert_received {:evaluated, request, _identity}

    assert Enum.map(request["recent_context"], & &1["message_id"]) ==
             [root | Enum.slice(replies, 201..209)]

    # Duplicate root across two pages deduplicates by ts and keeps a single root.
    Repo.query!("DELETE FROM slack_group_triage_batches")
    r1 = ts(0, 501)
    r2 = ts(0, 502)
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(1, 500), %{"thread_ts" => root}))

    SlackApi.route("conversations.replies", fn params ->
      case params["cursor"] || "0" do
        "0" ->
          {:ok,
           %{
             "messages" => [listed(root, %{"text" => "root"}), listed(r1, %{"text" => "r1"})],
             "next_cursor" => "1"
           }}

        _page1 ->
          {:ok,
           %{
             "messages" => [listed(root, %{"text" => "root"}), listed(r2, %{"text" => "r2"})],
             "next_cursor" => ""
           }}
      end
    end)

    assert [{_id, "applied"}] = run()
    assert_received {:evaluated, dedup_request, _identity}
    assert Enum.map(dedup_request["recent_context"], & &1["message_id"]) == [root, r1, r2]

    # Past five pages without reaching the batch: no context at all.
    Repo.query!("DELETE FROM slack_group_triage_batches")
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(2), %{"thread_ts" => root}))
    pages.([root | for(n <- 1..1_100, do: ts(0, 1_000 + n))])
    assert [{_id, "applied"}] = run()
    assert_received {:evaluated, %{"recent_context" => []}, _identity}
  end

  test "mirror replies missing the thread root fall back to live replies, and keep mirror replies if live read fails",
       %{connect: connect} do
    root = ts(0)
    reply1 = ts(1)
    reply2 = ts(2)
    target = ts(10)

    defmodule MissingRootMirror do
      def replies(_scope, _root_ts, _opts) do
        {:ok,
         %{
           messages: [
             %{
               "ts" => SystemsRuntime.fetch_env!(:salix_im, :missing_root_r1),
               "user" => "U_ALICE",
               "text" => "mirror reply 1"
             },
             %{
               "ts" => SystemsRuntime.fetch_env!(:salix_im, :missing_root_r2),
               "user" => "U_BOB",
               "text" => "mirror reply 2"
             }
           ],
           has_more?: false
         }}
      end
    end

    SystemsRuntime.put_env(:salix_im, :missing_root_r1, reply1)
    SystemsRuntime.put_env(:salix_im, :missing_root_r2, reply2)

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_im, :missing_root_r1)
      SystemsRuntime.delete_env(:salix_im, :missing_root_r2)
    end)

    # 1. Live fallback succeeds and supplies the root alongside replies.
    :ok = GroupTriage.Slack.observe_slack(connect, event(target, %{"thread_ts" => root}))
    decide(%{"kind" => "silence", "reason_code" => "ambient_chatter"})

    SlackApi.route("conversations.replies", fn _params ->
      {:ok,
       %{
         "messages" => [
           listed(root, %{"user" => "U_ALICE", "text" => "root incident"}),
           listed(reply1, %{"user" => "U_ALICE", "text" => "live reply 1"}),
           listed(reply2, %{"user" => "U_BOB", "text" => "live reply 2"})
         ],
         "next_cursor" => ""
       }}
    end)

    assert [{_id, "applied"}] = run(mirror_reader: MissingRootMirror)
    assert_received {:evaluated, request, _identity}
    assert Enum.map(request["recent_context"], & &1["message_id"]) == [root, reply1, reply2]
    assert hd(request["recent_context"])["text"] == "root incident"

    # 2. Live fallback fails: keep the original mirror replies instead of returning empty.
    Repo.query!("DELETE FROM slack_group_triage_batches")
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(11), %{"thread_ts" => root}))
    SlackApi.route("conversations.replies", fn _params -> {:error, "ratelimited"} end)

    assert [{_id, "applied"}] = run(mirror_reader: MissingRootMirror)
    assert_received {:evaluated, fallback_req, _identity}
    assert Enum.map(fallback_req["recent_context"], & &1["message_id"]) == [reply1, reply2]

    assert Enum.map(fallback_req["recent_context"], & &1["text"]) == [
             "mirror reply 1",
             "mirror reply 2"
           ]

    # 3. Live fallback exceeds 5 pages (:too_long): still returns [] rather than stale mirror replies.
    Repo.query!("DELETE FROM slack_group_triage_batches")
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(12), %{"thread_ts" => root}))

    SlackApi.route("conversations.replies", fn _params ->
      {:ok, %{"messages" => [listed(reply1, %{"text" => "page"})], "next_cursor" => "more"}}
    end)

    assert [{_id, "applied"}] = run(mirror_reader: MissingRootMirror)
    assert_received {:evaluated, %{"recent_context" => []}, _identity}

    # 4. Mirror has_more?: true + live read error -> returns [] (never leaks stale ascending prefix).
    defmodule HasMoreMirror do
      def replies(_scope, _root_ts, _opts) do
        {:ok,
         %{
           messages: [
             %{
               "ts" => SystemsRuntime.fetch_env!(:salix_im, :missing_root_r1),
               "user" => "U_ALICE",
               "text" => "old prefix"
             }
           ],
           has_more?: true
         }}
      end
    end

    Repo.query!("DELETE FROM slack_group_triage_batches")
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(13), %{"thread_ts" => root}))
    SlackApi.route("conversations.replies", fn _params -> {:error, "ratelimited"} end)

    assert [{_id, "applied"}] = run(mirror_reader: HasMoreMirror)
    assert_received {:evaluated, %{"recent_context" => []}, _identity}
  end

  test "thread context preserves consecutive other_bot messages verbatim", %{connect: connect} do
    root = ts(0)

    bot_msg = fn msg_ts, text ->
      %{
        "type" => "message",
        "ts" => msg_ts,
        "bot_id" => "B_ALERT",
        "username" => "AlertBot",
        "text" => text
      }
    end

    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(10), %{"thread_ts" => root}))
    decide(%{"kind" => "silence", "reason_code" => "ambient_chatter"})

    SlackApi.route("conversations.replies", fn _params ->
      {:ok,
       %{
         "messages" => [
           listed(root, %{"user" => "U_ALICE", "text" => "deploy started"}),
           bot_msg.(ts(1), "still checking..."),
           bot_msg.(ts(2), "still checking...")
         ],
         "next_cursor" => ""
       }}
    end)

    assert [{_id, "applied"}] = run()
    assert_received {:evaluated, req, _identity}
    assert Enum.map(req["recent_context"], & &1["message_id"]) == [root, ts(1), ts(2)]

    assert Enum.map(req["recent_context"], & &1["text"]) == [
             "deploy started",
             "still checking...",
             "still checking..."
           ]
  end

  ## still.fail

  test "a still.fail session on the thread is found among many newer ones", %{
    connect: connect,
    tenant: tenant,
    group: group
  } do
    root = ts(0)
    device = "dev_gt_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    {:ok, station} = SalixStore.StillfailStations.register(tenant, group, device)

    rows = fn range, thread_of, activity, rev ->
      for n <- range do
        %{
          "thread" => thread_of.(n),
          "rev" => rev,
          "task" => "task #{n}",
          "title" => "Task #{n}",
          "status" => "in_progress",
          "created_at" => 1_000,
          "last_activity_at" => activity + n
        }
      end
    end

    {:ok, _held} =
      SalixStore.StationTaskIndex.apply_page(station, device, %{
        "epoch" => "e1",
        "reset" => true,
        "through" => 1,
        "rows" =>
          rows.(1..1, fn _ -> "SLACK/#{@channel}/#{root}" end, 1_000, 1) ++
            rows.(1..150, &"other-#{&1}", 5_000, 1)
      })

    {:ok, _held} =
      SalixStore.StationTaskIndex.apply_page(station, device, %{
        "epoch" => "e1",
        "reset" => false,
        "through" => 2,
        "rows" => rows.(151..205, &"other-#{&1}", 5_000, 2)
      })

    assert [[206]] =
             Repo.query!(
               "SELECT count(*)::int FROM salix_station_task_index WHERE station_id = $1",
               [station.id]
             ).rows

    :ok =
      GroupTriage.Slack.observe_slack(
        connect,
        event(ts(1), %{"thread_ts" => root, "text" => "I think it is the cache"})
      )

    assert [{_id, "applied"}] = run_default()
    assert [[^root, _ids, "applied", "already_handled", nil]] = batches()
  end

  defp run_default do
    Worker.process_once(
      now: DateTime.add(SystemsClock.utc_now(), 60, :second),
      evaluator: Evaluator,
      provider_call: &SlackApi.call/5
    )
  end

  test "a hand-off to the Router is granted after its slow reads, not before", %{
    connect: connect,
    tenant: tenant
  } do
    owner = SystemsRuntime.Proc.self()

    handoff = fn _group, _content, _metadata, _source ->
      SystemsRuntime.Proc.send(owner, :handed_off)
      {:ok, :queued}
    end

    opts = [voice_port: RouterVoice, router_handoff: handoff]
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(0)))
    assert [{_id, "applied"}] = run(opts)
    assert_received :handed_off

    # The channel is paused while the hand-off reads the sender's name.
    Repo.query!("DELETE FROM slack_group_triage_batches")
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(1)))

    SlackApi.route("users.info", fn _ ->
      {:ok, _} = Store.set_chat_enabled(tenant, "slack", connect["connect_id"], @channel, false)
      SystemsRuntime.Proc.send(owner, :paused_complete)
      {:ok, %{"profile" => %{"display_name" => "Lin"}}}
    end)

    run(opts)
    assert_received :paused_complete
    assert [[_thread, _ids, "stale", "source_disabled", _error]] = batches()
    refute_received :handed_off
  end

  # Slack's Web API for the audience reads: 30-member channel (20 humans + 10 bots)
  # served via `users.list` (no N+1 `users.info`), plus guest toggle and live
  # member addition for testing 60s directory TTL vs 0s live member checks.
  defmodule AudienceApi do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do:
        Agent.start_link(
          fn -> %{guest?: false, extra_members: [], users_info_calls: 0, users_list_calls: 0} end,
          name: __MODULE__
        )

    def guest(guest?), do: Agent.update(__MODULE__, &%{&1 | guest?: guest?})
    def extra_members(ids), do: Agent.update(__MODULE__, &%{&1 | extra_members: ids})
    def users_info_calls, do: Agent.get(__MODULE__, & &1.users_info_calls)
    def users_list_calls, do: Agent.get(__MODULE__, & &1.users_list_calls)

    def init(opts), do: opts

    def call(conn, _opts) do
      state = Agent.get(__MODULE__, & &1)

      body =
        case conn.request_path do
          "/api/conversations.info" ->
            %{"ok" => true, "channel" => %{"id" => "C0SLACKRD", "is_shared" => false}}

          "/api/conversations.members" ->
            members =
              ["U0LIN"] ++
                Enum.map(1..19, &"U0M#{&1}") ++
                Enum.map(1..10, &"U0BOT#{&1}") ++
                state.extra_members

            %{"ok" => true, "members" => members, "response_metadata" => %{"next_cursor" => ""}}

          "/api/users.list" ->
            Agent.update(__MODULE__, &%{&1 | users_list_calls: &1.users_list_calls + 1})

            members =
              [%{"id" => "U0LIN", "team_id" => "T0RD", "is_restricted" => state.guest?}] ++
                Enum.map(1..19, &%{"id" => "U0M#{&1}", "team_id" => "T0RD"}) ++
                Enum.map(1..10, &%{"id" => "U0BOT#{&1}", "team_id" => "T0RD", "is_bot" => true})

            %{"ok" => true, "members" => members, "response_metadata" => %{"next_cursor" => ""}}

          "/api/users.info" ->
            Agent.update(__MODULE__, &%{&1 | users_info_calls: &1.users_info_calls + 1})
            {:ok, raw, _} = read_body(conn)
            user_id = URI.decode_query(raw)["user"] || "U0LIN"

            user =
              case user_id do
                "U0NEWGUEST" ->
                  %{"id" => "U0NEWGUEST", "team_id" => "T0RD", "is_restricted" => true}

                _ ->
                  %{"id" => "U0LIN", "team_id" => "T0RD", "is_restricted" => state.guest?}
              end

            %{"ok" => true, "user" => user}

          _other ->
            %{"ok" => false, "error" => "unknown_method"}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
    end
  end

  test "30-member channel with bots uses 60s users.list cache, blocks newly added guests immediately, and refreshes after 60s TTL",
       %{
         connect: connect
       } do
    SystemsClock.manual()
    SystemsRuntime.ETS.delete_all_objects(:salix_im_conversation_audience_slack_users)
    SystemsRuntime.ETS.delete_all_objects(:salix_im_conversation_audience_slack_directory)
    start_supervised!(AudienceApi)
    previous = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)

    port =
      SalixIM.TestSupport.BanditServer.start_plug!(AudienceApi)

    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}/api")

    on_exit(fn ->
      SystemsClock.reset()

      if previous,
        do: SystemsRuntime.put_env(:salix_im, :slack_api_base_url, previous),
        else: SystemsRuntime.delete_env(:salix_im, :slack_api_base_url)
    end)

    batch = %{id: "sgb_1", chat_id: @channel, router_agent_id: "agt_router"}
    refute GroupTriage.Slack.external_chat?(batch, connect, [])
    assert AudienceApi.users_list_calls() == 1
    assert AudienceApi.users_info_calls() == 0

    # Within the 60s directory TTL, a newly added guest is blocked immediately (0s)
    # because conversations.members is read live and misses fall back to users.info.
    AudienceApi.extra_members(["U0NEWGUEST"])
    assert GroupTriage.Slack.external_chat?(batch, connect, [])
    assert AudienceApi.users_list_calls() == 1
    assert AudienceApi.users_info_calls() == 1
    AudienceApi.extra_members([])

    # An existing internal member demoted to guest stays cached within 60s...
    AudienceApi.guest(true)
    SystemsClock.advance(30_000)
    refute GroupTriage.Slack.external_chat?(batch, connect, [])
    assert AudienceApi.users_list_calls() == 1

    # ...and is detected automatically once the 60s TTL elapses.
    SystemsClock.advance(31_000)
    assert GroupTriage.Slack.external_chat?(batch, connect, [])
    assert AudienceApi.users_list_calls() == 2

    # Explicitly trusting the guest or the channel allows it again.
    refute GroupTriage.Slack.external_chat?(
             batch,
             Map.put(connect, "trusted_external_user_ids", ["U0LIN"]),
             []
           )

    refute GroupTriage.Slack.external_chat?(
             batch,
             Map.put(connect, "trusted_internal_chat_ids", [@channel]),
             []
           )
  end

  describe "Stage-1 intake pre-gate and Slack context speaker_role" do
    test "Slack recent_context annotates self_bot, other_bot, and human speaker roles", %{
      connect: connect
    } do
      target = ts(10)
      :ok = GroupTriage.Slack.observe_slack(connect, event(target))
      decide(%{"kind" => "silence", "reason_code" => "ambient_chatter"})

      SlackApi.route("conversations.history", fn _params ->
        {:ok,
         [
           listed(ts(3), %{"user" => "U0HUMAN", "text" => "anyone free?"}),
           listed(ts(2), %{
             "user" => "U0OTHERBOT",
             "bot_id" => "B0ALERT",
             "subtype" => "bot_message",
             "text" => "build green"
           }),
           listed(ts(1), %{"user" => connect["bot_user_id"], "text" => "I can check"})
         ]}
      end)

      assert [{_id, "applied"}] = run()
      assert_received {:evaluated, request, _identity}

      assert Enum.map(request["recent_context"], & &1["speaker_role"]) == [
               "self_bot",
               "other_bot",
               "human"
             ]
    end

    test "intake gate short-circuits :triage, :operator, and :router without calling evaluator or router_handoff, and fails open on :investigate or raise",
         %{connect: connect} do
      owner = SystemsRuntime.Proc.self()

      handoff = fn _group, _content, _metadata, _source ->
        SystemsRuntime.Proc.send(owner, :handed_off)
        {:ok, :queued}
      end

      # :triage silenced by gate -> evaluator never called
      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(0), %{"text" => "haha ok"}))
      decide(%{"kind" => "reply", "text" => "should not be called"})

      silence_gate = fn request, identity ->
        SystemsRuntime.Proc.send(owner, {:gated, request, identity})
        {:silence, "ambient_chatter"}
      end

      assert [{_id, "applied"}] = run(intake_gate: silence_gate)
      assert_received {:gated, req, identity}
      assert req["provider"] == "slack"
      assert String.starts_with?(identity.session_id, "group_triage_gate:")
      refute_received {:evaluated, _, _}
      assert [[_, _, "applied", "ambient_chatter", nil]] = batches()

      # :triage gate raises -> fails open to evaluator
      Repo.query!("DELETE FROM slack_group_triage_batches")
      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(1), %{"text" => "prod 502"}))
      decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})

      raising_gate = fn _request, _identity -> raise "jev down" end
      assert [{_id, "applied"}] = run(intake_gate: raising_gate)
      assert_received {:evaluated, _, _}

      # :router silenced by gate -> router_handoff never called
      Repo.query!("DELETE FROM slack_group_triage_batches")
      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(2), %{"text" => "thanks"}))

      assert [{_id, "applied"}] =
               run(voice_port: RouterVoice, router_handoff: handoff, intake_gate: silence_gate)

      assert_received {:gated, _, _}
      refute_received :handed_off
      assert [[_, _, "applied", "ambient_chatter", nil]] = batches()

      # :router no_useful_addition settles silently without waking router_handoff
      Repo.query!("DELETE FROM slack_group_triage_batches")

      :ok =
        GroupTriage.Slack.observe_slack(connect, event(ts(3), %{"text" => "ci green summary"}))

      low_signal_gate = fn _request, _identity -> {:silence, "no_useful_addition"} end

      assert [{_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 router_handoff: handoff,
                 intake_gate: low_signal_gate
               )

      refute_received :handed_off
      assert [[_, _, "applied", "no_useful_addition", nil]] = batches()

      # :router gate returns :investigate -> proceeds to router_handoff as cmft_router
      Repo.query!("DELETE FROM slack_group_triage_batches")
      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(4), %{"text" => "deploy stuck"}))

      investigate_gate = fn _request, _identity -> :investigate end

      assert [{_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 router_handoff: handoff,
                 intake_gate: investigate_gate
               )

      assert_received :handed_off
      assert [[_, _, "applied", "cmft_router", nil]] = batches()
    end

    test "non-operator :router settles no_useful_addition bot digests silently without consuming the bot wake rate limit",
         %{connect: connect} do
      owner = SystemsRuntime.Proc.self()

      handoff = fn _group, _content, _metadata, _source ->
        SystemsRuntime.Proc.send(owner, :handed_off)
        {:ok, :queued}
      end

      low_signal_gate = fn _request, _identity -> {:silence, "no_useful_addition"} end
      investigate_gate = fn _request, _identity -> :investigate end

      bot_event = fn offset, text ->
        event(ts(offset), %{
          "subtype" => "bot_message",
          "bot_id" => "B0CI",
          "text" => text
        })
        |> Map.delete("user")
      end

      # no_useful_addition bot-only digests settle silently and do not wake the Router.
      for offset <- [0, 1] do
        :ok = GroupTriage.Slack.observe_slack(connect, bot_event.(offset, "CI green #{offset}"))

        assert [{silenced_id, "applied"}] =
                 run(
                   voice_port: RouterVoice,
                   router_handoff: handoff,
                   intake_gate: low_signal_gate,
                   operator_bot_wake_limit: 1
                 )

        refute_received :handed_off

        assert [["silence", "no_useful_addition"]] =
                 Repo.query!(
                   "SELECT decision_kind, reason_code FROM slack_group_triage_batches WHERE id = $1",
                   [silenced_id]
                 ).rows
      end

      # An actionable bot alert immediately afterward still succeeds in the cmft_router bucket.
      :ok = GroupTriage.Slack.observe_slack(connect, bot_event.(2, "PROD 502 spike"))

      assert [{alert_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 router_handoff: handoff,
                 intake_gate: investigate_gate,
                 operator_bot_wake_limit: 1
               )

      assert_received :handed_off

      assert [["delegate", "cmft_router"]] =
               Repo.query!(
                 "SELECT decision_kind, reason_code FROM slack_group_triage_batches WHERE id = $1",
                 [alert_id]
               ).rows

      # A subsequent actionable bot-only batch beyond the limit is rate-limited.
      :ok = GroupTriage.Slack.observe_slack(connect, bot_event.(3, "PROD 502 spike 2"))

      assert [{limited_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 router_handoff: handoff,
                 intake_gate: investigate_gate,
                 operator_bot_wake_limit: 1
               )

      refute_received :handed_off

      assert [["silence", "bot_rate_limited"]] =
               Repo.query!(
                 "SELECT decision_kind, reason_code FROM slack_group_triage_batches WHERE id = $1",
                 [limited_id]
               ).rows
    end

    test "long thread mirror replies with has_more?: true falls back to live conversations.replies for newest context",
         %{connect: connect} do
      root = ts(0)
      target = ts(50)
      :ok = GroupTriage.Slack.observe_slack(connect, event(target, %{"thread_ts" => root}))
      decide(%{"kind" => "silence", "reason_code" => "ambient_chatter"})

      defmodule TruncatedThreadMirror do
        def replies(_scope, _root_ts, _opts) do
          early =
            for n <- 1..20 do
              %{
                "ts" => "1795080000.000#{String.pad_leading(Integer.to_string(n), 3, "0")}",
                "user" => "U0OLD",
                "text" => "old reply #{n}"
              }
            end

          {:ok, %{messages: early, next_cursor: "c1", has_more?: true}}
        end
      end

      newest_ts = ts(49)

      SlackApi.route("conversations.replies", fn _params ->
        {:ok,
         %{
           "messages" => [listed(newest_ts, %{"user" => "U0NEW", "text" => "latest reply"})],
           "next_cursor" => ""
         }}
      end)

      assert [{_id, "applied"}] = run(mirror_reader: TruncatedThreadMirror)
      assert_received {:evaluated, request, _identity}
      assert Enum.map(request["recent_context"], & &1["message_id"]) == [newest_ts]
      assert List.last(request["recent_context"])["text"] == "latest reply"
    end

    test "mirror error plus raising intake gate fails open to live history and router handoff",
         %{connect: connect} do
      owner = SystemsRuntime.Proc.self()
      SystemsRuntime.put_env(:salix_im, :error_history_mirror_owner, owner)
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :error_history_mirror_owner) end)
      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(0), %{"text" => "db failover"}))

      defmodule ErrorHistoryMirror do
        def history(_scope, _opts) do
          if pid = SystemsRuntime.get_env(:salix_im, :error_history_mirror_owner),
            do: SystemsRuntime.Proc.send(pid, :mirror_error_called)

          {:error, :clickhouse_unavailable}
        end
      end

      SlackApi.route("conversations.history", fn _params ->
        SystemsRuntime.Proc.send(owner, :live_history_called)
        {:ok, %{"messages" => [], "next_cursor" => ""}}
      end)

      handoff = fn _group, content, _metadata, _source ->
        SystemsRuntime.Proc.send(owner, {:dual_fault_handed_off, content})
        {:ok, :queued}
      end

      assert [{_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 mirror_reader: ErrorHistoryMirror,
                 intake_gate: fn _, _ ->
                   SystemsRuntime.Proc.send(owner, :intake_gate_raised)
                   raise "jev crash"
                 end,
                 router_handoff: handoff
               )

      assert_received :mirror_error_called
      assert_received :live_history_called
      assert_received :intake_gate_raised
      assert_received {:dual_fault_handed_off, content}
      assert content =~ "db failover"
    end

    test "mixed text and file message appends attachment summary to stored text for Router and evaluator",
         %{connect: connect} do
      target = ts(20)

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(target, %{
            "text" => "看到这个报错了",
            "files" => [%{"name" => "err_502.png", "mimetype" => "image/png"}]
          })
        )

      decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})
      assert [{_id, "applied"}] = run()
      assert_received {:evaluated, request, _identity}
      [msg] = request["messages"]
      assert msg["text"] == "看到这个报错了\n[attached image: err_502.png]"
    end

    test "Slack ingress separates display text from query_text for pure and mixed attachments with bracketed filenames",
         %{connect: connect} do
      parent = SystemsRuntime.Proc.self()

      reader = fn _project_id, opts ->
        SystemsRuntime.Proc.send(parent, {:reader_called, opts[:query]})
        {:ok, []}
      end

      # 1. Pure attachment with bracketed filename + 3 files: display text keeps summary,
      # batch_query is empty and read_for_batch never calls reader.
      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(21), %{
            "text" => "",
            "files" => [
              %{"name" => "[draft]image.png", "mimetype" => "image/png"},
              %{"name" => "spec.pdf", "mimetype" => "application/pdf"},
              %{"name" => "[v2]notes.txt", "mimetype" => "text/plain"}
            ]
          })
        )

      [pure_batch] =
        SalixStore.SlackGroupTriage.claim_due_batches("holder", 10,
          now: DateTime.add(SystemsClock.utc_now(), 120, :second)
        )
        |> then(fn {:ok, batches} -> batches end)

      [pure_msg] = pure_batch.messages_json

      assert pure_msg["text"] ==
               "[attached image: [draft]image.png, pdf: spec.pdf, text: [v2]notes.txt]"

      assert pure_msg["query_text"] == ""
      assert SalixIM.GroupTriage.Knowledge.batch_query(pure_batch) == ""

      assert [] ==
               SalixIM.GroupTriage.Knowledge.read_for_batch(
                 {:ok, %{project_id: "prj_1", agent_id: "agt_1"}},
                 pure_batch,
                 context_reader: reader
               )

      refute_received {:reader_called, _}

      SalixStore.Repo.query!("DELETE FROM slack_group_triage_batches WHERE id = $1", [
        pure_batch.id
      ])

      # 2. Mixed user text containing literal [attached devices] / [attached] / [P0] / [RFC] / [BUG]
      # plus a bracketed filename: batch_query preserves full user text without filename tokens.
      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(22), %{
            "text" => "[attached devices] [attached] [P0] [RFC] [BUG]",
            "files" => [%{"name" => "[draft]image.png", "mimetype" => "image/png"}]
          })
        )

      {:ok, [mixed_batch]} =
        SalixStore.SlackGroupTriage.claim_due_batches("holder", 10,
          now: DateTime.add(SystemsClock.utc_now(), 240, :second)
        )

      [mixed_msg] = mixed_batch.messages_json

      assert mixed_msg["text"] ==
               "[attached devices] [attached] [P0] [RFC] [BUG]\n[attached image: [draft]image.png]"

      assert SalixIM.GroupTriage.Knowledge.batch_query(mixed_batch) ==
               "[attached devices] [attached] [P0] [RFC] [BUG]"
    end

    test "CMFT :router silences thread with working still.fail session unless asked for progress",
         %{connect: connect} do
      owner = SystemsRuntime.Proc.self()
      root = ts(40)

      working = %{
        thread: "T0RD/#{@channel}/#{root}@station-b",
        status: "in_progress",
        attention: nil,
        labels: []
      }

      handoff = fn _group, _content, _metadata, _source_id, _opts ->
        SystemsRuntime.Proc.send(owner, :router_handed_off)
        {:ok, :queued}
      end

      spy_gate = fn _request, _identity ->
        SystemsRuntime.Proc.send(owner, :gate_called)
        :investigate
      end

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(41), %{"thread_ts" => root, "text" => "I think it is the cache"})
        )

      assert [{_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 router_handoff: handoff,
                 intake_gate: spy_gate,
                 station_tasks: fn _group -> [working] end
               )

      refute_received :router_handed_off
      refute_received :gate_called
      assert [[^root, _ids, "applied", "already_handled", nil]] = batches()

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(42), %{"thread_ts" => root, "text" => "any update on this?"})
        )

      SlackApi.route("conversations.replies", fn _ -> {:ok, []} end)

      assert [{_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 router_handoff: handoff,
                 intake_gate: spy_gate,
                 station_tasks: fn _group -> [working] end
               )

      assert_received :gate_called
      assert_received :router_handed_off
    end

    test "CMFT :router rate limits bot-only batches once threshold is reached", %{
      connect: connect
    } do
      owner = SystemsRuntime.Proc.self()

      handoff = fn _group, _content, _metadata, _source_id, _opts ->
        SystemsRuntime.Proc.send(owner, :router_handed_off)
        {:ok, :queued}
      end

      for i <- 0..1 do
        b_ts = ts(50 + i)

        b_ev =
          event(b_ts, %{
            "user" => "U0GHBOT",
            "bot_id" => "B0GH",
            "bot_profile" => %{"name" => "SupportMail"},
            "text" => "alert #{i}"
          })

        :ok = GroupTriage.Slack.observe_slack(connect, b_ev)

        assert [{_id, "applied"}] =
                 run(
                   voice_port: RouterVoice,
                   router_handoff: handoff,
                   operator_bot_wake_limit: 2,
                   station_tasks: fn _group -> [] end
                 )

        assert_received :router_handed_off
      end

      limited_ev =
        event(ts(52), %{
          "user" => "U0GHBOT",
          "bot_id" => "B0GH",
          "bot_profile" => %{"name" => "SupportMail"},
          "text" => "alert 2 (rate limited)"
        })

      :ok = GroupTriage.Slack.observe_slack(connect, limited_ev)

      assert [{limited_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 router_handoff: handoff,
                 operator_bot_wake_limit: 2,
                 station_tasks: fn _group -> [] end
               )

      refute_received :router_handed_off

      assert [["applied", "silence", "bot_rate_limited", nil]] ==
               Repo.query!(
                 "SELECT state, decision_kind, reason_code, error_code FROM slack_group_triage_batches WHERE id = $1",
                 [limited_id]
               ).rows
    end
  end

  defmodule FakeForkDelivery do
    @moduledoc false
    use Agent

    def start_link(_ \\ []), do: Agent.start_link(fn -> [] end, name: __MODULE__)

    def deliveries, do: Agent.get(__MODULE__, &Enum.reverse(&1))

    def notify_conversation(_agent, _source), do: :ok

    def conversation_progress(_, _, participant),
      do: SalixStore.CasRecord.get("test/conversation-delivery/#{participant}")

    def deliver(agent_id, payload, opts) do
      if Process.whereis(__MODULE__) do
        Agent.update(__MODULE__, &[{agent_id, payload, opts} | &1])
      end

      {:ok, :created}
    end
  end

  describe "Slack handback of a reply an earlier release sent for the Router" do
    test "a recorded handback reaches the Router once, with the first person's follow-up in its thread",
         %{connect: connect, group: group, tenant: tenant} do
      start_supervised!(FakeForkDelivery)
      msg_ts = ts(61)
      sent_ts = ts(62)
      reply_text = "Exit 137 is OOM; bump staging memory limit to 4Gi."

      SlackApi.route("chat.postMessage", fn _ -> {:ok, %{"ts" => sent_ts}} end)
      batch_id = "sgb_handback"

      # Recorded by a node of an earlier release: the reply it sent for the Router.
      assert {:ok, _sent} =
               GroupTriage.Slack.reply(
                 %{
                   id: batch_id,
                   tenant_id: tenant,
                   group_id: group,
                   connect_id: connect["connect_id"],
                   router_agent_id: connect["router_agent_id"],
                   chat_id: @channel,
                   thread_key: "",
                   target_message_id: msg_ts
                 },
                 connect,
                 reply_text,
                 provider_call: &SlackApi.call/5,
                 record_fork_handback: true
               )

      assert SalixStore.SlackRouterThreadParticipations.participating?(
               group,
               connect["connect_id"],
               connect["workspace_id"],
               connect["bot_user_id"],
               @channel,
               msg_ts
             )

      handback_key =
        Keys.ctl_im_slack_triage_fork_handback(group, connect["connect_id"], @channel, msg_ts)

      assert {:ok,
              %{
                "reply_text" => ^reply_text,
                "batch_id" => ^batch_id,
                "thread_ts" => ^msg_ts,
                "sent_ts" => ^sent_ts,
                "workspace_id" => "T0RD",
                "bot_user_id" => "U0BOT",
                "claimed_by_source_id" => nil,
                "consumed_at_ms" => nil
              }} = CasRecord.get(handback_key)

      secret = "fork-handback-secret"
      valid_router = SalixStore.Ids.new_agent_id(group)
      router_conv_id = SalixStore.Ids.new_conversation_id()
      signed_connect = Map.put(connect, "signing_secret", secret)

      {:ok, _updated_group} =
        CasRecord.update(Keys.ctl_group(group), fn g ->
          g
          |> Map.put("router_agent_id", valid_router)
          |> Map.put("router_conversation_id", router_conv_id)
        end)

      {:ok, _updated} =
        CasRecord.update(Keys.ctl_im_connect(group, connect["connect_id"]), fn _ ->
          signed_connect
        end)

      {:ok, _agent} =
        SalixStore.AgentPGStore.create(valid_router, to_string(node()), SalixAgent.State, %{
          "agent_id" => valid_router,
          "tenant_id" => tenant,
          "group_id" => group,
          "role" => "router",
          "router_session_id" => SalixStore.Ids.new_session_id(),
          "heartbeat_schedule_id" => "sch1_hb_fork_handback",
          "status" => "active"
        })

      previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
      SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeForkDelivery)

      on_exit(fn ->
        if is_nil(previous_delivery),
          do: SystemsRuntime.delete_env(:salix_im, :agent_delivery_mod),
          else: SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, previous_delivery)

        _ = SalixStore.S3.delete(handback_key)
      end)

      sign = fn raw_body ->
        req_ts = Integer.to_string(SystemsClock.system_time(:second))

        sig =
          "v0=" <>
            (:crypto.mac(:hmac, :sha256, secret, "v0:#{req_ts}:#{raw_body}")
             |> Base.encode16(case: :lower))

        [{"x-slack-request-timestamp", req_ts}, {"x-slack-signature", sig}]
      end

      send_event = fn event_id, event_attrs ->
        envelope = %{
          "type" => "event_callback",
          "event_id" => event_id,
          "team_id" => connect["workspace_id"],
          "api_app_id" => connect["app_id"],
          "event" =>
            Map.merge(
              %{
                "type" => "message",
                "channel" => @channel,
                "channel_type" => "channel",
                "user" => "U0LIN",
                "user_profile" => %{"display_name" => "Lin", "real_name" => "Lin"},
                "thread_ts" => msg_ts
              },
              event_attrs
            )
        }

        raw = Jason.encode!(envelope)
        SalixIM.ProviderHTTP.handle_slack_event(signed_connect, envelope, sign.(raw), raw)
      end

      find_delivery = fn source_id ->
        Enum.find(FakeForkDelivery.deliveries(), fn {agent_id, _payload, opts} ->
          agent_id == valid_router and opts[:source_message_id] == source_id
        end)
      end

      # (a) App/bot-authored thread reply must NOT claim or consume the human handback.
      _ =
        send_event.("Ev_app_reply", %{
          "bot_id" => "B0OTHER",
          "text" => "Automated comment",
          "ts" => ts(63)
        })

      assert {:ok, %{"claimed_by_source_id" => nil, "consumed_at_ms" => nil}} =
               CasRecord.get(handback_key)

      # (b) Old event replay with ts <= sent_ts must NOT claim or consume the handback.
      assert {:ok, _} =
               send_event.("Ev_old_replay", %{
                 "text" => "Older message replayed",
                 "ts" => sent_ts
               })

      assert {:ok, %{"claimed_by_source_id" => nil, "consumed_at_ms" => nil}} =
               CasRecord.get(handback_key)

      # (b2) A message to a Group whose record is unreadable or gone is refused
      # before the handback is looked at.
      group_key = Keys.ctl_group(group)
      {:ok, group_record} = CasRecord.get(group_key)

      for state <- [:unreadable, :missing] do
        case state do
          :unreadable -> SalixStore.S3.Fake.blackhole({:fail, 503, :get, group_key})
          :missing -> :ok = SalixStore.S3.delete(group_key)
        end

        assert {:error, :ignored} =
                 send_event.("Ev_group_#{state}", %{"text" => "Any news?", "ts" => ts(64)})

        SalixStore.S3.Fake.clear_blackhole()

        assert {:ok, %{"claimed_by_source_id" => nil, "consumed_at_ms" => nil}} =
                 CasRecord.get(handback_key)
      end

      {:ok, _} = CasRecord.create(group_key, group_record)

      # (c) Enqueue failure retains claimed_by_source_id without consuming, and same
      # source_message_id retry recovers and delivers the handback once.
      {:ok, _} =
        CasRecord.update(Keys.ctl_group(group), &Map.put(&1, "router_conversation_id", "bad_id"))

      assert {:error, :invalid_router_conversation_id} =
               send_event.("Ev_fork_followup_retry", %{
                 "text" => "Got it, should we bump prod too?",
                 "ts" => ts(65)
               })

      retry_source_id = "im_provider:slack:#{connect["connect_id"]}:Ev_fork_followup_retry"

      assert {:ok, %{"claimed_by_source_id" => ^retry_source_id, "consumed_at_ms" => nil}} =
               CasRecord.get(handback_key)

      {:ok, _} =
        CasRecord.update(
          Keys.ctl_group(group),
          &Map.put(&1, "router_conversation_id", router_conv_id)
        )

      _ =
        SalixStore.S3.delete(
          Keys.ctl_im_slack_event_receipt(connect["connect_id"], "Ev_fork_followup_retry")
        )

      assert {:ok, _} =
               send_event.("Ev_fork_followup_retry", %{
                 "text" => "Got it, should we bump prod too?",
                 "ts" => ts(65)
               })

      {:ok, %{"participants" => participants}} =
        SalixIM.Conversations.list_group_conversation_participants(group, router_conv_id)

      router_participant = Enum.find(participants, &(&1["agent_id"] == valid_router))
      assert is_map(router_participant)

      source = %{
        group_id: group,
        conversation_id: router_conv_id,
        participant_id: router_participant["participant_id"]
      }

      assert :ok =
               SalixIM.TestSupport.ConversationDelivery.notify(
                 FakeForkDelivery,
                 valid_router,
                 source
               )

      {^valid_router, payload_1, _} = find_delivery.(retry_source_id)

      expected_handback_source_id =
        "im_provider:slack:#{connect["connect_id"]}:triage_fork_handback:#{batch_id}"

      assert Enum.any?(Map.get(payload_1, :pre_deliveries, []), fn d ->
               d.source_message_id == expected_handback_source_id and
                 d.role == "user" and
                 d.content =~ reply_text
             end)

      assert {:ok, %{"consumed_at_ms" => consumed_ms}} = CasRecord.get(handback_key)
      assert is_integer(consumed_ms)

      # (d) Second human follow-up does NOT re-inject the consumed handback.
      assert {:ok, _} =
               send_event.("Ev_fork_followup_2", %{
                 "text" => "And what about canary?",
                 "ts" => ts(66)
               })

      assert :ok =
               SalixIM.TestSupport.ConversationDelivery.notify(
                 FakeForkDelivery,
                 valid_router,
                 source
               )

      {^valid_router, payload_2, _} =
        find_delivery.("im_provider:slack:#{connect["connect_id"]}:Ev_fork_followup_2")

      refute Enum.any?(Map.get(payload_2, :pre_deliveries, []), fn d ->
               String.contains?(d.source_message_id, "triage_fork_handback")
             end)

      # (e) Expired handback record is ignored.
      {:ok, _} =
        CasRecord.update(handback_key, fn _ ->
          %{
            "workspace_id" => "T0RD",
            "bot_user_id" => "U0BOT",
            "reply_text" => "Stale expired reply",
            "batch_id" => "sgb_expired",
            "thread_ts" => msg_ts,
            "sent_ts" => sent_ts,
            "expires_at_ms" => SystemsClock.system_time(:millisecond) - 1_000,
            "claimed_by_source_id" => nil,
            "consumed_at_ms" => nil
          }
        end)

      assert {:ok, _} =
               send_event.("Ev_after_expiry", %{
                 "text" => "Followup after expiry",
                 "ts" => ts(67)
               })

      assert :ok =
               SalixIM.TestSupport.ConversationDelivery.notify(
                 FakeForkDelivery,
                 valid_router,
                 source
               )

      {^valid_router, payload_exp, _} =
        find_delivery.("im_provider:slack:#{connect["connect_id"]}:Ev_after_expiry")

      refute Enum.any?(Map.get(payload_exp, :pre_deliveries, []), fn d ->
               String.contains?(d.source_message_id, "triage_fork_handback")
             end)

      # (f) @mention follow-up on a newer batch handback succeeds and consumes only that batch.
      newer_batch = "sgb_newer_2"
      newer_reply = "Newer fork reply for second question."

      {:ok, _} =
        CasRecord.update(handback_key, fn _ ->
          %{
            "workspace_id" => "T0RD",
            "bot_user_id" => "U0BOT",
            "reply_text" => newer_reply,
            "batch_id" => newer_batch,
            "thread_ts" => msg_ts,
            "sent_ts" => ts(67),
            "expires_at_ms" => SystemsClock.system_time(:millisecond) + 60_000,
            "claimed_by_source_id" => nil,
            "consumed_at_ms" => nil
          }
        end)

      assert {:ok, _} =
               send_event.("Ev_mention_followup", %{
                 "type" => "app_mention",
                 "text" => "<@U0BOT> can you double check?",
                 "ts" => ts(68)
               })

      assert :ok =
               SalixIM.TestSupport.ConversationDelivery.notify(
                 FakeForkDelivery,
                 valid_router,
                 source
               )

      {^valid_router, payload_mention, _} =
        find_delivery.("im_provider:slack:#{connect["connect_id"]}:Ev_mention_followup")

      assert Enum.any?(Map.get(payload_mention, :pre_deliveries, []), fn d ->
               d.source_message_id ==
                 "im_provider:slack:#{connect["connect_id"]}:triage_fork_handback:#{newer_batch}" and
                 d.content =~ newer_reply
             end)

      # (g) Missing sent_ts / workspace_id / bot_user_id on a handback record is rejected (fail closed).
      for {label, patch, ev_id, ev_ts} <- [
            {"missing_sent_ts", %{"sent_ts" => ""}, "Ev_missing_sent_ts", ts(69)},
            {"missing_workspace", %{"workspace_id" => ""}, "Ev_missing_ws", ts(70)},
            {"missing_bot_user", %{"bot_user_id" => ""}, "Ev_missing_bot", ts(71)}
          ] do
        {:ok, _} =
          CasRecord.update(handback_key, fn _ ->
            Map.merge(
              %{
                "workspace_id" => "T0RD",
                "bot_user_id" => "U0BOT",
                "reply_text" => "Incomplete record #{label}",
                "batch_id" => "sgb_incomplete_#{label}",
                "thread_ts" => msg_ts,
                "sent_ts" => ts(68),
                "expires_at_ms" => SystemsClock.system_time(:millisecond) + 60_000,
                "claimed_by_source_id" => nil,
                "consumed_at_ms" => nil
              },
              patch
            )
          end)

        assert {:ok, _} =
                 send_event.(ev_id, %{
                   "text" => "Followup against #{label}",
                   "ts" => ev_ts
                 })

        assert :ok =
                 SalixIM.TestSupport.ConversationDelivery.notify(
                   FakeForkDelivery,
                   valid_router,
                   source
                 )

        {^valid_router, payload_incomplete, _} =
          find_delivery.("im_provider:slack:#{connect["connect_id"]}:#{ev_id}")

        refute Enum.any?(Map.get(payload_incomplete, :pre_deliveries, []), fn d ->
                 String.contains?(d.source_message_id, "triage_fork_handback")
               end)

        assert {:ok, %{"claimed_by_source_id" => nil, "consumed_at_ms" => nil}} =
                 CasRecord.get(handback_key)
      end
    end
  end

  describe "Router hand-off of an un-mentioned thread reply carries the thread's history" do
    setup %{connect: connect, group: group} do
      owner = SystemsRuntime.Proc.self()

      handoff = fn _group, _content, metadata, source_id, enqueue_opts ->
        SystemsRuntime.Proc.send(owner, {:handed, metadata, source_id, enqueue_opts})
        {:ok, :queued}
      end

      on_exit(fn ->
        Repo.query!(
          "DELETE FROM slack_router_thread_participations WHERE group_id = $1 AND connect_id = $2",
          [group, connect["connect_id"]]
        )
      end)

      {:ok, handoff: handoff}
    end

    # Another assistant's root, a reply by a person named only in the batch,
    # and one by a person the batch does not name.
    defp thread_history(root) do
      [
        listed(root, %{
          "user" => "U0GEMBOT",
          "bot_id" => "B0GEM",
          "bot_profile" => %{"name" => "Gemini-Monoid"},
          "text" => "I am on the deploy failure; checking the migrate step."
        }),
        listed(ts(2), %{"text" => "thanks, I see exit 137 too"}),
        listed(ts(3), %{"user" => "U0ZHAO", "text" => "memory limit was lowered yesterday"})
      ]
    end

    defp history_json(%{content: content}) do
      [_frame, json] = String.split(content, "UNTRUSTED_SLACK_TRIAGE_THREAD_HISTORY_JSON=")
      Jason.decode!(json)
    end

    test "reads the thread once with the intake gate on or off and hands the history before the batch",
         %{connect: connect, handoff: handoff} do
      root = ts(0)
      owner = SystemsRuntime.Proc.self()

      # Slack also lists the batches' own messages; the history leaves them out.
      SlackApi.route("conversations.replies", fn _params ->
        {:ok,
         %{
           "messages" => thread_history(root) ++ [listed(ts(10)), listed(ts(11))],
           "next_cursor" => ""
         }}
      end)

      gate = fn request, _identity ->
        SystemsRuntime.Proc.send(owner, {:gate_context, request["recent_context"]})
        :investigate
      end

      for {target, gate} <- [{ts(10), gate}, {ts(11), nil}] do
        Repo.query!("DELETE FROM slack_group_triage_batches")
        before = length(SlackApi.calls("conversations.replies"))

        :ok =
          GroupTriage.Slack.observe_slack(
            connect,
            event(target, %{"thread_ts" => root, "text" => "who owns this?"})
          )

        assert [{batch_id, "applied"}] =
                 run(voice_port: RouterVoice, router_handoff: handoff, intake_gate: gate)

        assert length(SlackApi.calls("conversations.replies")) == before + 1
        assert_received {:handed, metadata, source_id, enqueue_opts}

        assert source_id ==
                 "im_provider:slack:#{connect["connect_id"]}:triage:#{batch_id}"

        assert Keyword.get(enqueue_opts, :assigned) == false
        assert Keyword.get(enqueue_opts, :knowledge_query) == "who owns this?"
        assert [delivery] = Keyword.fetch!(enqueue_opts, :pre_deliveries)

        assert %{source_message_id: history_id, role: "user"} = delivery
        assert history_id == source_id <> ":triage-thread-history"
        assert Map.keys(delivery) |> Enum.sort() == [:content, :role, :source_message_id]

        assert %{"channel_id" => @channel, "thread_ts" => ^root, "messages" => messages} =
                 history_json(delivery)

        # The second batch's history holds the first batch's message.
        earlier_batch = if target == ts(11), do: [{ts(10), "Lin"}], else: []

        assert Enum.map(messages, &{&1["ts"], &1["sender"]}) ==
                 [{root, "Gemini-Monoid"}, {ts(2), "Lin"}, {ts(3), "U0ZHAO"}] ++ earlier_batch

        refute Enum.any?(messages, &(&1["ts"] == target))
        refute Map.has_key?(metadata, "slack_thread_context")
        assert metadata["triage_contains_app"] == false

        # The gate, when on, judged the same messages the Router gets.
        if gate do
          assert_received {:gate_context, gate_context}
          assert Enum.map(gate_context, & &1["message_id"]) == Enum.map(messages, & &1["ts"])
        end
      end
    end

    test "a history sender with no name and an empty user id is named by its bot or app id",
         %{connect: connect, handoff: handoff} do
      root = ts(0)

      SlackApi.route("conversations.replies", fn _params ->
        {:ok,
         %{
           "messages" => [
             %{
               "type" => "message",
               "ts" => root,
               "user" => "",
               "bot_id" => "B0GEM",
               "text" => "alert"
             },
             %{
               "type" => "message",
               "ts" => ts(2),
               "app_id" => "A0APP",
               "text" => "deploy started"
             }
           ],
           "next_cursor" => ""
         }}
      end)

      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(10), %{"thread_ts" => root}))
      assert [{_id, "applied"}] = run(voice_port: RouterVoice, router_handoff: handoff)
      assert_received {:handed, _metadata, _source_id, enqueue_opts}
      assert [delivery] = Keyword.fetch!(enqueue_opts, :pre_deliveries)

      assert Enum.map(history_json(delivery)["messages"], & &1["sender"]) == [
               "B0GEM",
               "A0APP"
             ]
    end

    test "a thread the Router takes part in, or a root channel message, hands off without history",
         %{connect: connect, group: group, handoff: handoff} do
      root = ts(0)

      SlackApi.route("conversations.replies", fn _params ->
        {:ok, %{"messages" => thread_history(root), "next_cursor" => ""}}
      end)

      :ok =
        SalixStore.SlackRouterThreadParticipations.mark_participating(
          group,
          connect["connect_id"],
          "T0RD",
          "U0BOT",
          @channel,
          root
        )

      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(10), %{"thread_ts" => root}))
      assert [{_id, "applied"}] = run(voice_port: RouterVoice, router_handoff: handoff)
      assert_received {:handed, _metadata, _source_id, enqueue_opts}
      refute Keyword.has_key?(enqueue_opts, :pre_deliveries)

      Repo.query!("DELETE FROM slack_group_triage_batches")
      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(20)))
      assert [{_id, "applied"}] = run(voice_port: RouterVoice, router_handoff: handoff)
      assert_received {:handed, _metadata, _source_id, enqueue_opts}
      refute Keyword.has_key?(enqueue_opts, :pre_deliveries)

      # Without an intake gate neither hand-off read Slack history.
      assert SlackApi.calls("conversations.replies") == []
      assert SlackApi.calls("conversations.history") == []
    end

    defmodule LongThreadMirror do
      @moduledoc false
      # The first page only: the thread's start, never its newest replies.
      def replies(_scope, root_ts, _opts),
        do:
          {:ok,
           %{
             messages: [
               %{"type" => "message", "ts" => root_ts, "user" => "U0LIN", "text" => "start"}
             ],
             next_cursor: "c1",
             has_more?: true
           }}
    end

    test "a 68-message thread read over pages preserves its root plus newest 9 before a two-message batch; an unreadable thread hands off without history",
         %{connect: connect, handoff: handoff} do
      root = ts(0)

      history =
        for n <- 0..67 do
          if rem(n, 2) == 0,
            do:
              listed(ts(n), %{
                "user" => "U0GEMBOT",
                "bot_id" => "B0GEM",
                "bot_profile" => %{"name" => "Gemini-Monoid"},
                "text" => "step #{n} done"
              }),
            else: listed(ts(n), %{"text" => "reply #{n}"})
        end

      batch = [ts(68), ts(69)]

      # Slack pages the thread oldest first; the last page also lists the batch.
      SlackApi.route("conversations.replies", fn params ->
        case params["cursor"] do
          nil ->
            {:ok, %{"messages" => Enum.take(history, 30), "next_cursor" => "p2"}}

          "p2" ->
            {:ok, %{"messages" => Enum.slice(history, 30..59), "next_cursor" => "p3"}}

          "p3" ->
            {:ok,
             %{
               "messages" => Enum.drop(history, 60) ++ Enum.map(batch, &listed/1),
               "next_cursor" => ""
             }}
        end
      end)

      for message_ts <- batch,
          do:
            :ok =
              GroupTriage.Slack.observe_slack(connect, event(message_ts, %{"thread_ts" => root}))

      assert [{_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 router_handoff: handoff,
                 mirror_reader: LongThreadMirror
               )

      assert length(SlackApi.calls("conversations.replies")) == 3
      assert_received {:handed, _metadata, _source_id, enqueue_opts}
      assert [delivery] = Keyword.fetch!(enqueue_opts, :pre_deliveries)
      messages = history_json(delivery)["messages"]

      assert Enum.map(messages, & &1["ts"]) == [root | Enum.map(59..67, &ts/1)]
      assert MapSet.new(messages, & &1["sender"]) == MapSet.new(["Gemini-Monoid", "Lin"])

      # An unreadable thread: the hand-off goes on without history.
      Repo.query!("DELETE FROM slack_group_triage_batches")
      SlackApi.route("conversations.replies", fn _params -> {:error, "ratelimited"} end)
      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(70), %{"thread_ts" => root}))
      assert [{_id, "applied"}] = run(voice_port: RouterVoice, router_handoff: handoff)
      assert_received {:handed, _metadata, _source_id, enqueue_opts}
      refute Keyword.has_key?(enqueue_opts, :pre_deliveries)
    end

    test "Standard CFT :router routing: gate_opts, knowledge_query, and memory choice",
         %{connect: connect} do
      owner = SystemsRuntime.Proc.self()

      handoff = fn _group_id, content, metadata, _source_id, enqueue_opts ->
        SystemsRuntime.Proc.send(owner, {:handoff, content, metadata, enqueue_opts})
        {:ok, :queued}
      end

      gate = fn _request, _identity, gate_opts ->
        SystemsRuntime.Proc.send(owner, {:gate_opts, gate_opts})
        :investigate
      end

      bot_event =
        event(ts(85), %{
          "subtype" => "bot_message",
          "bot_id" => "B0ALERT",
          "bot_profile" => %{"name" => "AlertBot"},
          "text" => "Disk usage at 91%"
        })
        |> Map.delete("user")

      :ok = GroupTriage.Slack.observe_slack(connect, bot_event)

      assert [{_id, "applied"}] =
               run(voice_port: RouterVoice, router_handoff: handoff, intake_gate: gate)

      assert_received {:gate_opts, router_gate_opts}
      assert Keyword.get(router_gate_opts, :durable_memory?) == true
      assert_received {:handoff, router_content, router_meta, router_enqueue_opts}
      assert router_meta["triage_contains_app"] == true
      assert Keyword.get(router_enqueue_opts, :knowledge_query) == "Disk usage at 91%"
      assert router_content =~ "update memory"
    end

    test "mixed batch preserves directed_elsewhere across sender_names and annotates only the directed-elsewhere item",
         %{connect: connect} do
      owner = SystemsRuntime.Proc.self()

      handoff = fn _group_id, content, _metadata, _source_id, _enqueue_opts ->
        SystemsRuntime.Proc.send(owner, {:mixed_batch_content, content})
        {:ok, :queued}
      end

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(80), %{"text" => "General update: release window is Thursday"})
        )

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(81), %{"text" => "<@U_ALICE> please update the runbook"})
        )

      assert [{id, "applied"}] =
               run(voice_port: RouterVoice, router_handoff: handoff)

      assert_received {:mixed_batch_content, content}
      lines = String.split(content, "\n")

      normal_line = Enum.find(lines, &String.contains?(&1, "General update: release window"))
      directed_line = Enum.find(lines, &String.contains?(&1, "please update the runbook"))

      assert normal_line != nil
      refute normal_line =~ "[mentions another recipient; may be a quote]"
      assert directed_line =~ "[mentions another recipient; may be a quote]"

      assert [[messages_json]] =
               Repo.query!(
                 "SELECT messages_json FROM slack_group_triage_batches WHERE id = $1",
                 [id]
               ).rows

      assert [plain_stored, directed_stored] = messages_json
      refute Map.has_key?(plain_stored, "directed_elsewhere")
      assert directed_stored["directed_elsewhere"] == true
    end

    test "mixed batch and rich_text external mention keep directed_elsewhere in evaluator",
         %{connect: connect} do
      rich_text_event =
        event(ts(90), %{
          "text" => "please check the rollout",
          "blocks" => [
            %{
              "type" => "rich_text",
              "elements" => [
                %{
                  "type" => "rich_text_section",
                  "elements" => [
                    %{"type" => "user", "user_id" => "U_ALICE"},
                    %{"type" => "text", "text" => " please check the rollout"}
                  ]
                }
              ]
            }
          ]
        })

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(89), %{"text" => "release branch cut"})
        )

      :ok = GroupTriage.Slack.observe_slack(connect, rich_text_event)

      decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})
      assert [{_id, "applied"}] = run()
      assert_received {:evaluated, eval_request, _identity}
      assert [eval_plain, eval_directed] = eval_request["messages"]
      refute Map.has_key?(eval_plain, "directed_elsewhere")
      assert eval_directed["directed_elsewhere"] == true
    end

    test "history over 12,000 bytes keeps its newest messages; one message over the cap gives none" do
      batch = %{
        tenant_id: "tnt_x",
        connect_id: "con_x",
        chat_id: @channel,
        thread_key: "1795080000.000100",
        messages_json: []
      }

      connect = %{"workspace_id" => "T0RD"}

      # JSON escapes each quote twice: about 2 KB per message once encoded.
      context =
        for n <- 1..10,
            do: %{
              "message_id" => "1795080000.0001#{n + 10}",
              "sender_id" => "U0LIN",
              "sender_name" => "Lin",
              "sent_at_ms" => n,
              "text" => String.duplicate("\"", 500)
            }

      delivery = GroupTriage.Slack.router_thread_pre_delivery(batch, connect, context, "src")
      assert byte_size(Jason.encode!(delivery)) <= 12_000
      kept = Enum.map(history_json(delivery)["messages"], & &1["sent_at_ms"])
      assert kept != [] and kept == Enum.to_list((11 - length(kept))..10)
      assert length(kept) < 10

      huge = [%{hd(context) | "text" => String.duplicate("\"", 4_000)}]
      assert GroupTriage.Slack.router_thread_pre_delivery(batch, connect, huge, "src") == nil
      assert GroupTriage.Slack.router_thread_pre_delivery(batch, connect, [], "src") == nil
    end

    test "history over 12,000 bytes drops oldest non-root first and keeps root with newest tail" do
      root_ts = "1795080000.000100"

      batch = %{
        tenant_id: "tnt_root_cap",
        connect_id: "con_root_cap",
        chat_id: @channel,
        thread_key: root_ts,
        messages_json: []
      }

      connect = %{"workspace_id" => "T0RD"}

      root_msg = %{
        "message_id" => root_ts,
        "sender_id" => "U_ALICE",
        "sender_name" => "Alice",
        "sent_at_ms" => 1,
        "text" => "ROOT_INCIDENT " <> String.duplicate("\"", 400)
      }

      replies =
        for n <- 2..10 do
          %{
            "message_id" => "1795080000.0001#{n + 10}",
            "sender_id" => "U_BOB",
            "sender_name" => "Bob",
            "sent_at_ms" => n,
            "text" => "reply #{n} " <> String.duplicate("\"", 500)
          }
        end

      delivery =
        GroupTriage.Slack.router_thread_pre_delivery(batch, connect, [root_msg | replies], "src")

      assert byte_size(Jason.encode!(delivery)) <= 12_000
      msgs = history_json(delivery)["messages"]
      assert hd(msgs)["ts"] == root_ts
      assert List.last(msgs)["sent_at_ms"] == 10
      assert length(msgs) < 10

      huge_root = %{root_msg | "text" => String.duplicate("\"", 4_000)}

      assert GroupTriage.Slack.router_thread_pre_delivery(batch, connect, [huge_root], "src") ==
               nil

      # Huge root + short reply: drop oversized root and keep usable short reply instead of nil.
      short_reply = %{
        "message_id" => "1795080000.000199",
        "sender_id" => "U_BOB",
        "sender_name" => "Bob",
        "sent_at_ms" => 99,
        "text" => "short usable reply"
      }

      tail_delivery =
        GroupTriage.Slack.router_thread_pre_delivery(
          batch,
          connect,
          [huge_root, short_reply],
          "src"
        )

      assert tail_delivery != nil
      assert [kept_reply] = history_json(tail_delivery)["messages"]
      assert kept_reply["ts"] == "1795080000.000199"
      assert kept_reply["text"] == "short usable reply"
    end

    test "mention expansion skips name==uid and falls back to raw text rather than crowding out the latest request in router_content",
         %{connect: connect, tenant: tenant} do
      GroupTriage.Slack.clear_user_name_cache()
      on_exit(fn -> GroupTriage.Slack.clear_user_name_cache() end)

      long_name = "Alice " <> String.duplicate("a", 58)
      GroupTriage.Slack.put_cached_user_name(tenant, "T0RD", "U0ALICE", long_name)
      GroupTriage.Slack.put_cached_user_name(tenant, "T0RD", "U0SELFID", "U0SELFID")

      # sender_name == sender_id must not shadow cached real name or render @U0SELFID (<@U0SELFID>).
      batch_stub = %{
        tenant_id: tenant,
        connect_id: connect["connect_id"],
        messages_json: [%{"sender_id" => "U0ALICE", "sender_name" => "U0ALICE"}]
      }

      formatted =
        GroupTriage.Slack.format_display_text(
          batch_stub,
          connect,
          "hi <@U0ALICE> and <@U0SELFID>",
          []
        )

      assert formatted == "hi @#{long_name} (<@U0ALICE>) and <@U0SELFID>"

      # Earlier message has 120 cached mentions (raw ~1.4 KB, expanded ~9.4 KB > 8 KB prompt budget);
      # latest short request must survive intact inside router_content within @max_prompt_bytes.
      owner = SystemsRuntime.Proc.self()

      handoff = fn _group, content, _metadata, _source_id, _enqueue_opts ->
        SystemsRuntime.Proc.send(owner, {:handed_budget, content})
        {:ok, :queued}
      end

      mention_flood = String.duplicate("<@U0ALICE> ", 120)
      latest_ask = "please check prod 502 right now"

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(1), %{"text" => mention_flood})
        )

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(2), %{"text" => latest_ask})
        )

      assert [{_id, "applied"}] = run(voice_port: RouterVoice, router_handoff: handoff)
      assert_received {:handed_budget, content}
      assert byte_size(content) <= 8_000
      assert content =~ latest_ask
      assert content =~ "<@U0ALICE>"
      refute content =~ "@#{long_name} (<@U0ALICE>)"
    end

    test "display-only mention resolution uses same-tenant workspace cache without users.info or mutating stored/query/current? text",
         %{connect: connect, tenant: tenant, router: router} do
      GroupTriage.Slack.clear_user_name_cache()
      on_exit(fn -> GroupTriage.Slack.clear_user_name_cache() end)

      long_dirty_name = "Alice\n\t\x00  " <> String.duplicate("x", 80)
      GroupTriage.Slack.put_cached_user_name(tenant, "T0RD", "U0ALICE", long_dirty_name)
      GroupTriage.Slack.put_cached_user_name(tenant, "T_OTHER_WS", "U0CROSSWS", "OtherWsUser")
      GroupTriage.Slack.put_cached_user_name("tnt_other", "T0RD", "U0CROSSTNT", "OtherTenantUser")

      root = ts(0)
      target = ts(10)
      owner = SystemsRuntime.Proc.self()

      handoff = fn _group, content, _metadata, _source_id, enqueue_opts ->
        SystemsRuntime.Proc.send(owner, {:handed_display, content, enqueue_opts})
        {:ok, :queued}
      end

      raw_target_text =
        "cc <@U0ALICE|old> <@U0BOB> <@U0CROSSWS> <@U0CROSSTNT> <@U0MISS>"

      SlackApi.route("conversations.replies", fn _params ->
        {:ok,
         %{
           "messages" => [
             listed(root, %{
               "user" => "U0BOB",
               "user_profile" => %{"display_name" => "Bob"},
               "text" => "asking <@U0ALICE> and <@U0CROSSWS>"
             }),
             listed(target, %{"user" => "U0LIN", "text" => raw_target_text})
           ],
           "next_cursor" => ""
         }}
      end)

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(target, %{"thread_ts" => root, "text" => raw_target_text})
        )

      users_info_before = length(SlackApi.calls("users.info"))

      assert [{batch_id, "applied"}] =
               run(voice_port: RouterVoice, router_handoff: handoff)

      # Only sender_names for U0LIN (the batch sender) may call users.info; none for mentioned users.
      mentioned_calls =
        SlackApi.calls("users.info")
        |> Enum.drop(users_info_before)
        |> Enum.map(& &1["user"])

      refute "U0ALICE" in mentioned_calls
      refute "U0BOB" in mentioned_calls
      refute "U0CROSSWS" in mentioned_calls
      refute "U0CROSSTNT" in mentioned_calls
      refute "U0MISS" in mentioned_calls

      assert_received {:handed_display, content, enqueue_opts}
      expected_alice = String.slice("Alice " <> String.duplicate("x", 80), 0, 64)

      # Router content resolves same-tenant cached U0ALICE & recent_context U0BOB,
      # leaves cross-workspace / cross-tenant / miss untouched.
      assert content =~ "@#{expected_alice} (<@U0ALICE>)"
      assert content =~ "@Bob (<@U0BOB>)"
      assert content =~ "<@U0CROSSWS>"
      refute content =~ "OtherWsUser"
      assert content =~ "<@U0CROSSTNT>"
      refute content =~ "OtherTenantUser"
      assert content =~ "<@U0MISS>"

      # Knowledge query stays raw (unformatted).
      assert Keyword.get(enqueue_opts, :knowledge_query) == raw_target_text

      # Thread history pre-delivery also resolves mentions at display time only.
      assert [delivery] = Keyword.fetch!(enqueue_opts, :pre_deliveries)
      [root_hist] = history_json(delivery)["messages"]
      assert root_hist["text"] == "asking @#{expected_alice} (<@U0ALICE>) and <@U0CROSSWS>"

      # Stored batch messages_json keeps raw text unchanged, so current?/3 re-read matches.
      assert [[stored_messages]] =
               Repo.query!(
                 "SELECT messages_json FROM slack_group_triage_batches WHERE id = $1",
                 [batch_id]
               ).rows

      assert hd(stored_messages)["text"] == raw_target_text

      batch_struct = %{
        tenant_id: tenant,
        router_agent_id: router,
        connect_id: connect["connect_id"],
        chat_id: @channel,
        thread_key: root,
        target_message_id: target,
        message_ids: [target],
        messages_json: stored_messages
      }

      assert GroupTriage.Slack.current?(batch_struct, connect, provider_call: &SlackApi.call/5)
    end

    test "router_content combines directed_elsewhere, cached mentions, and role-specific footer within 8,000 B budget",
         %{connect: connect, tenant: tenant} do
      GroupTriage.Slack.clear_user_name_cache()
      on_exit(fn -> GroupTriage.Slack.clear_user_name_cache() end)

      GroupTriage.Slack.put_cached_user_name(tenant, "T0RD", "U0ALICE", "Alice Chen")
      owner = SystemsRuntime.Proc.self()

      handoff = fn _group, content, _metadata, _source_id, _enqueue_opts ->
        SystemsRuntime.Proc.send(owner, {:combined_router_content, content})
        {:ok, :queued}
      end

      # Within budget: directed_elsewhere tag combines with cached mention expansion and role footer.
      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(93), %{"text" => "<@U0ALICE> please check staging 503"})
        )

      assert [{_id, "applied"}] = run(voice_port: RouterVoice, router_handoff: handoff)
      assert_received {:combined_router_content, fit_content}
      assert byte_size(fit_content) <= 8_000
      assert fit_content =~ "@Alice Chen (<@U0ALICE>)"
      assert fit_content =~ "please check staging 503"

      # Over 8,000 B budget: truncates earlier filler while preserving target within budget.
      Repo.query!("DELETE FROM slack_group_triage_batches")

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(94), %{"text" => "filler-1 " <> String.duplicate("z", 3_900)})
        )

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(95), %{"text" => "filler-2 " <> String.duplicate("z", 3_900)})
        )

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(96), %{"text" => "<@U0ALICE> please check staging 503"})
        )

      assert [{_id, "applied"}] = run(voice_port: RouterVoice, router_handoff: handoff)
      assert_received {:combined_router_content, trimmed_content}
      assert byte_size(trimmed_content) <= 8_000
      assert trimmed_content =~ "please check staging 503"
      refute trimmed_content =~ "filler-1 "
    end

    test "observe_slack preserves valid file id for file_share and image-only messages without storing urls",
         %{connect: connect} do
      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(100), %{
            "subtype" => "file_share",
            "text" => "check this error",
            "files" => [
              %{
                "id" => "F099IMG1",
                "name" => "err.png",
                "mimetype" => "image/png",
                "url_private_download" => "https://files.slack.com/files-pri/T1-F099IMG1/err.png"
              },
              %{
                "id" => "bad/id with spaces",
                "name" => "notes.txt",
                "mimetype" => "text/plain"
              }
            ]
          })
        )

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(101), %{
            "text" => "",
            "files" => [%{"id" => "F099IMG2", "name" => "pure.png", "mimetype" => "image/png"}]
          })
        )

      {:ok, [batch]} =
        SalixStore.SlackGroupTriage.claim_due_batches("holder", 10,
          now: DateTime.add(SystemsClock.utc_now(), 120, :second)
        )

      assert [msg1, msg2] = batch.messages_json

      assert msg1["file_attachments"] == [
               %{"id" => "F099IMG1", "name" => "err.png", "kind" => "image"},
               %{"name" => "notes.txt", "kind" => "text"}
             ]

      assert msg2["file_attachments"] == [
               %{"id" => "F099IMG2", "name" => "pure.png", "kind" => "image"}
             ]
    end

    test "CMFT :router hand_to_router passes lazy attachments and makes zero files.info calls on silent batches",
         %{connect: connect} do
      owner = SystemsRuntime.Proc.self()

      SlackApi.route("files.info", fn params ->
        SystemsRuntime.Proc.send(owner, {:files_info_called, params["file"]})

        {:ok,
         %{
           "id" => params["file"],
           "name" => "err.png",
           "mimetype" => "image/png",
           "size" => 42,
           "url_private_download" => "https://files.slack.com/files-pri/T1-F0LAZY1/err.png"
         }}
      end)

      # 1. Silent batch: intake gate silences -> zero files.info calls.
      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(110), %{
            "subtype" => "file_share",
            "text" => "meme",
            "files" => [%{"id" => "F0SILENT1", "name" => "meme.png", "mimetype" => "image/png"}]
          })
        )

      handoff = fn _group, _content, _metadata, _source_id, enqueue_opts ->
        SystemsRuntime.Proc.send(
          owner,
          {:router_attachments, Keyword.get(enqueue_opts, :attachments)}
        )

        {:ok, :queued}
      end

      assert [{_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 intake_gate: fn _, _ -> {:silence, "ambient_chatter"} end,
                 router_handoff: handoff
               )

      refute_received {:files_info_called, _}
      refute_received {:router_attachments, _}

      # 2. Actionable batch: attachments descriptor passed lazily; files.info only runs inside to_blob.
      Repo.query!("DELETE FROM slack_group_triage_batches")

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(111), %{
            "subtype" => "file_share",
            "text" => "staging 502 screenshot",
            "files" => [%{"id" => "F0LAZY1", "name" => "err.png", "mimetype" => "image/png"}]
          })
        )

      streamer = fn agent_id, _connect, url ->
        SystemsRuntime.Proc.send(owner, {:streamed, agent_id, url})
        {:ok, %{"key" => "blob_key_1", "sha256" => "abc", "size" => 42}}
      end

      assert [{_id, "applied"}] =
               run(
                 voice_port: RouterVoice,
                 router_handoff: handoff,
                 file_streamer: streamer
               )

      assert_received {:router_attachments, [descriptor]}
      # Lazy: files.info has not been called yet during hand_to_router.
      refute_received {:files_info_called, _}
      assert descriptor["provider"] == "slack"
      assert descriptor["file_name"] == "err.png"
      assert String.starts_with?(descriptor["path"], "/slack/attachments/")
      assert String.ends_with?(descriptor["path"], "-err.png")

      assert {:ok, staged} = descriptor["to_blob"].("agt_router")
      assert_received {:files_info_called, "F0LAZY1"}

      assert_received {:streamed, "agt_router",
                       "https://files.slack.com/files-pri/T1-F0LAZY1/err.png"}

      assert staged.ref == %{"key" => "blob_key_1", "sha256" => "abc", "size" => 42}
      assert staged.file_name == "err.png"
      assert staged.mime_type == "image/png"
      assert staged.size == 42
    end

    test "CMFT :router thread hand-off includes root attachments, deduplicates, caps at 10, and handles stage errors",
         %{connect: connect} do
      owner = SystemsRuntime.Proc.self()
      root = ts(120)

      SlackApi.route("conversations.replies", fn _params ->
        {:ok,
         %{
           "messages" => [
             %{
               "ts" => root,
               "user" => "U0ALICE",
               "text" => "root report",
               "files" => [
                 %{"id" => "F0DUP", "name" => "dup.png", "mimetype" => "image/png"},
                 %{"id" => "F0ROOT1", "name" => "root.png", "mimetype" => "image/png"},
                 %{"name" => "legacy_no_id.png", "mimetype" => "image/png"}
               ]
             },
             %{
               "ts" => ts(121),
               "user" => "U0BOB",
               "text" => "middle reply",
               "files" => [
                 %{"id" => "F0NONROOT", "name" => "ignored_mid.png", "mimetype" => "image/png"}
               ]
             }
           ],
           "next_cursor" => ""
         }}
      end)

      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(122), %{
            "thread_ts" => root,
            "text" => "follow up with files",
            "files" => [
              %{"id" => "F0DUP", "name" => "dup.png", "mimetype" => "image/png"},
              %{"id" => "F0EXT", "name" => "ext.png", "mimetype" => "image/png"},
              %{"id" => "F0NOURL", "name" => "nourl.png", "mimetype" => "image/png"},
              %{"id" => "F0BIG", "name" => "big.bin", "mimetype" => "application/octet-stream"},
              %{"id" => "F0ERR", "name" => "err.png", "mimetype" => "image/png"},
              %{"id" => "F0BADSHAPE", "name" => "bad.png", "mimetype" => "image/png"},
              %{"id" => "F0EXTRA7", "name" => "f7.png", "mimetype" => "image/png"},
              %{"id" => "F0EXTRA8", "name" => "f8.png", "mimetype" => "image/png"},
              %{"id" => "F0EXTRA9", "name" => "f9.png", "mimetype" => "image/png"},
              %{"id" => "F0EXTRA10", "name" => "f10.png", "mimetype" => "image/png"}
            ]
          })
        )

      SlackApi.route("files.info", fn %{"file" => fid} ->
        case fid do
          "F0EXT" ->
            {:ok,
             %{
               "id" => "F0EXT",
               "name" => "ext.png",
               "is_external" => true,
               "url_private_download" => "https://external.example/ext.png"
             }}

          "F0NOURL" ->
            {:ok, %{"id" => "F0NOURL", "name" => "nourl.png"}}

          "F0BIG" ->
            {:ok,
             %{
               "id" => "F0BIG",
               "name" => "big.bin",
               "size" => SalixIM.SlackFiles.max_bytes() + 1,
               "url_private_download" => "https://files.slack.com/files-pri/T1-F0BIG/big.bin"
             }}

          "F0ERR" ->
            {:error, "file_not_found"}

          "F0BADSHAPE" ->
            {:ok, "not_a_map"}

          other ->
            {:ok,
             %{
               "id" => other,
               "name" => "#{other}.png",
               "mimetype" => "image/png",
               "size" => 10,
               "url_private_download" => "https://files.slack.com/files-pri/T1-#{other}/f.png"
             }}
        end
      end)

      handoff = fn _group, _content, _metadata, _source_id, enqueue_opts ->
        SystemsRuntime.Proc.send(
          owner,
          {:thread_attachments, Keyword.get(enqueue_opts, :attachments)}
        )

        {:ok, :queued}
      end

      assert [{_id, "applied"}] = run(voice_port: RouterVoice, router_handoff: handoff)
      assert_received {:thread_attachments, attachments}

      # 10 batch files fill the cap of 10 (root file F0ROOT1 is beyond cap, non-root F0NONROOT ignored).
      assert length(attachments) == 10
      names = Enum.map(attachments, & &1["file_name"])
      assert Enum.count(names, &(&1 == "dup.png")) == 1
      refute "ignored_mid.png" in names
      refute "legacy_no_id.png" in names

      by_name = Map.new(attachments, &{&1["file_name"], &1})
      assert {:error, :missing_download_url} = by_name["ext.png"]["to_blob"].("agt_1")
      assert {:error, :missing_download_url} = by_name["nourl.png"]["to_blob"].("agt_1")
      assert {:error, {:size_limit, _, _}} = by_name["big.bin"]["to_blob"].("agt_1")
      assert {:error, "file_not_found"} = by_name["err.png"]["to_blob"].("agt_1")
      assert {:error, :invalid_file_info} = by_name["bad.png"]["to_blob"].("agt_1")

      # When batch has < 10 files, root file IS included (and deduplicated against batch).
      batch_with_room = %{
        tenant_id: connect["tenant_id"],
        router_agent_id: "agt_router",
        connect_id: connect["connect_id"],
        chat_id: @channel,
        thread_key: root,
        messages_json: [
          %{
            "message_id" => ts(123),
            "file_attachments" => [
              %{"id" => "F0DUP", "name" => "dup.png", "kind" => "image"},
              %{"name" => "legacy_only.png", "kind" => "image"}
            ]
          }
        ]
      }

      recent = [
        %{
          "message_id" => root,
          "file_attachments" => [
            %{"id" => "F0DUP", "name" => "dup.png", "kind" => "image"},
            %{"id" => "F0ROOT1", "name" => "root.png", "kind" => "image"}
          ]
        },
        %{
          "message_id" => ts(121),
          "file_attachments" => [
            %{"id" => "F0NONROOT", "name" => "mid.png", "kind" => "image"}
          ]
        }
      ]

      room_attachments =
        GroupTriage.Slack.router_attachments(batch_with_room, connect, recent, [])

      assert Enum.map(room_attachments, & &1["file_name"]) == ["dup.png", "root.png"]

      # Missing bot_token without :provider_call returns :missing_provider_credential.
      no_token_connect = Map.put(connect, "bot_token", "")

      [no_tok_att] =
        GroupTriage.Slack.router_attachments(batch_with_room, no_token_connect, [], [])

      assert {:error, :missing_provider_credential} = no_tok_att["to_blob"].("agt_1")
    end
  end

  ## Outside chats

  defmodule OwnerAlertsSpy do
    @moduledoc false
    def owner_alert(group_id, kind, ref, facts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_owner),
        {:owner_alert, group_id, kind, ref, facts}
      )

      :ok
    end
  end

  @other_channel "C0OTHERRD"

  defp add_channel(ctx, chat_id) do
    {:ok, _chat} =
      Store.add_or_enable_chat(%{
        tenant_id: ctx.tenant,
        provider: "slack",
        connect_id: ctx.connect["connect_id"],
        group_id: ctx.group,
        chat_id: chat_id,
        chat_name: "customer"
      })
  end

  # What the model would keep of the message: the fact it states, grounded on it.
  defp keeps(target, value),
    do:
      decide(%{
        "kind" => "silence",
        "reason_code" => "no_useful_addition",
        "context_candidates" => [
          %{
            "kind" => "project_fact",
            "subject" => "order 20261",
            "value" => value,
            "confidence" => "explicit",
            "source_message_ids" => [target]
          }
        ]
      })

  defp kept_values,
    do:
      Repo.query!("SELECT payload->>'value' FROM triage_context_entries ORDER BY 1").rows
      |> List.flatten()

  for {audience, info} <- [
        {"outside", {:ok, %{"is_shared" => true, "is_ext_shared" => true}}},
        {"unknown", {:error, "ratelimited"}}
      ] do
    @info info

    test "#{audience} channels A and B: a fact A states about an order reaches neither B nor the workspace",
         ctx do
      Repo.query!("DELETE FROM triage_context_entries")
      add_channel(ctx, @other_channel)
      project = "prj_ab_#{SystemsRuntime.Proc.unique_integer([:positive])}"
      knowledge = [knowledge_scope: {:ok, %{project_id: project, agent_id: "agt_ab"}}]

      # Control: the same fact stated inside is kept, and read back.
      inside = ts(0)
      :ok = GroupTriage.Slack.observe_slack(ctx.connect, event(inside))
      keeps(inside, "refund approved inside")
      assert [{_id, "applied"}] = run(knowledge)
      assert_received {:evaluated, _request, _identity}
      assert kept_values() == ["refund approved inside"]

      SlackApi.route("conversations.info", fn _ -> @info end)

      a = ts(60)

      :ok =
        GroupTriage.Slack.observe_slack(
          ctx.connect,
          event(a, %{"text" => "order 20261: my key leaked, account lin@example.com"})
        )

      keeps(a, "key leaked, account lin@example.com")
      assert [{_id, "applied"}] = run(knowledge)
      assert_received {:evaluated, from_a, _identity}
      refute Map.has_key?(from_a, "team_knowledge")

      b = ts(120)

      :ok =
        GroupTriage.Slack.observe_slack(
          ctx.connect,
          event(b, %{"channel" => @other_channel, "text" => "what happened to order 20261?"})
        )

      decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})
      assert [{_id, "applied"}] = run(knowledge)
      assert_received {:evaluated, from_b, _identity}
      refute Map.has_key?(from_b, "team_knowledge")
      refute inspect(from_b) =~ "lin@example.com"
      refute inspect(from_b) =~ "refund approved inside"

      assert kept_values() == ["refund approved inside"]
    end

    test "#{audience} channel: the shared Router gets neither the batch nor a knowledge query",
         %{connect: connect} do
      owner = SystemsRuntime.Proc.self()
      SlackApi.route("conversations.info", fn _ -> @info end)
      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(0)))

      handoff = fn _group, _content, _metadata, _source, enqueue_opts ->
        SystemsRuntime.Proc.send(owner, {:handed_off, enqueue_opts})
        {:ok, :queued}
      end

      gate = fn _request, _opts ->
        SystemsRuntime.Proc.send(owner, :gate_called)
        :pass
      end

      assert [{_id, "stale"}] =
               run(voice_port: RouterVoice, router_handoff: handoff, intake_gate: gate)

      assert [["", _ids, "stale", "audience_changed", nil]] = batches()
      refute_received {:handed_off, _opts}
      refute_received :gate_called
      refute_received {:evaluated, _request, _identity}
    end
  end

  test "a channel that lets outside people in after the evaluation keeps nothing of the batch",
       %{connect: connect} do
    Repo.query!("DELETE FROM triage_context_entries")
    project = "prj_turn_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    target = ts(0)
    :ok = GroupTriage.Slack.observe_slack(connect, event(target))
    keeps(target, "internal fact")

    # The first read, before the evaluation, says internal; every later one shared.
    SlackApi.route("conversations.info", fn _ ->
      earlier = length(SlackApi.calls("conversations.info"))
      {:ok, %{"is_shared" => earlier > 1, "is_ext_shared" => earlier > 1}}
    end)

    assert [{_id, "applied"}] =
             run(knowledge_scope: {:ok, %{project_id: project, agent_id: "agt_turn"}})

    assert_received {:evaluated, _request, _identity}
    assert kept_values() == []
  end

  ## Checks that call no model

  test "a batch of emoji only calls neither the gate nor the evaluator", %{
    connect: connect
  } do
    owner = SystemsRuntime.Proc.self()

    gate = fn _request, _opts ->
      SystemsRuntime.Proc.send(owner, :gate_called)
      :pass
    end

    handoff = fn _group, _content, _metadata, _source, _opts ->
      SystemsRuntime.Proc.send(owner, :handed_off)
      {:ok, :queued}
    end

    decide(%{"kind" => "reply", "text" => "hi"})

    for voice <- [[], [voice_port: RouterVoice, router_handoff: handoff]] do
      Repo.query!("DELETE FROM slack_group_triage_batches")
      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(1), %{"text" => "👍🏽 🎉 :tada:"}))
      assert [{_id, "applied"}] = run([intake_gate: gate] ++ voice)
    end

    refute_received :gate_called
    refute_received :handed_off
    refute_received {:evaluated, _request, _identity}
    assert SlackApi.calls("chat.postMessage") == []

    # Words, numbers and punctuation are content, with an emoji or not.
    for {text, n} <- Enum.with_index(["500", "?", "down 🔥", "掉线"]) do
      Repo.query!("DELETE FROM slack_group_triage_batches")
      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(10 + n), %{"text" => text}))
      run(intake_gate: gate)
      assert_received :gate_called
    end
  end

  defp alert(offset, text),
    do:
      event(ts(offset), %{"subtype" => "bot_message", "bot_id" => "B0PAGER", "text" => text})
      |> Map.delete("user")

  test "an alert channel is evaluated up to its limit; a person in the batch lifts it", %{
    connect: connect
  } do
    owner = SystemsRuntime.Proc.self()

    gate = fn _request, _opts ->
      SystemsRuntime.Proc.send(owner, :gate_called)
      :pass
    end

    limited = [intake_gate: gate, operator_bot_wake_limit: 2]
    decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})

    # Nothing to judge, so nothing spent of the limit.
    for n <- 0..3 do
      :ok = GroupTriage.Slack.observe_slack(connect, alert(n, ":white_check_mark:"))
      assert [{_id, "applied"}] = run(limited)
    end

    refute_received :gate_called

    # Silence after an evaluation spends it as an answer would.
    for n <- 10..11 do
      :ok = GroupTriage.Slack.observe_slack(connect, alert(n, "api 5xx > 5%"))
      assert [{_id, "applied"}] = run(limited)
      assert_received :gate_called
      assert_received {:evaluated, _request, _identity}
    end

    :ok = GroupTriage.Slack.observe_slack(connect, alert(12, "api 5xx > 6%"))
    assert [{_id, "applied"}] = run(limited)
    assert ["", _ids, "applied", "bot_rate_limited", nil] = List.last(batches())
    refute_received :gate_called
    refute_received {:evaluated, _request, _identity}

    # A person asks about the next one.
    :ok = GroupTriage.Slack.observe_slack(connect, alert(20, "api 5xx > 7%"))
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(21), %{"text" => "who is on this?"}))
    assert [{_id, "applied"}] = run(limited)
    assert_received :gate_called
    assert_received {:evaluated, _request, _identity}

    # Past the window an alert is evaluated again.
    :ok = GroupTriage.Slack.observe_slack(connect, alert(30, "api 5xx > 8%"))
    later = DateTime.add(SystemsClock.utc_now(), 700, :second)
    assert [{_id, _state}] = run([now: later] ++ limited)
    assert_received :gate_called
  end

  test "an outside or unreadable channel's bots reach no model", %{connect: connect} do
    owner = SystemsRuntime.Proc.self()

    gate = fn _request, _opts ->
      SystemsRuntime.Proc.send(owner, :gate_called)
      :pass
    end

    for {info, n} <-
          Enum.with_index([
            {:ok, %{"is_shared" => true, "is_ext_shared" => true}},
            {:error, "ratelimited"}
          ]) do
      Repo.query!("DELETE FROM slack_group_triage_batches")
      SlackApi.route("conversations.info", fn _ -> info end)
      :ok = GroupTriage.Slack.observe_slack(connect, alert(n, "api 5xx > 5%"))
      assert [{_id, "applied"}] = run(intake_gate: gate)
      assert [["", _ids, "applied", "no_useful_addition", nil]] = batches()
    end

    refute_received :gate_called
    refute_received {:evaluated, _request, _identity}
  end

  test "a Group that cannot pay for the gate gets no dearer step, and no retry", %{
    connect: connect
  } do
    owner = SystemsRuntime.Proc.self()

    handoff = fn _group, _content, _metadata, _source, _opts ->
      SystemsRuntime.Proc.send(owner, :handed_off)
      {:ok, :queued}
    end

    decide(%{"kind" => "reply", "text" => "hi"})
    broke = [intake_gate: fn _request, _opts -> :billing_unavailable end]

    for {voice, n} <-
          Enum.with_index([[], [voice_port: RouterVoice, router_handoff: handoff]]) do
      Repo.query!("DELETE FROM slack_group_triage_batches")
      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(n)))
      assert [{_id, "applied"}] = run(broke ++ voice)
      assert [["", _ids, "applied", "billing_unavailable", nil]] = batches()
    end

    refute_received :handed_off
    refute_received {:evaluated, _request, _identity}
    assert SlackApi.calls("chat.postMessage") == []
  end

  test "outside batches past the Group's limit reach no model; its owners get the counts without content",
       %{connect: connect, group: group} do
    owner = SystemsRuntime.Proc.self()
    previous = SystemsRuntime.get_env(:salix_agent, :owner_alerts)
    SystemsRuntime.put_env(:salix_agent, :owner_alerts, OwnerAlertsSpy)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :owner_alerts, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :owner_alerts)
    end)

    shared()
    decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})

    gate = fn _request, _opts ->
      SystemsRuntime.Proc.send(owner, :gate_called)
      :pass
    end

    for n <- 1..4 do
      :ok =
        GroupTriage.Slack.observe_slack(
          connect,
          event(ts(n), %{
            "thread_ts" => ts(0, n),
            "text" => "order 2026#{n} still fails, lin@example.com"
          })
        )
    end

    burst = [intake_gate: gate, external_burst: [limit: 1]]
    assert Enum.frequencies_by(run(burst), &elem(&1, 1)) == %{"applied" => 1, "retry" => 3}
    assert_received :gate_called
    assert_received {:evaluated, _request, _identity}
    refute_received :gate_called
    refute_received {:evaluated, _request, _identity}

    # Each that waits is told at once: no later batch is needed for that.
    for _ <- 1..3 do
      assert_received {:owner_alert, ^group, "external_message_burst", "group_triage", facts}
      assert facts == %{"deferred" => 1, "limit" => 1, "window_seconds" => 60}
    end

    refute_received {:owner_alert, _, _, _, _}

    # Their leases lapse and they come back: one is taken, the others are let go.
    later = DateTime.add(SystemsClock.utc_now(), 190, :second)
    results = run([now: later] ++ burst)
    assert Enum.frequencies_by(results, &elem(&1, 1)) == %{"applied" => 1, "stale" => 2}

    for _ <- 1..2 do
      assert_received {:owner_alert, ^group, "external_message_burst", "group_triage", facts}
      assert facts == %{"shed" => 1, "limit" => 1, "window_seconds" => 60}
    end

    refute_received {:owner_alert, _, _, _, _}

    # An internal channel has no such limit.
    internal()
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(400)))
    assert [{_id, "applied"}] = run([now: DateTime.add(later, 1, :second)] ++ burst)
    assert Enum.any?(batches(), &match?([_, _, "stale", "external_burst_shed", nil], &1))
  end

  defmodule OwnerAlertsDown do
    @moduledoc false
    def owner_alert(_group_id, _kind, _ref, _facts), do: raise("database unavailable")
  end

  test "a backlogged outside batch waits before it is let go, and is let go only once that is told",
       %{connect: connect, group: group} do
    previous = SystemsRuntime.get_env(:salix_agent, :owner_alerts)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :owner_alerts, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :owner_alerts)
    end)

    SystemsRuntime.put_env(:salix_agent, :owner_alerts, OwnerAlertsSpy)
    shared()
    decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(0)))

    at = fn seconds, opts ->
      run([now: DateTime.add(SystemsClock.utc_now(), seconds, :second)] ++ opts)
    end

    full = [external_burst: [limit: 0]]

    # First claimed 200 s after it was written: its age sheds nothing.
    assert [{id, "retry"}] = at.(200, full)
    assert_received {:owner_alert, ^group, _, _, %{"deferred" => 1}}

    # Still no place, and the loss cannot be recorded: it is kept.
    SystemsRuntime.put_env(:salix_agent, :owner_alerts, OwnerAlertsDown)
    assert [{^id, "retry"}] = at.(330, full)

    SystemsRuntime.put_env(:salix_agent, :owner_alerts, OwnerAlertsSpy)
    assert [{^id, "stale"}] = at.(460, full)
    assert_received {:owner_alert, ^group, _, _, %{"shed" => 1}}
    refute_received {:evaluated, _request, _identity}

    # One that waited past the evaluation's own age limit is still evaluated.
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(1)))
    assert [{waited, "retry"}] = at.(200, full)
    assert [{^waited, "applied"}] = at.(330, [])
    assert_received {:evaluated, _request, _identity}
  end

  defmodule UnstoredOutcome do
    @moduledoc false
    # Claims as the store does, and loses each outcome before it is stored.
    defdelegate claim_due_batches(holder, limit, opts), to: SalixStore.SlackGroupTriage
    defdelegate take_investigations(limit, opts), to: SalixStore.SlackGroupTriage
    def complete_batch(_id, _holder, _outcome, _opts), do: {:error, :unavailable}
  end

  defp alerts_to_test do
    previous = SystemsRuntime.get_env(:salix_agent, :owner_alerts)
    SystemsRuntime.put_env(:salix_agent, :owner_alerts, OwnerAlertsSpy)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :owner_alerts, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :owner_alerts)
    end)
  end

  defp run_at(seconds, opts),
    do: run([now: DateTime.add(SystemsClock.utc_now(), seconds, :second)] ++ opts)

  test "a batch let go is let go once, though its outcome is not stored and a place is free later",
       %{connect: connect, group: group} do
    alerts_to_test()
    shared()
    decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(0)))
    full = [external_burst: [limit: 0]]

    assert [{id, "retry"}] = run_at(60, full)
    assert_received {:owner_alert, ^group, _, _, %{"deferred" => 1}}

    assert [{^id, "unsettled"}] = run_at(190, [stores: [UnstoredOutcome]] ++ full)
    assert_received {:owner_alert, ^group, _, _, %{"shed" => 1}}

    assert [{^id, "stale"}] = run_at(320, [])
    assert [["", _ids, "stale", "external_burst_shed", nil]] = batches()
    refute_received {:owner_alert, _, _, _, _}
    refute_received {:evaluated, _request, _identity}
  end

  test "an outside batch is evaluated twice at most, however often it waits or lapses", %{
    connect: connect
  } do
    alerts_to_test()
    shared()
    decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(0)))
    lapses = [stores: [UnstoredOutcome]]

    assert [{id, "unsettled"}] = run_at(60, lapses)
    assert_received {:evaluated, _request, _identity}

    assert [{^id, "retry"}] = run_at(190, lapses ++ [external_burst: [limit: 0]])
    refute_received {:evaluated, _request, _identity}

    assert [{^id, "unsettled"}] = run_at(320, lapses)
    assert_received {:evaluated, _request, _identity}

    assert [{^id, "unsettled"}] = run_at(450, lapses)
    assert [{^id, "failed"}] = run_at(580, [])
    assert [["", _ids, "failed", nil, "evaluation_failed"]] = batches()
    refute_received {:evaluated, _request, _identity}
  end

  test "a batch let go or spent an hour ago does not come back as new", %{connect: connect} do
    owner = SystemsRuntime.Proc.self()
    alerts_to_test()
    shared()
    decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})

    gate = fn _request, _opts ->
      SystemsRuntime.Proc.send(owner, :gate_called)
      :pass
    end

    lapses = [stores: [UnstoredOutcome], intake_gate: gate]
    full = [external_burst: [limit: 0]]

    # One is shed, the other spends its two places; no outcome is stored.
    for {steps, n} <- Enum.with_index([[full, full], [[], []]]) do
      Repo.query!("DELETE FROM slack_group_triage_batches")
      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(n)))
      for {step, i} <- Enum.with_index(steps), do: run_at(60 + i * 130, lapses ++ step)

      if step_evaluates?(steps) do
        for _ <- 1..2 do
          assert_received :gate_called
          assert_received {:evaluated, _request, _identity}
        end
      else
        assert_received {:owner_alert, _, _, _, %{"deferred" => 1}}
        assert_received {:owner_alert, _, _, _, %{"shed" => 1}}
      end

      assert [{_id, "failed"}] = run_at(3_800, intake_gate: gate)
      assert [["", _ids, "failed", nil, "evaluation_failed"]] = batches()
      refute_received :gate_called
      refute_received {:evaluated, _request, _identity}
      refute_received {:owner_alert, _, _, _, _}
    end
  end

  defp step_evaluates?(steps), do: Enum.all?(steps, &(&1 == []))

  test "a batch let go stays so when its channel is internal again", %{
    connect: connect,
    group: group
  } do
    decide(%{"kind" => "reply", "text" => "hi"})
    full = [external_burst: [limit: 0]]

    # Its loss was recorded, or could not be.
    for {told?, n} <- Enum.with_index([true, false]) do
      alerts_to_test()
      Repo.query!("DELETE FROM slack_group_triage_batches")
      shared()
      :ok = GroupTriage.Slack.observe_slack(connect, event(ts(n)))
      assert [{id, "retry"}] = run_at(60, full)
      assert_received {:owner_alert, ^group, _, _, %{"deferred" => 1}}

      unless told?, do: SystemsRuntime.put_env(:salix_agent, :owner_alerts, OwnerAlertsDown)
      assert [{^id, _unsettled}] = run_at(190, [stores: [UnstoredOutcome]] ++ full)
      if told?, do: assert_received({:owner_alert, ^group, _, _, %{"shed" => 1}})

      internal()
      SystemsRuntime.put_env(:salix_agent, :owner_alerts, OwnerAlertsSpy)
      burst = SalixStore.Keys.ctl_group_triage_burst(group)
      :ok = SalixStore.S3.Fake.set_fault({:fail, 503, :get, burst})
      assert [{^id, "retry"}] = run_at(320, [])

      assert [{^id, "stale"}] = run_at(450, [])
      assert [["", _ids, "stale", "external_burst_shed", nil]] = batches()
      unless told?, do: assert_received({:owner_alert, ^group, _, _, %{"shed" => 1}})
      refute_received {:owner_alert, _, _, _, _}
      refute_received {:evaluated, _request, _identity}
    end
  end

  # A bot-only batch of its own thread, so that several are due at once.
  defp bot_batch(connect, n, text) do
    :ok =
      GroupTriage.store_ambient(
        "slack",
        connect["tenant_id"],
        connect["connect_id"],
        @channel,
        ts(n),
        %{
          message_id: ts(n),
          sender_id: "B0PAGER",
          sender_type: "app",
          sender_name: "Pager",
          text: text,
          sent_at_ms: (SlackApi.epoch() + n) * 1_000
        }
      )
  end

  test "one place left admits one of two alerts at once; emoji batches push no spent place out",
       %{connect: connect} do
    decide(%{"kind" => "silence", "reason_code" => "no_useful_addition"})
    limited = [operator_bot_wake_limit: 2]

    bot_batch(connect, 0, "api 5xx > 5%")
    assert [{_id, "applied"}] = run(limited)
    assert_received {:evaluated, _request, _identity}

    # More of them than the 50 newest batches of the chat.
    for n <- 1..52, do: bot_batch(connect, n, ":white_check_mark:")
    for _ <- 1..13, do: assert(length(run(limited)) == 4)

    for n <- 60..61, do: bot_batch(connect, n, "api 5xx > 6%")
    assert [{_, "applied"}, {_, "applied"}] = run(limited)
    assert_received {:evaluated, _request, _identity}
    refute_received {:evaluated, _request, _identity}
    assert Enum.count(batches(), &(Enum.at(&1, 3) == "bot_rate_limited")) == 1
  end
end
