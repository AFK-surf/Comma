defmodule SalixIM.LarkSuiteProgressCardTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixIM.LarkSuiteProgressCard"]

  alias SalixIM.LarkSuiteProgressCardActor
  alias SalixIM.LarkSuiteProgressCardView, as: View

  defmodule Activity do
    use Agent
    @behaviour SalixIM.Ports.SessionActivity

    def start_link(_),
      do:
        Agent.start_link(fn -> %{snapshot: %{"state" => "stopped"}, subs: MapSet.new()} end,
          name: __MODULE__
        )

    def put(snapshot) do
      Agent.update(__MODULE__, &Map.put(&1, :snapshot, snapshot))

      for {pid, a, s} <- Agent.get(__MODULE__, & &1.subs),
          do: SystemsRuntime.Proc.send(pid, {:session_activity_updated, a, s})
    end

    @impl true
    def get(_agent_id, _session_id), do: {:ok, Agent.get(__MODULE__, & &1.snapshot)}

    @impl true
    def subscribe(a, s) do
      pid = SystemsRuntime.Proc.self()

      Agent.update(
        __MODULE__,
        &Map.update!(&1, :subs, fn subs -> MapSet.put(subs, {pid, a, s}) end)
      )
    end

    @impl true
    def unsubscribe(a, s) do
      pid = SystemsRuntime.Proc.self()

      Agent.update(
        __MODULE__,
        &Map.update!(&1, :subs, fn subs -> MapSet.delete(subs, {pid, a, s}) end)
      )
    end
  end

  defmodule Client do
    @behaviour SalixIM.LarkSuiteProgressCardClient

    @impl true
    def post(target, reply, card, uuid) do
      SystemsRuntime.Proc.send(test_pid(), {:post, target, reply, card, uuid})
      {:ok, "om_card"}
    end

    @impl true
    def patch(_target, card_id, card) do
      SystemsRuntime.Proc.send(test_pid(), {:patch, card_id, card})
      :ok
    end

    @impl true
    def delete(_target, card_id) do
      SystemsRuntime.Proc.send(test_pid(), {:delete, card_id})
      :ok
    end

    @impl true
    def react(_target, message_id) do
      SystemsRuntime.Proc.send(test_pid(), {:react, message_id})
      {:ok, "re_" <> message_id}
    end

    @impl true
    def unreact(_target, message_id, reaction_id) do
      SystemsRuntime.Proc.send(test_pid(), {:unreact, message_id, reaction_id})
      :ok
    end

    defp test_pid, do: SystemsRuntime.get_env(:salix_im, :lark_suite_progress_card_test_pid)
  end

  @agent_id "agent-router"
  @session_id "session-router"
  @connect_id "connect-lark"
  @source "im_provider:lark:connect-lark:om_source"
  @other_chat_source "im_provider:lark:connect-lark:om_other_chat"

  setup do
    start_supervised!(Activity)

    if is_nil(Process.whereis(SalixIM.LarkSuiteProgressCardRegistry)) do
      start_supervised!({Registry, keys: :unique, name: SalixIM.LarkSuiteProgressCardRegistry})
    end

    env = %{
      lark_suite_progress_card: true,
      session_activity_mod: Activity,
      lark_suite_progress_card_placement: SalixIM.LarkSuiteProgressCardPlacement.Local,
      lark_suite_progress_card_test_pid: SystemsRuntime.Proc.self()
    }

    previous = Map.new(env, fn {k, _} -> {k, SystemsRuntime.get_env(:salix_im, k)} end)
    Enum.each(env, fn {k, v} -> SystemsRuntime.put_env(:salix_im, k, v) end)

    on_exit(fn ->
      Enum.each(previous, fn {k, v} ->
        if is_nil(v),
          do: SystemsRuntime.delete_env(:salix_im, k),
          else: SystemsRuntime.put_env(:salix_im, k, v)
      end)
    end)

    target = %{
      "group_id" => "group-1",
      "connect_id" => @connect_id,
      "provider" => "lark",
      "chat_id" => "oc_chat"
    }

    pid =
      start_supervised!(
        {LarkSuiteProgressCardActor, agent_id: @agent_id, target: target, client: Client}
      )

    source = %{
      "source_id" => @source,
      "message_id" => "om_source",
      "thread" => false,
      "locale" => "zh"
    }

    %{pid: pid, source: source}
  end

  test "the card goes out as the Router takes the message, before any step", c do
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)

    settle_receive(
      {:post, %{"agent_id" => @agent_id}, %{"message_id" => "om_source"}, card, uuid}
    )

    assert String.starts_with?(uuid, "pc-") and String.length(uuid) <= 50
    assert body(card) =~ "正在处理…"

    # A quick answer in the chat collapses the card to the total time.
    Activity.put(working([@source], tool("web.search", "call-1", "季度营收")))
    SystemsClock.run_for(2_000)
    SystemsRuntime.Server.cast(c.pid, :answered)
    Activity.put(%{"state" => "stopped"})

    card = last_patch()
    assert body(card) =~ ~r/^<font color='grey'>已完成 · 用时 \d+秒 · 共 1 步<\/font>$/
    settle_refute_receive({:delete, _}, 30_000)
  end

  # Feishu and Lark show "recalled a message" for a deleted card.
  test "a Router that stays silent in the chat collapses its card, never takes it back", c do
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
    settle_receive({:post, _, _, _, _})

    Activity.put(working([@source], tool("web.search", "call-1", "q")))
    SystemsClock.run_for(2_000)
    Activity.put(%{"state" => "stopped"})

    card = last_patch()
    assert body(card) =~ ~r/^<font color='grey'>已完成 · 用时 \d+秒 · 共 1 步<\/font>$/
    settle_refute_receive({:delete, _}, 30_000)
  end

  test "an idle Router that has not taken the message yet keeps the card working", c do
    Activity.put(%{"state" => "stopped"})
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
    settle_receive({:post, _, _, _, _})

    # Past the 10 seconds the card used to wait: it still works, then the
    # Router takes the message and answers.
    advance_and_settle(30_000)
    refute_received {:delete, _}
    assert body(last_patch()) =~ "正在处理"

    Activity.put(working([@source], tool("web.search", "call-1", "q")))
    SystemsClock.run_for(2_000)
    SystemsRuntime.Server.cast(c.pid, :answered)
    Activity.put(%{"state" => "stopped"})

    assert body(last_patch()) =~ "已完成"
    settle_refute_receive({:delete, _}, 30_000)
    settle_refute_receive({:post, _, _, _, _}, 1)
  end

  test "posting a Lark Task card counts as answering and keeps the card collapsed", c do
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
    settle_receive({:post, _, _, _, _})

    Activity.put(working([@source], tool("im_api.internal.task.create", "call-1", "AI 新闻")))
    SystemsClock.run_for(2_000)

    :ok =
      SalixIM.LarkSuiteProgressCard.record_outbound(
        %{agent_id: @agent_id, group_id: "group-1"},
        %{"provider" => "lark", "connect_id" => @connect_id},
        "lark.post_task_card",
        %{"chat_id" => "oc_chat", "conversation_id" => "cnv1_task", "message_id" => "om_source"},
        %{"conversation_id" => "cnv1_task", "delivery_status" => "queued"}
      )

    Activity.put(%{"state" => "stopped"})

    card = last_patch()
    assert body(card) =~ ~r/^<font color='grey'>已完成 · 用时 \d+秒 · 共 1 步<\/font>$/
    settle_refute_receive({:delete, _}, 30_000)
  end

  test "posting a Feishu Task card counts as answering and keeps the card collapsed" do
    feishu_connect = "connect-feishu"
    feishu_source = "im_provider:feishu:#{feishu_connect}:om_feishu_src"

    target = %{
      "group_id" => "group-1",
      "connect_id" => feishu_connect,
      "provider" => "feishu",
      "chat_id" => "oc_feishu"
    }

    pid =
      start_supervised!(
        {LarkSuiteProgressCardActor, agent_id: @agent_id, target: target, client: Client},
        id: :feishu_task_card_progress
      )

    source = %{
      "source_id" => feishu_source,
      "message_id" => "om_feishu_src",
      "thread" => false,
      "locale" => "zh"
    }

    LarkSuiteProgressCardActor.activate(pid, source, @session_id)
    settle_receive({:post, %{"provider" => "feishu"}, _, _, _})

    Activity.put(working([feishu_source], tool("im_api.internal.task.create", "call-2", "周报")))
    SystemsClock.run_for(2_000)

    :ok =
      SalixIM.LarkSuiteProgressCard.record_outbound(
        %{agent_id: @agent_id, group_id: "group-1"},
        %{"provider" => "feishu", "connect_id" => feishu_connect},
        "feishu.post_task_card",
        %{
          "chat_id" => "oc_feishu",
          "conversation_id" => "cnv1_fs",
          "message_id" => "om_feishu_src"
        },
        %{"conversation_id" => "cnv1_fs", "delivery_status" => "queued"}
      )

    Activity.put(%{"state" => "stopped"})

    card = last_patch()
    assert body(card) =~ ~r/^<font color='grey'>已完成 · 用时 \d+秒 · 共 1 步<\/font>$/
    settle_refute_receive({:delete, _}, 30_000)
  end

  test "a run too short to read still settles its card", c do
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
    settle_receive({:post, _, _, _, _})
    SystemsRuntime.Server.cast(c.pid, :answered)

    card = last_patch()
    assert body(card) =~ "已完成"
  end

  test "long work follows the steps and collapses with the total time", c do
    Activity.put(working([@source], tool("web.search", "call-1", "季度营收")))
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)

    settle_receive({:post, _, _, card, _})
    assert body(card) =~ "正在处理…"
    assert body(card) =~ "搜索网页：季度营收"
    refute body(card) =~ "web.search"

    Activity.put(working([@source], tool("fs.read_file", "call-2", "report.md")))
    settle_receive({:patch, "om_card", card})
    assert body(card) =~ "读取文件：report.md"
    assert body(card) =~ "- 搜索网页：季度营收"

    SystemsRuntime.Server.cast(c.pid, :answered)
    Activity.put(%{"state" => "stopped"})
    settle_receive({:patch, "om_card", card})
    assert body(card) =~ ~r/^<font color='grey'>已完成 · 用时 \d+秒 · 共 2 步<\/font>$/

    settle_refute_receive({:post, _, _, _, _}, 30_000)
    settle_refute_receive({:patch, _, _}, 1)
  end

  test "a long run stays within the edit budget and still shows the end", c do
    Activity.put(working([@source], tool("env.exec", "call-0", "")))
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
    settle_receive({:post, _, _, _, _})

    for step <- 1..60 do
      Activity.put(working([@source], tool("env.exec", "call-#{step}", "")))
      advance_and_settle(6_000)
    end

    SystemsRuntime.Server.cast(c.pid, :answered)
    Activity.put(%{"state" => "stopped"})
    advance_and_settle(10_000)

    patches = drain_patches([])
    assert length(patches) <= 17
    assert List.last(patches) =~ "已完成"
  end

  test "a turn longer than an hour stays live while the Router reports it", c do
    Activity.put(working([@source], tool("env.exec", "call-0", "")))
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
    settle_receive({:post, _, _, _, _})

    # Over an hour of work, past the 30 minutes a source used to be kept:
    # the Router reports a step every 5 minutes.
    for step <- 1..13 do
      advance_and_settle(5 * 60_000)
      Activity.put(working([@source], tool("env.exec", "call-#{step}", "")))
      SystemsClock.settle()
    end

    patches = drain_patches([])
    refute Enum.any?(patches, &(&1 =~ "已停止刷新"))

    SystemsRuntime.Server.cast(c.pid, :answered)
    Activity.put(%{"state" => "stopped"})
    card = last_patch()
    assert body(card) =~ ~r/已完成 · 用时 1小时5分/
  end

  test "a turn whose Router stops reporting ends after the live window", c do
    Activity.put(working([@source], tool("env.exec", "call-0", "")))
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
    settle_receive({:post, _, _, _, _})
    advance_and_settle(5 * 60_000)

    # From here on no read shows the Router live.
    Activity.put(%{"state" => "starting"})
    advance_and_settle(29 * 60_000)
    refute Enum.any?(drain_patches([]), &(&1 =~ "已停止刷新"))

    advance_and_settle(2 * 60_000)
    patches = drain_patches([])
    assert List.last(patches) =~ "已停止刷新"
    assert List.last(patches) =~ "一段时间没有收到进度"

    advance_and_settle(10 * 60_000)
    refute_received {:patch, _, _}
  end

  test "an error shows its reason", c do
    Activity.put(working([@source], tool("web.search", "call-1", "q")))
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
    settle_receive({:post, _, _, _, _})

    Activity.put(%{
      "state" => "error",
      "status" => "error: out of Comma credits; add credits, then send again",
      "_active_source_message_ids" => [@source]
    })

    settle_receive({:patch, "om_card", card})
    assert body(card) =~ "未能完成"
    assert body(card) =~ "out of Comma credits"
  end

  test "work shared with another chat shows no step of it", c do
    Activity.put(working([@source, @other_chat_source], tool("web.search", "call-1", "对方的问题")))
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)

    settle_receive({:post, _, _, card, _})
    assert body(card) == "<font color='grey'>正在处理…</font>"
  end

  test "a step stops showing once another chat's message joins the activation", c do
    Activity.put(working([@source], tool("web.search", "call-1", "我们的问题")))
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
    settle_receive({:post, _, _, card, _})
    assert body(card) =~ "正在处理…"
    assert body(card) =~ "搜索网页：我们的问题"

    Activity.put(working([@source, @other_chat_source], tool("web.search", "call-2", "对方的问题")))
    settle_receive({:patch, "om_card", card})
    assert body(card) =~ "正在处理"
    refute body(card) =~ "对方的问题"
    refute body(card) =~ "搜索网页：对方"
  end

  test "a message the Router has not reached yet waits on its card without another chat's step",
       c do
    Activity.put(working([@other_chat_source], tool("web.search", "call-1", "q")))
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)

    settle_receive({:post, _, _, card, _})
    assert body(card) =~ "正在处理…"
    refute body(card) =~ "搜索网页"
    settle_refute_receive({:delete, _}, 30_000)
  end

  test "a CMFT machine's steps show in words, its own tools and Comma's alike", c do
    Activity.put(working([@source], tool("env.exec", "toolu_1", nil)))
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
    settle_receive({:post, _, _, card, _})
    assert body(card) =~ "\n执行命令"

    Activity.put(working([@source], tool("im_api.slack.get_thread_replies", "http-tool:1", nil)))
    settle_receive({:patch, "om_card", card})
    assert body(card) =~ "\n读Slack线程"

    Activity.put(working([@source], tool("im_api.internal.task.create", "http-tool:2", "整理周报")))
    settle_receive({:patch, "om_card", card})
    assert body(card) =~ "\n派出任务：整理周报"
    assert body(card) =~ "- 执行命令"
    assert body(card) =~ "- 读Slack线程"
    refute body(card) =~ ~r/im_api|env\.exec|toolu_|http-tool/
  end

  describe "OnIt" do
    test "comes with the request and goes when its turn ends, answered or not", c do
      LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
      settle_receive({:react, "om_source"})

      Activity.put(working([@source], tool("web.search", "call-1", "q")))
      SystemsClock.settle()
      refute_received {:unreact, _, _}

      Activity.put(%{"state" => "stopped"})
      settle_receive({:unreact, "om_source", "re_om_source"})
    end

    test "a request the Router has not reached keeps it while an earlier turn ends", c do
      Activity.put(working([@source], tool("web.search", "call-1", "q")))
      LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
      settle_receive({:react, "om_source"})

      later = %{c.source | "source_id" => @source <> "-later", "message_id" => "om_later"}
      LarkSuiteProgressCardActor.activate(c.pid, later, @session_id)
      settle_receive({:react, "om_later"})

      # The first turn ends while the Router works on another chat.
      Activity.put(working([@other_chat_source], tool("web.search", "call-2", "q")))
      settle_receive({:unreact, "om_source", _})
      SystemsClock.settle()
      refute_received {:unreact, "om_later", _}

      Activity.put(working([@source <> "-later"], tool("web.search", "call-3", "q")))
      SystemsClock.settle()
      Activity.put(%{"state" => "stopped"})
      settle_receive({:unreact, "om_later", "re_om_later"})
    end

    test "goes after a turn too short to read", c do
      LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
      settle_receive({:react, "om_source"})

      # The idle Router never showed the request held: after 10 seconds its
      # turn is over.
      Activity.put(%{"state" => "stopped"})
      settle_receive({:unreact, "om_source", _})
    end

    test "stays on a Task thread request until its Worker's turn ends or the live bound", c do
      source = %{
        "source_id" => @source <> "-task",
        "message_id" => "om_task",
        "conversation_id" => "cnv1_not_started"
      }

      LarkSuiteProgressCardActor.activate_conversation(c.pid, source)
      settle_receive({:react, "om_task"})

      # The Worker has not started: no 10-second bound, and no card.
      advance_and_settle(60_000)
      refute_received {:unreact, "om_task", _}
      refute_received {:post, _, _, _, _}

      advance_and_settle(30 * 60_000)
      assert_received {:unreact, "om_task", "re_om_task"}
    end

    test "goes when the Router fails on the request", c do
      Activity.put(working([@source], tool("web.search", "call-1", "q")))
      LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
      settle_receive({:react, "om_source"})

      Activity.put(%{
        "state" => "error",
        "status" => "error: failed",
        "_active_source_message_ids" => [@source]
      })

      settle_receive({:unreact, "om_source", _})
    end

    test "still comes and goes with the card turned off", c do
      SystemsRuntime.put_env(:salix_im, :lark_suite_progress_card, false)
      LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
      settle_receive({:react, "om_source"})

      Activity.put(working([@source], tool("web.search", "call-1", "q")))
      SystemsClock.settle()
      Activity.put(%{"state" => "stopped"})
      settle_receive({:unreact, "om_source", _})
      refute_received {:post, _, _, _, _}
    end
  end

  test "the card speaks the language of the message" do
    assert View.locale("帮我查一下") == "zh"
    assert View.locale("please check") == "en"
    assert View.locale("確認してください") == "en"
    assert View.elapsed(83_000, "zh") == "1分23秒"
    assert View.elapsed(83_000, "en") == "1m 23s"
  end

  defp working(active, realtime) do
    %{
      "state" => "active",
      "status" => "is executing a tool...",
      "_active_source_message_ids" => active,
      "_participant_realtime" => %{"activity" => realtime}
    }
  end

  defp tool(name, call_id, target) do
    %{
      "phase" => "execution",
      "status" => "running",
      "summary_class" => "public",
      "action" => "Working",
      "tool_name" => name,
      "tool_call_id" => call_id,
      "target" => target
    }
  end

  # Jump a long span in one clock step so node-wide 1 s analytics timers
  # do not run thousands of settle cycles during an hour-long turn test.
  defp advance_and_settle(ms) do
    SystemsClock.advance(ms)
    SystemsClock.settle()
  end

  # The last card written once the actor settles.
  defp last_patch do
    advance_and_settle(10_000)

    case drain_patches([]) do
      [] -> flunk("no card was written")
      patches -> %{"body" => %{"elements" => [%{"content" => List.last(patches)}]}}
    end
  end

  defp drain_patches(acc) do
    SystemsRuntime.Proc.receive do
      {:patch, "om_card", card} -> drain_patches(acc ++ [body(card)])
    after
      0 -> acc
    end
  end

  defp body(card),
    do: card["body"]["elements"] |> Enum.map_join("\n", & &1["content"])
end
