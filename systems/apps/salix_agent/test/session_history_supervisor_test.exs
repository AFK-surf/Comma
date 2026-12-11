defmodule SalixAgent.SessionHistorySupervisorTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.SessionHistory.Scheduler
  alias SalixAgent.SessionHistory.Supervisor, as: HistorySupervisor
  alias SalixAnalytics.SessionHistoryIndex

  defmodule BlockingTransferPlug do
    require SystemsRuntime.Proc
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, owner: owner) do
      {:ok, body, conn} = read_body(conn)

      if String.starts_with?(body, "INSERT INTO ") do
        SystemsRuntime.Proc.send(owner, {:transfer_holding, SystemsRuntime.Proc.self()})

        SystemsRuntime.Proc.receive do
          :release -> :ok
        end
      end

      send_resp(conn, 200, "")
    end
  end

  # Only the Agent's ring node indexes its Sessions, so history work on a node
  # must come back after its supervisor fails.
  test "the history supervisor restarts after it fails" do
    # The test configuration turns history work off; this test starts it.
    old = SystemsRuntime.get_env(:salix_agent, :session_history_enabled)
    SystemsRuntime.put_env(:salix_agent, :session_history_enabled, true)
    on_exit(fn -> SystemsRuntime.put_env(:salix_agent, :session_history_enabled, old) end)
    [spec] = HistorySupervisor.children()
    start_supervised!(spec)
    first = Process.whereis(HistorySupervisor)
    assert is_pid(first)

    # A supervisor fails by stopping its children and then exiting, as it
    # does when a child exceeds its restart intensity.
    :ok = SystemsRuntime.Supervisor.stop(first, :crashed)

    settle_until(fn ->
      case Process.whereis(HistorySupervisor) do
        pid when is_pid(pid) and pid != first -> true
        _ -> false
      end
    end)

    second = Process.whereis(HistorySupervisor)
    assert is_pid(second) and second != first
    assert is_pid(Process.whereis(SalixAgent.SessionHistory.Worker))
  end

  test "background transfers at full scheduler concurrency cannot starve foreground search" do
    old_enabled = SystemsRuntime.get_env(:salix_agent, :session_history_enabled)
    old_ch = SystemsRuntime.get_env(:salix_analytics, :clickhouse)
    SystemsRuntime.put_env(:salix_agent, :session_history_enabled, true)

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_agent, :session_history_enabled, old_enabled)

      if old_ch == nil,
        do: SystemsRuntime.delete_env(:salix_analytics, :clickhouse),
        else: SystemsRuntime.put_env(:salix_analytics, :clickhouse, old_ch)
    end)

    [spec] = HistorySupervisor.children()
    start_supervised!(spec)

    owner = SystemsRuntime.Proc.self()

    bandit =
      start_supervised!(
        {Bandit,
         plug: {BlockingTransferPlug, owner: owner},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]},
        id: {__MODULE__, :pool_isolation_bandit}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

    SystemsRuntime.put_env(:salix_analytics, :clickhouse,
      base_url: "http://127.0.0.1:#{port}/",
      database: "salix_test"
    )

    doc = %{
      "seq" => 1,
      "part" => 0,
      "text" => "payload",
      "kind" => "tool_result",
      "tool_name" => "env.exec",
      "label" => ["agent_private"]
    }

    concurrency = Scheduler.limit()

    holders =
      for i <- 1..concurrency do
        SystemsRuntime.Task.async(fn ->
          result = SessionHistoryIndex.transfer("agt-#{i}", "ses-#{i}", [doc])
          SystemsRuntime.Proc.send(owner, {:holder_finished_early, i, result})
          result
        end)
      end

    handler_pids =
      for _ <- 1..concurrency do
        SystemsRuntime.Proc.receive do
          {:transfer_holding, pid} ->
            pid

          {:holder_finished_early, i, result} ->
            flunk("transfer holder #{i} exited before occupying TransferHTTP: #{inspect(result)}")
        end
      end

    try do
      assert {:ok, []} =
               SessionHistoryIndex.search("agt-fg", "ses-fg", ["needle"], 10, 11, 0, 5)
    after
      Enum.each(handler_pids, &SystemsRuntime.Proc.send(&1, :release))
      Enum.each(holders, &Task.await(&1, :infinity))
    end
  end
end
