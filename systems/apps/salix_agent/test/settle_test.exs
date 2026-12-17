defmodule SalixAgent.TestSupport.SettleTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  require SystemsRuntime.Proc, as: Proc

  test "pending work can arm a timer before the clock moves" do
    parent = Proc.self()
    start = SystemsClock.monotonic_time(:millisecond)

    # Release the pending reply on the first settle, so the worker cannot
    # win a race with a clock jump that skips the initial settle.
    worker =
      Proc.spawn_link(fn ->
        SystemsClock.awaiting(:reply)

        Proc.receive do
          {:trace, ^parent, :call, {SystemsClock, :settle, []}} ->
            SystemsClock.send_after(parent, :expired, 1_000)
            SystemsClock.replied(:reply)
        end
      end)

    trace = :trace.session_create(:settle_after, worker, [])

    try do
      1 = :trace.function(trace, {SystemsClock, :settle, 0}, true, [])
      :trace.process(trace, parent, true, [:call])
      settle_after(2_500)
    after
      :trace.session_destroy(trace)
    end

    assert_received :expired
    assert SystemsClock.monotonic_time(:millisecond) == start + 2_500
  end

  test "one jump does not run a second timer armed by the first" do
    parent = Proc.self()

    worker =
      Proc.spawn_link(fn ->
        Proc.receive do
          :first ->
            Proc.send(parent, :first)
            SystemsClock.send_after(parent, :second, 1_000)
        end
      end)

    SystemsClock.send_after(worker, :first, 1_000)
    settle_after(2_500)

    assert_received :first
    refute_received :second

    settle_after(1_000)
    assert_received :second
  end
end
