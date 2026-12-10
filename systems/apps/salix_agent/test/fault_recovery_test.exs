defmodule SalixAgent.FaultRecoveryTest do
  @moduledoc """
  A worker finishes a short task when its provider fails in the middle of it,
  through the real provider code and a real HTTP connection on this machine.

  `SalixAgent.ScriptedTaskModel` answers as the model, so the test needs no
  network and no model. `SalixAgent.ProviderFaultProxy` stands between the
  worker and that model and makes a fault after the worker's first step.
  `SalixAgent.LiveLlmFaultRecoveryTest` runs the same task with a real model.

  The last case is the opposite: the provider fails each request, the task
  cannot finish, and the worker must stop with an error.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.FaultRecoveryTask, as: RecoveryTask
  alias SalixAgent.ProviderFaultProxy, as: Proxy
  alias SalixAgent.LiveLlmTestSupport, as: Live
  alias SalixAgent.ScriptedTaskModel

  # Clock time, not real time: the manual clock jumps from timer to timer. A
  # worker that gives up does so after three sets of six requests (40 s).
  @task_budget_ms 300_000

  # A worker of an earlier case keeps timers on the clock the module shares.
  # They would run again while a later case moves the clock.
  setup do
    SalixAgent.TestSupport.stop_all_agents()
    on_exit(&SalixAgent.TestSupport.stop_all_agents/0)
    on_exit(Live.install_runtime!())
    :ok
  end

  test "without a fault, the worker writes both files" do
    assert Enum.all?(run_task!(nil), &is_nil(&1.fault))
  end

  test "overload reported inside an HTTP 200 answer does not stop the task" do
    assert RecoveryTask.recovered?(run_task!(:overloaded_in_answer), :overloaded_in_answer)
  end

  test "an HTTP 429 answer does not stop the task" do
    assert RecoveryTask.recovered?(run_task!(:rate_limited), :rate_limited)
  end

  test "an HTTP 503 answer does not stop the task" do
    assert RecoveryTask.recovered?(run_task!(:server_error), :server_error)
  end

  test "a stream that ends without its terminal event does not stop the task" do
    assert RecoveryTask.recovered?(run_task!(:stream_ends_early), :stream_ends_early)
  end

  # The worker waits 120 s for the first event of a stream, and everything
  # else on the clock runs through that time too. A shorter wait takes the
  # same path in less of the suite's real time.
  test "a stream that never sends its first event does not stop the task" do
    first_event_wait_ms(2_000)
    assert RecoveryTask.recovered?(run_task!(:stream_never_starts), :stream_never_starts)
  end

  # The retries of one request take three faults in a row. Without them, the
  # third failed request is the last one the worker makes for its input.
  test "three faults in a row do not stop the task" do
    calls = run_task!(:rate_limited, times: 3)
    assert Enum.count(calls, &(&1.fault == :rate_limited)) == 3
  end

  # The provider fails each request after the first step, so the task cannot
  # finish. The worker must stop and say so: it must not go on asking, and it
  # must not stop without a sign.
  test "a provider that fails every request stops the worker with an error" do
    run = start_task!(:server_error, times: :every)

    await_gave_up!(run)

    assert [{_first, :written}, {_second, :not_found}] = RecoveryTask.written(run.task)

    {:ok, activity} = SalixAgent.InternalAgentRuntime.get_session_activity(run.agent, run.session)
    assert activity["state"] == "error"
    assert activity["issue"] == "model_connection_failed"

    asked = length(Proxy.calls(run.proxy))
    settle_after(60_000)
    assert length(Proxy.calls(run.proxy)) == asked
  end

  # Runs the task to its two files and returns the requests the proxy saw.
  defp run_task!(fault, proxy_opts \\ []) do
    run = start_task!(fault, proxy_opts)
    await_done!(run.task, run.proxy)
    Proxy.calls(run.proxy)
  end

  # Gives the task to a new worker whose provider is the proxy.
  defp start_task!(fault, proxy_opts \\ []) do
    agent = SalixAgent.TestSupport.new_agent_id()
    session = SalixStore.Ids.new_session_id()
    task = RecoveryTask.new(agent)
    model = ScriptedTaskModel.start!(task.writes)
    proxy = Proxy.start!([upstream: model.url, fault: fault] ++ proxy_opts)

    Live.configure!(agent, %{
      protocol: "chat_completions",
      base_url: proxy.url,
      model: "scripted-task-model",
      max_tokens: 2_000
    })

    RecoveryTask.deliver!(task, session)
    %{agent: agent, session: session, task: task, proxy: proxy}
  end

  defp await_done!(task, proxy) do
    SystemsClock.settle(until: fn -> RecoveryTask.done?(task) end, within: @task_budget_ms)
  rescue
    error -> flunk(RecoveryTask.unfinished(task, proxy) <> Exception.message(error))
  end

  defp await_gave_up!(run) do
    SystemsClock.settle(until: fn -> gave_up?(run) end, within: @task_budget_ms)
  rescue
    error ->
      flunk("""
      the worker did not give up.
      files:    #{inspect(RecoveryTask.written(run.task))}
      requests: #{inspect(Proxy.calls(run.proxy))}
      #{Exception.message(error)}
      """)
  end

  defp first_event_wait_ms(ms) do
    key = :llm_stream_first_event_timeout_ms
    previous = SystemsRuntime.get_env(:salix_agent, key)
    SystemsRuntime.put_env(:salix_agent, key, ms)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, key, previous),
        else: SystemsRuntime.delete_env(:salix_agent, key)
    end)
  end

  # The Session has stopped asking the model about this input.
  defp gave_up?(%{agent: agent, session: session}) do
    case SalixAgent.InternalSessionStore.read(agent, session) do
      {:ok, state} -> SalixAgent.InternalSession.llm_failures_exhausted?(state)
      {:error, _not_yet} -> false
    end
  end
end
