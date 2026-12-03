defmodule SalixIM.LarkSuiteProgressCardTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.Salix"]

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

  test "a quick answer leaves no card", c do
    Activity.put(working([@source], tool("web.search", "call-1", "季度营收")))
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
    SystemsClock.run_for(4_000)
    Activity.put(%{"state" => "stopped"})

    settle_refute_receive({:post, _, _, _, _}, 30_000)
  end

  test "long work posts one card, follows the steps and collapses with the total time", c do
    Activity.put(working([@source], tool("web.search", "call-1", "季度营收")))
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)

    settle_receive(
      {:post, %{"agent_id" => @agent_id}, %{"message_id" => "om_source"}, card, uuid}
    )

    assert String.starts_with?(uuid, "pc-") and String.length(uuid) <= 50
    assert body(card) =~ ~r/正在处理 · 已用 \d+秒/
    assert body(card) =~ "搜索网页：季度营收"
    refute body(card) =~ "web.search"

    Activity.put(working([@source], tool("fs.read_file", "call-2", "report.md")))
    settle_receive({:patch, "om_card", card})
    assert body(card) =~ "读取文件：report.md"
    assert body(card) =~ "- 搜索网页：季度营收"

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
      SystemsClock.run_for(6_000)
    end

    Activity.put(%{"state" => "stopped"})
    SystemsClock.run_for(10_000)

    patches = drain_patches([])
    assert length(patches) <= 17
    assert List.last(patches) =~ "已完成"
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
    assert body(card) =~ "处理中"
    refute body(card) =~ "对方的问题"
  end

  test "a step stops showing once another chat's message joins the activation", c do
    Activity.put(working([@source], tool("web.search", "call-1", "我们的问题")))
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)
    settle_receive({:post, _, _, card, _})
    assert body(card) =~ "正在处理 · 已用"
    assert body(card) =~ "搜索网页：我们的问题"

    Activity.put(working([@source, @other_chat_source], tool("web.search", "call-2", "对方的问题")))
    settle_receive({:patch, "om_card", card})
    assert body(card) =~ "\n处理中"
    refute body(card) =~ "对方的问题"
  end

  test "a message the Router has not reached yet gets no card", c do
    Activity.put(working([@other_chat_source], tool("web.search", "call-1", "q")))
    LarkSuiteProgressCardActor.activate(c.pid, c.source, @session_id)

    settle_refute_receive({:post, _, _, _, _}, 30_000)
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
