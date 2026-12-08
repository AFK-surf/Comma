defmodule SalixAgent.LiveLlmFaultRecoveryTest do
  @moduledoc """
  A worker finishes a short task with a real model when the provider fails in
  the middle of it.

  The task and its checks are `SalixAgent.FaultRecoveryTask`, the same as in
  `SalixAgent.FaultRecoveryTest`. Here a real model does the task, so the test
  also covers what that model does after the fault. A worker that stops
  without the two files spends the task budget, and the test fails.

  Opt in with `--include live_llm` and the `SalixAgent.LiveLlmTestSupport`
  credentials. The provider must take a Bearer credential.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.FaultRecoveryTask, as: RecoveryTask
  alias SalixAgent.LiveLlmTestSupport, as: Live
  alias SalixAgent.ProviderFaultProxy, as: Proxy

  @moduletag :live_llm
  @moduletag timeout: 300_000

  @task_budget_ms 120_000

  setup_all do
    {:ok, llm: Live.llm_config!()}
  end

  setup do
    on_exit(Live.install_runtime!())
    :ok
  end

  test "without a fault, the worker writes both files", %{llm: llm} do
    assert Enum.all?(run_task!(llm, nil), &is_nil(&1.fault))
  end

  test "overload reported inside an HTTP 200 answer does not stop the task", %{llm: llm} do
    assert RecoveryTask.recovered?(run_task!(llm, :overloaded_in_answer), :overloaded_in_answer)
  end

  test "an HTTP 429 answer does not stop the task", %{llm: llm} do
    assert RecoveryTask.recovered?(run_task!(llm, :rate_limited), :rate_limited)
  end

  test "an HTTP 503 answer does not stop the task", %{llm: llm} do
    assert RecoveryTask.recovered?(run_task!(llm, :server_error), :server_error)
  end

  test "a stream that ends without its terminal event does not stop the task", %{llm: llm} do
    assert RecoveryTask.recovered?(run_task!(llm, :stream_ends_early), :stream_ends_early)
  end

  # Runs the task to its two files and returns the requests the proxy saw.
  defp run_task!(llm, fault) do
    proxy = Proxy.start!(upstream: llm.base_url, headers: provider_headers(llm), fault: fault)
    agent = SalixAgent.TestSupport.new_agent_id()
    task = RecoveryTask.new(agent)

    Live.configure!(agent, %{llm | base_url: proxy.url})
    RecoveryTask.deliver!(task, SalixStore.Ids.new_session_id())
    await_done!(task, proxy)

    calls = Proxy.calls(proxy)
    # The measured cost of this case up to its second file, for the run's log.
    IO.puts(
      "live fault recovery: fault=#{inspect(fault)} requests=#{length(calls)} " <>
        "usage=#{inspect(Proxy.usage(proxy))}"
    )

    calls
  end

  defp provider_headers(llm) do
    [
      {"authorization", "Bearer " <> System.fetch_env!(llm.api_key_env)}
      | Enum.to_list(llm.default_headers)
    ]
  end

  defp await_done!(task, proxy) do
    Live.eventually(
      fn -> if RecoveryTask.done?(task), do: {:ok, :done}, else: :retry end,
      @task_budget_ms
    )
  rescue
    RuntimeError -> flunk(RecoveryTask.unfinished(task, proxy))
  end
end
