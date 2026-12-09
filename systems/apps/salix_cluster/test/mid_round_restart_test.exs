defmodule SalixCluster.MidRoundRestartTest do
  @moduledoc """
  A worker finishes a short task when its node stops in the middle of a round
  and a node starts again.

  The node stops as a pod does on a rolling update: `SalixCluster.Drain` stops
  the worker and releases its lease. Then one pass of `SalixCluster.Recovery`
  finds the work of the Session, as the ticker of a running node does.

  The task, the provider proxy and the scripted model are those of
  `SalixAgent.FaultRecoveryTest`.

  One BEAM node is the node that stops and the node that starts. A node that
  dies without a drain keeps its lease, and the next node has another name.
  These cases do not show that recovery.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.FaultRecoveryTask, as: RecoveryTask
  alias SalixAgent.ProviderFaultProxy, as: Proxy
  alias SalixAgent.LiveLlmTestSupport, as: Live
  alias SalixAgent.{InternalSession, InternalSessionStore, ScriptedTaskModel}
  alias SalixCluster.{Drain, NodeLifecycle, Recovery}
  alias SalixStore.S3.Fake

  # Clock time, not real time. A case that passes uses none of it.
  @task_budget_ms 300_000

  defmodule LocalRing do
    @moduledoc false
    def owner(_agent_id), do: Node.self()
    def nodes, do: [Node.self()]
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    NodeLifecycle.reset()
    # A fault that an earlier test left in the store must not fail this one.
    start_supervised!(Fake)
    # The recovery pass reads the due work of all Sessions.
    SalixStore.Repo.query!("TRUNCATE salix_agents, salix_capability_requests CASCADE")

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      NodeLifecycle.reset()
      # A write the test parked must not hold a later test.
      if Fake.paused?(), do: Fake.fail_pause(500)
    end)

    on_exit(Live.install_runtime!())
    :ok
  end

  # The provider has the request of the second step and has not answered.
  test "a node that stops during a model call does not stop the task" do
    run = start_task!(fault: :stream_never_starts)
    await!(run, fn -> Enum.any?(Proxy.calls(run.proxy), & &1.fault) end)

    restart_node!()

    await!(run, fn -> RecoveryTask.done?(run.task) end)
  end

  # The second write is on its way to storage and never gets there. The
  # runtime reports the call as failed and does not repeat it: the model does.
  test "a node that stops during a tool call reports the call as failed" do
    run = start_task!(park_second_write: true)
    await!(run, &Fake.paused?/0)

    restart_node!()

    await!(run, fn -> RecoveryTask.done?(run.task) end)
    assert writes_asked(run) == 3
  end

  # The second write gets to storage after the node stopped, so its result
  # reached no Session. The next node finds the write and reports it as done.
  test "a write that lands after the node stopped is not asked for again" do
    run = start_task!(park_second_write: true)
    await!(run, &Fake.paused?/0)

    restart_node!(fn -> :ok = Fake.release_pause() end)

    await!(run, fn -> settled?(run) end)
    assert RecoveryTask.done?(run.task)
    assert writes_asked(run) == 2
  end

  # Stops the node, then finds the Sessions' work as the next node does.
  # `while_down` runs between the two.
  defp restart_node!(while_down \\ fn -> :ok end) do
    assert {:ok, %{failed: []}} = Drain.drain(ring: LocalRing)
    NodeLifecycle.reset()
    while_down.()

    assert {:ok, _summary} =
             Recovery.sweep_once(oauth_purge: false, local_file_ref_cleanup: false)
  end

  # Gives the task to a new worker whose provider is the proxy.
  defp start_task!(opts) do
    agent = SalixAgent.TestSupport.new_agent_id()
    session = SalixStore.Ids.new_session_id()
    task = RecoveryTask.new(agent)
    [_first, {second_path, _content}] = task.writes

    before_write =
      if opts[:park_second_write],
        do: park_once(second_path, SalixStore.Keys.agent_workspace_state(agent)),
        else: fn _path -> :ok end

    model = ScriptedTaskModel.start!(task.writes, before_write: before_write)
    proxy = Proxy.start!(upstream: model.url, fault: opts[:fault])

    Live.configure!(agent, %{
      protocol: "chat_completions",
      base_url: proxy.url,
      model: "scripted-task-model",
      max_tokens: 2_000
    })

    RecoveryTask.deliver!(task, session)
    %{agent: agent, session: session, task: task, proxy: proxy}
  end

  # Before the model first asks for the write of `path`, parks the next write
  # of the workspace. The model asks again after a failure: that write goes
  # through.
  defp park_once(path, workspace_key) do
    parked = :atomics.new(1, [])

    fn
      ^path ->
        if :atomics.exchange(parked, 1, 1) == 0, do: Fake.set_fault({:pause, :put, workspace_key})

      _other ->
        :ok
    end
  end

  defp await!(run, done?) do
    SystemsClock.settle(until: done?, within: @task_budget_ms)
  rescue
    error ->
      flunk("""
      the worker did not get there.
      files:    #{inspect(RecoveryTask.written(run.task))}
      requests: #{inspect(Proxy.calls(run.proxy))}
      #{Exception.message(error)}
      """)
  end

  # The Session has no work left.
  defp settled?(run), do: InternalSession.work_reasons(session!(run)) == []

  # How many times the model asked for a file write.
  defp writes_asked(run) do
    calls =
      for %{tool_calls: [_ | _] = calls} <- InternalSession.get(session!(run), :messages),
          %{"name" => "call"} = call <- calls,
          do: call

    length(calls)
  end

  defp session!(%{agent: agent, session: session}) do
    {:ok, state} = InternalSessionStore.read(agent, session)
    state
  end
end
