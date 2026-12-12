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
      do: Agent.start_link(fn -> %{routes: %{}, calls: []} end, name: __MODULE__)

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
    :ok = Store.enable_tenant(tenant, %{})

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

  # A `ts` this many seconds after now, so a batch is never too old to answer.
  defp ts(offset_s, us \\ 100) do
    "#{SystemsClock.system_time(:second) + offset_s}." <>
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

  test "a tenant not on Slack group triage stores nothing", %{connect: connect, tenant: tenant} do
    :ok = Store.disable_tenant(tenant)
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(0)))
    assert batches() == []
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

  test "an outside channel hears no team context, knowledge or still.fail state", %{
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
    refute Map.has_key?(request, "team_knowledge")
    refute Map.has_key?(request, "stillfail_session")
    refute_received :knowledge_read

    # Inside, the same question hears the session waits for a person's login.
    internal()
    Repo.query!("DELETE FROM slack_group_triage_batches")

    :ok =
      GroupTriage.Slack.observe_slack(
        connect,
        event(ts(1), %{"text" => "进度怎么样了？", "thread_ts" => target})
      )

    assert [{_id, "applied"}] = run(knowledge)
    assert_received {:evaluated, inside, _identity}

    assert inside["stillfail_session"] == %{
             "state" => "waiting_for_person",
             "waits_for" => "login"
           }
  end

  test "an AI colleague's wake-up names an app's message as one, allows internal senders in mixed channels, and blocks bot-only or guest batches",
       %{connect: connect} do
    owner = SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_owner)

    handoff = fn _group_id, content, _metadata, _source_id, opts ->
      SystemsRuntime.Proc.send(owner, {:router_handoff, content, opts})
      {:ok, :queued}
    end

    # 1. App alert (`B0GH`) followed by an internal colleague (`U0LIN`) in a
    # mixed/ext-shared channel wakes and preserves the `[bot/app]` tag (even
    # on legacy rows without `sender_type`).
    shared()
    alert = ts(0)
    question = ts(1)

    app = %{
      "user" => "U0GHBOT",
      "bot_id" => "B0GH",
      "app_id" => "A0GH",
      "bot_profile" => %{"name" => "GitHub"},
      "text" => "CI failed on main: deploy-api"
    }

    :ok = GroupTriage.Slack.observe_slack(connect, event(alert, app))
    :ok = GroupTriage.Slack.observe_slack(connect, event(question, %{"text" => "any update?"}))

    [[messages]] = Repo.query!("SELECT messages_json FROM slack_group_triage_batches").rows
    assert [%{"sender_type" => "app"}, %{"sender_type" => "user"}] = messages

    # A batch stored before Slack ingress recorded who wrote: the app is
    # known by its id.
    Repo.query!(
      "UPDATE slack_group_triage_batches SET messages_json = " <>
        "(SELECT jsonb_agg(m - 'sender_type') FROM jsonb_array_elements(messages_json) m)"
    )

    SlackApi.route("conversations.history", fn _ ->
      {:ok, [listed(question, %{"text" => "any update?"}), listed(alert, app)]}
    end)

    waiting = %{
      thread: "T0RD/#{@channel}/#{question}",
      status: "in_progress",
      attention: "need",
      labels: ["card:login"]
    }

    decide(%{"kind" => "wake"})

    assert [{_id, "applied"}] =
             run(
               voice_port: OperatorVoice,
               router_handoff: handoff,
               station_tasks: fn _group -> [waiting] end
             )

    assert_received {:router_handoff, content, [assigned: false]}
    assert content =~ "- #{alert} GitHub (B0GH) [bot/app]: CI failed on main: deploy-api"
    assert content =~ ~r/- #{Regex.escape(question)} [^\n]*\(U0LIN\): any update\?/
    refute content =~ "(U0LIN) [bot/app]"
    assert content =~ "(state: waiting_for_person; waiting on login)"
    refute content =~ "outside the organization"
    assert_received {:evaluated, _inside, _identity}

    # 2. Bot-only batch (`[B0GH]`, no human sender) fails closed as
    # `audience_unknown` with zero evaluator calls and zero Router handoffs.
    Repo.query!("DELETE FROM slack_group_triage_batches")
    bot_only_ts = ts(2)
    :ok = GroupTriage.Slack.observe_slack(connect, event(bot_only_ts, app))

    assert [{bot_only_id, "applied"}] =
             run(
               voice_port: OperatorVoice,
               router_handoff: handoff,
               station_tasks: fn _group -> [] end
             )

    assert [["applied", "silence", "audience_unknown", nil]] ==
             Repo.query!(
               "SELECT state, decision_kind, reason_code, error_code FROM slack_group_triage_batches WHERE id = $1",
               [bot_only_id]
             ).rows

    refute_received {:router_handoff, _, _}
    refute_received {:evaluated, _, _}

    # 3. Mixed batch (`[U0LIN, U0GUEST]`) containing a guest sender is silenced
    # as `external_chat` with zero evaluator calls and zero Router handoffs.
    SlackApi.route("users.info", fn
      %{"user" => "U0GUEST"} ->
        {:ok, %{"id" => "U0GUEST", "team_id" => "T0INT", "is_ultra_restricted" => true}}

      %{"user" => uid} ->
        {:ok, %{"id" => uid, "team_id" => "T0INT"}}
    end)

    Repo.query!("DELETE FROM slack_group_triage_batches")
    mix_internal = ts(3)
    mix_guest = ts(4)

    :ok = GroupTriage.Slack.observe_slack(connect, event(mix_internal, %{"text" => "checking"}))

    :ok =
      GroupTriage.Slack.observe_slack(
        connect,
        event(mix_guest, %{"user" => "U0GUEST", "text" => "any update?"})
      )

    assert [{mix_id, "applied"}] =
             run(
               voice_port: OperatorVoice,
               router_handoff: handoff,
               station_tasks: fn _group -> [] end
             )

    assert [["applied", "silence", "external_chat", nil]] ==
             Repo.query!(
               "SELECT state, decision_kind, reason_code, error_code FROM slack_group_triage_batches WHERE id = $1",
               [mix_id]
             ).rows

    refute_received {:router_handoff, _, _}
    refute_received {:evaluated, _, _}

    # 4. Standalone guest sender (`[U0GUEST]`) is silenced as `external_chat`.
    Repo.query!("DELETE FROM slack_group_triage_batches")
    later = ts(5)

    :ok =
      GroupTriage.Slack.observe_slack(
        connect,
        event(later, %{"user" => "U0GUEST", "text" => "any update?"})
      )

    SlackApi.route("conversations.history", fn _ ->
      {:ok, [listed(later, %{"user" => "U0GUEST", "text" => "any update?"})]}
    end)

    waiting = %{waiting | thread: "T0RD/#{@channel}/#{later}"}

    assert [{id, "applied"}] =
             run(
               voice_port: OperatorVoice,
               router_handoff: handoff,
               station_tasks: fn _group -> [waiting] end
             )

    assert [["applied", "silence", "external_chat", nil]] ==
             Repo.query!(
               "SELECT state, decision_kind, reason_code, error_code FROM slack_group_triage_batches WHERE id = $1",
               [id]
             ).rows

    refute_received {:router_handoff, _, _}
    refute_received {:evaluated, _, _}
    assert SlackApi.calls("chat.postMessage") == []
  end

  # Evaluates like `Evaluator`, then demotes the sender to a guest before the
  # hand-off reads sender audience again.
  defmodule WakeThenDemoteEvaluator do
    @moduledoc false
    alias SalixIM.GroupTriageSlackTest.{Evaluator, SlackApi}

    def evaluate(request, identity) do
      answer = Evaluator.evaluate(request, identity)

      SlackApi.route("users.info", fn _ ->
        {:ok, %{"id" => "U0LIN", "team_id" => "T0INT", "is_restricted" => true}}
      end)

      answer
    end
  end

  test "a sender demoted to guest while a wake-up is weighed settles stale/audience_changed with zero Router handoff",
       %{connect: connect} do
    owner = SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_owner)

    handoff = fn _group_id, content, _metadata, _source_id, opts ->
      SystemsRuntime.Proc.send(owner, {:router_handoff, content, opts})
      {:ok, :queued}
    end

    question = ts(1)
    :ok = GroupTriage.Slack.observe_slack(connect, event(question, %{"text" => "any update?"}))

    SlackApi.route("conversations.history", fn _ ->
      {:ok, [listed(question, %{"text" => "any update?"})]}
    end)

    waiting = %{
      thread: "T0RD/#{@channel}/#{question}",
      status: "in_progress",
      attention: "need",
      labels: ["card:login"]
    }

    decide(%{"kind" => "wake"})

    assert [{id, "stale"}] =
             run(
               evaluator: WakeThenDemoteEvaluator,
               voice_port: OperatorVoice,
               router_handoff: handoff,
               station_tasks: fn _group -> [waiting] end
             )

    # Weighed as a chat with an internal sender.
    assert_received {:evaluated, request, _identity}
    assert %{"team_context" => %{}, "stillfail_session" => %{}} = request

    # Re-check before hand-off saw the demoted guest sender and stopped before Router.
    assert [["stale", "delegate", "audience_changed", nil]] ==
             Repo.query!(
               "SELECT state, decision_kind, reason_code, error_code FROM slack_group_triage_batches WHERE id = $1",
               [id]
             ).rows

    refute_received {:router_handoff, _, _}
    assert SlackApi.calls("chat.postMessage") == []
  end

  defmodule PausableVoice do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, Agent.get(__MODULE__, & &1)}
  end

  defmodule PausingEvaluator do
    @moduledoc false
    def evaluate(_request, _identity) do
      Agent.update(PausableVoice, fn _ -> :paused end)
      {:ok, %{"kind" => "wake"}}
    end
  end

  test "a colleague paused while its wake-up is weighed is not woken", %{connect: connect} do
    start_supervised!(%{
      id: PausableVoice,
      start: {Agent, :start_link, [fn -> :operator end, [name: PausableVoice]]}
    })

    owner = SystemsRuntime.Proc.self()

    handoff = fn _group, _content, _metadata, _source, _opts ->
      SystemsRuntime.Proc.send(owner, :router_handoff)
      {:ok, :queued}
    end

    internal()
    target = ts(0)
    SlackApi.route("conversations.history", fn _ -> {:ok, [listed(target)]} end)
    :ok = GroupTriage.Slack.observe_slack(connect, event(target))

    assert [{_id, "stale"}] =
             run(voice_port: PausableVoice, evaluator: PausingEvaluator, router_handoff: handoff)

    refute_received :router_handoff
    assert [["", [^target], "stale", "paused", nil]] = batches()
    assert SlackApi.calls("chat.postMessage") == []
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

  test "a tenant taken off Slack group triage sends nothing it collected, drafts included", %{
    connect: connect,
    tenant: tenant,
    group: group
  } do
    target = ts(0)
    SlackApi.route("conversations.history", fn _ -> {:ok, [listed(target)]} end)
    SlackApi.route("chat.postMessage", fn _ -> {:ok, %{}} end)
    decide(%{"kind" => "reply", "text" => "Raise the memory limit."})

    :ok = GroupTriage.Slack.observe_slack(connect, event(target))
    :ok = GroupTriage.Slack.disable_tenant(tenant)
    assert {:ok, false} = GroupTriage.Slack.rollout_status(tenant)
    assert [["", [^target], "stale", "rollout_disabled", nil]] = batches()
    assert run() == []

    # A draft that is ready when the tenant is taken off is not sent either.
    :ok = GroupTriage.Slack.enable_tenant(tenant, copy: false)
    Repo.query!("DELETE FROM slack_group_triage_batches")
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(1)))
    decide(%{"kind" => "delegate", "task_title" => "Why", "task_prompt" => "Find out"})
    assert [{batch_id, "applied"}] = run(task_delegator: Delegator)
    settle_draft(group, batch_id, "The pod hit its memory limit.")
    :ok = GroupTriage.Slack.disable_tenant(tenant)

    assert run() == []
    assert [["", _ids, "stale", "rollout_disabled", nil]] = batches()
    assert SlackApi.calls("chat.postMessage") == []
  end

  test "a batch whose tenant left the rollout is neither handed to the Router nor granted", %{
    connect: connect,
    tenant: tenant
  } do
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(0)))
    # The row goes, its batches not yet staled: each later check refuses.
    Repo.query!("DELETE FROM slack_group_triage_tenants WHERE tenant_id = $1", [tenant])

    handoff = fn _group, _content, _metadata, _source ->
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :lark_triage_test_owner),
        :handed_off
      )

      {:ok, :queued}
    end

    assert [{_id, "stale"}] = run(voice_port: RouterVoice, router_handoff: handoff)
    refute_received :handed_off
    assert [["", _ids, "stale", "rollout_disabled", nil]] = batches()

    # A claim whose tenant left after its checks is refused its write.
    :ok = Store.enable_tenant(tenant, %{})
    Repo.query!("DELETE FROM slack_group_triage_batches")
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(1)))
    now = DateTime.add(SystemsClock.utc_now(), 60, :second)
    assert {:ok, [batch]} = Store.claim_due_batches("node-a", 8, now: now)
    Repo.query!("DELETE FROM slack_group_triage_tenants WHERE tenant_id = $1", [tenant])
    assert :refused = Store.confirm_send_authority(batch, now: now)
  end

  ## Audience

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

  test "a long thread gives the ten messages right before the batch, or none", %{
    connect: connect
  } do
    root = ts(0)
    replies = for n <- 1..150, do: ts(0, 100 + n)
    target = ts(1)
    :ok = GroupTriage.Slack.observe_slack(connect, event(target, %{"thread_ts" => root}))
    decide(%{"kind" => "silence", "reason_code" => "ambient_chatter"})

    pages = fn messages ->
      SlackApi.route("conversations.replies", fn params ->
        page = String.to_integer(params["cursor"] || "0")
        chunk = messages |> Enum.chunk_every(100) |> Enum.at(page, [])
        cursor = if (page + 1) * 100 < length(messages), do: Integer.to_string(page + 1), else: ""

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
             Enum.slice(replies, 140..149)

    # Past five pages without reaching the batch: no context at all.
    Repo.query!("DELETE FROM slack_group_triage_batches")
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(2), %{"thread_ts" => root}))
    pages.([root | for(n <- 1..1_100, do: ts(0, 1_000 + n))])
    assert [{_id, "applied"}] = run()
    assert_received {:evaluated, %{"recent_context" => []}, _identity}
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

    # The tenant is taken off while the hand-off reads the sender's name.
    Repo.query!("DELETE FROM slack_group_triage_batches")
    :ok = GroupTriage.Slack.observe_slack(connect, event(ts(1)))

    SlackApi.route("users.info", fn _ ->
      :ok = GroupTriage.Slack.disable_tenant(tenant)
      SystemsRuntime.Proc.send(owner, :rollback_complete)
      {:ok, %{"profile" => %{"display_name" => "Lin"}}}
    end)

    run(opts)
    assert_received :rollback_complete
    assert {:ok, false} = GroupTriage.Slack.rollout_status(tenant)
    assert [[_thread, _ids, "stale", "rollout_disabled", _error]] = batches()
    refute_received :handed_off
  end

  # Slack's Web API for the audience reads alone; whether the one member is a
  # guest changes between calls.
  defmodule AudienceApi do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []), do: Agent.start_link(fn -> false end, name: __MODULE__)
    def guest(guest?), do: Agent.update(__MODULE__, fn _ -> guest? end)

    def init(opts), do: opts

    def call(conn, _opts) do
      body =
        case conn.request_path do
          "/api/conversations.info" ->
            %{"ok" => true, "channel" => %{"id" => "C0SLACKRD", "is_shared" => false}}

          "/api/conversations.members" ->
            %{"ok" => true, "members" => ["U0LIN"], "response_metadata" => %{"next_cursor" => ""}}

          "/api/users.info" ->
            %{
              "ok" => true,
              "user" => %{
                "id" => "U0LIN",
                "team_id" => "T0RD",
                "is_restricted" => Agent.get(__MODULE__, & &1)
              }
            }

          _other ->
            %{"ok" => false, "error" => "unknown_method"}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
    end
  end

  test "a member made a guest a moment ago makes the channel external, cache or not", %{
    connect: connect
  } do
    start_supervised!(AudienceApi)
    previous = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)

    port =
      SalixIM.TestSupport.BanditServer.start_plug!(AudienceApi)

    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}/api")

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_im, :slack_api_base_url, previous),
        else: SystemsRuntime.delete_env(:salix_im, :slack_api_base_url)
    end)

    batch = %{id: "sgb_1", chat_id: @channel, router_agent_id: "agt_router"}
    refute GroupTriage.Slack.external_chat?(batch, connect, [])

    # The placement cache still holds the member as internal for a minute.
    assert SalixIM.Provider.Slack.AudiencePlacement.lookup_user(connect, "U0LIN") == :internal
    AudienceApi.guest(true)
    assert SalixIM.Provider.Slack.AudiencePlacement.lookup_user(connect, "U0LIN") == :internal

    assert GroupTriage.Slack.external_chat?(batch, connect, [])
  end
end
