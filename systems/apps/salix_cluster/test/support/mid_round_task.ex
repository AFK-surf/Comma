defmodule SalixCluster.TestSupport.MidRoundTask do
  @moduledoc """
  A worker with a short task whose node stops or dies in the middle of a
  round: the setup and the checks that `SalixCluster.MidRoundRestartTest` and
  `SalixCluster.MidRoundNodeDeathTest` share.

  The task, the provider proxy and the scripted model are those of
  `SalixAgent.FaultRecoveryTest`.
  """

  import ExUnit.Assertions, only: [flunk: 1]
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias SalixAgent.FaultRecoveryTask, as: RecoveryTask
  alias SalixAgent.ProviderFaultProxy, as: Proxy
  alias SalixAgent.LiveLlmTestSupport, as: Live
  alias SalixAgent.{InternalSession, InternalSessionStore, ScriptedTaskModel}
  alias SalixCluster.NodeLifecycle
  alias SalixStore.S3.Fake

  # Clock time, not real time. A case that passes uses none of it.
  @task_budget_ms 300_000

  @doc "A node with no agents, an empty store and the runtime of a live model."
  def setup! do
    SalixAgent.TestSupport.stop_all_agents()
    NodeLifecycle.reset()
    # A fault that an earlier test left in the store must not fail this one.
    start_supervised!(Fake)
    # The recovery pass reads the due work of all Sessions.
    SalixStore.Repo.query!("""
    DO $$
    BEGIN
      UPDATE salix_sessions SET context_revision = NULL WHERE context_revision IS NOT NULL;
      DELETE FROM salix_session_archives;
      DELETE FROM salix_session_contexts;
      DELETE FROM salix_session_handoffs;
      DELETE FROM salix_session_input_dedupe;
      DELETE FROM salix_session_inputs;
      DELETE FROM salix_session_records;
      DELETE FROM salix_session_sources;
      DELETE FROM salix_sessions;
      DELETE FROM salix_agents;
      DELETE FROM salix_capability_requests;
    END $$;
    """)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      NodeLifecycle.reset()
      # A write the test parked must not hold a later test.
      if Fake.paused?(), do: Fake.fail_pause(500)
    end)

    on_exit(Live.install_runtime!())
    :ok
  end

  @doc """
  Gives the task to a new worker whose provider is the proxy. `opts`: `fault`
  (a proxy fault) and `park_second_write` (the second write stays on its way
  to storage).
  """
  def start_task!(opts) do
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

  @doc "Waits on the test clock until `done?` is true."
  def await!(run, done?) do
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

  @doc "The Session has no work left."
  def settled?(run), do: InternalSession.work_reasons(session!(run)) == []

  @doc "How many times the model asked for a file write."
  def writes_asked(run) do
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
