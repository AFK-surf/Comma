defmodule SalixAgent.SessionResidencyTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle
  require SystemsRuntime.Proc
  alias SalixAgent.SessionResidency, as: Residency

  defmodule Actor do
    use GenServer
    def start_link(owner), do: GenServer.start_link(__MODULE__, owner)
    def init(owner), do: {:ok, owner}

    def handle_call(:hold, from, owner) do
      SystemsRuntime.Proc.send(owner, {:held, from})
      {:noreply, owner}
    end

    def handle_call(:ping, _from, owner), do: {:reply, :pong, owner}

    def handle_info(:residency_evict, owner) do
      SystemsRuntime.Proc.send(owner, {:eviction_requested, SystemsRuntime.Proc.self()})
      {:noreply, owner}
    end
  end

  setup do
    controller = SystemsRuntime.Proc.whereis(Residency)
    if controller, do: :sys.suspend(controller, :infinity)

    on_exit(fn ->
      if controller && SystemsRuntime.Proc.alive?(controller),
        do: :sys.resume(controller, :infinity)
    end)

    # Pure runner creates the application-owned table; umbrella execution
    # uses the application's existing owner and touches only these test PIDs.
    if :ets.whereis(Residency) == :undefined, do: Residency.create_table()
    {:ok, pid} = start_supervised({Actor, SystemsRuntime.Proc.self()})
    :ets.insert(Residency, {pid, %{}, true})
    on_exit(fn -> if :ets.whereis(Residency) != :undefined, do: Residency.unregister(pid) end)
    table = :ets.new(:residency_policy, [:public, :ordered_set])
    :ets.insert(table, {pid, %{}, true})
    %{pid: pid, table: table}
  end

  test "an admitted call pins the actor through its reply", %{pid: pid} do
    task = SystemsRuntime.Task.async(fn -> Residency.call(pid, :hold, 1000) end)
    settle_receive({:held, from})
    assert Residency.second_chance(pid) == :referenced
    assert Residency.second_chance(pid) == :pinned
    refute Residency.close(pid)
    GenServer.reply(from, :ok)
    assert settled_await(task) == :ok
    assert Residency.second_chance(pid) == :candidate
    assert Residency.close(pid)
    assert Residency.call(pid, :ping, 1000) == {:error, :session_actor_retiring}
    assert Residency.cast(pid, :wake) == {:error, :session_actor_retiring}
    assert Residency.reopen(pid)
    assert Residency.call(pid, :ping, 1000) == :pong
  end

  test "pressure, hysteresis, no-progress and read failure drive bounded admission", %{
    pid: pid,
    table: table
  } do
    state = %{
      table: table,
      cursor: :pressure,
      monitors: %{pid => SystemsRuntime.Proc.make_ref()},
      sample: fn -> {:ok, %{used: 50, limit: 100}} end,
      interval: 60_000,
      high: 0.8,
      low: 0.65,
      batch: 2,
      pressure: false,
      previous: nil,
      attempted: false,
      stalled: false
    }

    {:noreply, state} = Residency.handle_info(:tick, state)
    assert Residency.admission(table) == :ok
    settle_refute_receive({:eviction_requested, _}, 10)
    state = %{state | sample: fn -> {:ok, %{used: 85, limit: 100}} end}
    {:noreply, state} = Residency.handle_info(:tick, state)
    assert Residency.admission(table) == {:error, :session_memory_pressure}
    settle_refute_receive({:eviction_requested, _}, 10)
    {:noreply, state} = Residency.handle_info(:tick, state)
    settle_receive({:eviction_requested, ^pid})
    {:noreply, state} = Residency.handle_cast(:evicted, state)
    {:noreply, state} = Residency.handle_info(:tick, state)
    assert state.stalled
    settle_refute_receive({:eviction_requested, _}, 10)

    {:noreply, state} =
      Residency.handle_info(:tick, %{state | sample: fn -> {:ok, %{used: 70, limit: 100}} end})

    # Between the marks eviction continues, but new sessions are admitted: a
    # node that cannot get below the low mark must not refuse them forever.
    assert state.pressure
    assert Residency.admission(table) == :ok

    {:noreply, state} =
      Residency.handle_info(:tick, %{state | sample: fn -> {:ok, %{used: 60, limit: 100}} end})

    refute state.pressure
    assert Residency.admission(table) == :ok
    Residency.handle_info(:tick, %{state | sample: fn -> raise "unavailable" end})
    assert Residency.admission(table) == {:error, :session_memory_pressure}
  end

  test "over the high mark, where memory is goes to the log once per interval", %{table: table} do
    me = SystemsRuntime.Proc.self()

    state = %{
      table: table,
      cursor: :"$end_of_table",
      monitors: %{},
      sample: fn -> {:ok, %{used: 50, limit: 100}} end,
      interval: 60_000,
      high: 0.8,
      low: 0.65,
      batch: 2,
      pressure: false,
      previous: nil,
      attempted: false,
      stalled: false,
      report: fn sample -> SystemsRuntime.Proc.send(me, {:reported, sample.used}) end,
      report_interval: 300_000,
      reported_at: nil
    }

    {:noreply, state} = Residency.handle_info(:tick, state)
    settle_refute_receive({:reported, _}, 10)

    over = %{state | sample: fn -> {:ok, %{used: 85, limit: 100}} end}
    {:noreply, state} = Residency.handle_info(:tick, over)
    settle_receive({:reported, 85})
    {:noreply, state} = Residency.handle_info(:tick, state)
    settle_refute_receive({:reported, _}, 10)

    SystemsClock.advance(300_000)
    {:noreply, state} = Residency.handle_info(:tick, state)
    settle_receive({:reported, 85})

    # A report that raises leaves residency control as it was.
    SystemsClock.advance(300_000)
    {:noreply, state} = Residency.handle_info(:tick, %{state | report: fn _ -> raise "boom" end})
    assert Residency.admission(table) == {:error, :session_memory_pressure}
    assert state.pressure
  end

  test "the memory report names the process with the longest mailbox and no content" do
    flooded =
      SystemsRuntime.Proc.spawn(fn ->
        SystemsRuntime.Proc.receive do
          :never -> :ok
        end
      end)

    secret = "tenant-secret-" <> String.duplicate("x", 64)
    for _ <- 1..500, do: SystemsRuntime.Proc.send(flooded, {:payload, secret})

    report = SalixAgent.MemoryReport.build(%{used: 85, limit: 100, reclaimable: 0})
    SystemsRuntime.Proc.exit(flooded, :kill)

    assert report.container_used_bytes == 85
    assert report.beam.total > 0
    assert report.process_count > 0
    assert length(report.top_by_memory) == 10

    [top | _] = report.top_by_message_queue
    assert top.pid == inspect(flooded)
    assert top.message_queue_len >= 500
    assert is_binary(top.current_function)
    refute inspect(report) =~ "tenant-secret"
  end

  test "the memory report sums memory spread over many small processes by initial call" do
    holders =
      for _ <- 1..200 do
        {:ok, pid} = :proc_lib.start(__MODULE__, :hold, [List.duplicate(:x, 16_000)])
        pid
      end

    report = SalixAgent.MemoryReport.build(%{used: 85, limit: 100, reclaimable: 0})
    Enum.each(holders, &SystemsRuntime.Proc.exit(&1, :kill))

    kind =
      Enum.find(report.top_by_initial_call, &(&1.initial_call == "#{inspect(__MODULE__)}.hold/1"))

    assert kind.process_count == 200
    assert kind.memory_bytes >= 200 * 16_000 * 2 * :erlang.system_info(:wordsize)
    assert kind.max_memory_bytes < kind.memory_bytes
  end

  @doc false
  def hold(list) do
    :proc_lib.init_ack({:ok, SystemsRuntime.Proc.self()})

    SystemsRuntime.Proc.receive do
      :never -> list
    end
  end
end
