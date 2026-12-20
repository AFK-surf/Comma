defmodule ProductAnalytics.QueueTest do
  use SystemsClock.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.ProductAnalytics"]

  alias ProductAnalytics.Queue

  defp start_queue(opts) do
    name = Module.concat(__MODULE__, "Queue#{SystemsRuntime.Proc.unique_integer([:positive])}")
    start_supervised!({Queue, Keyword.merge([name: name, flush_ms: 100, retry_ms: 250], opts)})
    name
  end

  test "idle queue does not schedule flushes or invoke exporter" do
    parent = SystemsRuntime.Proc.self()

    name =
      start_queue(
        export: fn entries ->
          SystemsRuntime.Proc.send(parent, {:exported, entries})
          :ok
        end
      )

    assert %{timer: nil} = :sys.get_state(name)
    SystemsClock.advance(5_000)
    assert %{timer: nil} = :sys.get_state(name)
    refute_received {:exported, _}
  end

  test "enqueue wakes queue, flushes in order, and returns to idle" do
    parent = SystemsRuntime.Proc.self()

    name =
      start_queue(
        export: fn entries ->
          SystemsRuntime.Proc.send(parent, {:exported, Enum.map(entries, & &1.id)})
          :ok
        end
      )

    assert Queue.pending_count(name) == 0
    assert :ok = Queue.enqueue(name, %{id: 1})
    assert :ok = Queue.enqueue(name, %{id: 2})
    assert Queue.pending_count(name) == 2

    # Sync cast delivery, then fire the scheduled flush.
    assert %{timer: ref} = :sys.get_state(name)
    refute is_nil(ref)
    SystemsClock.advance(100)
    assert %{timer: nil} = :sys.get_state(name)
    assert Queue.pending_count(name) == 0

    assert_received {:exported, [1, 2]}

    # Advancing further while empty must not poll or export again.
    SystemsClock.advance(5_000)
    assert %{timer: nil} = :sys.get_state(name)
    refute_received {:exported, _}
  end

  test "retryable failure retries up to three attempts then discards and idles" do
    parent = SystemsRuntime.Proc.self()

    name =
      start_queue(
        export: fn entries ->
          SystemsRuntime.Proc.send(parent, {:attempt, Enum.map(entries, & &1.id)})
          {:error, :transient}
        end
      )

    assert :ok = Queue.enqueue(name, %{id: :a})
    _ = :sys.get_state(name)

    SystemsClock.advance(100)
    assert %{attempt: 1, timer: ref1} = :sys.get_state(name)
    refute is_nil(ref1)
    assert_received {:attempt, [:a]}

    SystemsClock.advance(250)
    assert %{attempt: 2, timer: ref2} = :sys.get_state(name)
    refute is_nil(ref2)
    assert_received {:attempt, [:a]}

    SystemsClock.advance(250)
    assert %{attempt: 0, batch: nil, timer: nil} = :sys.get_state(name)
    assert_received {:attempt, [:a]}

    SystemsClock.advance(5_000)
    refute_received {:attempt, _}
  end

  test "rejected export discards immediately without retry" do
    parent = SystemsRuntime.Proc.self()

    name =
      start_queue(
        export: fn entries ->
          SystemsRuntime.Proc.send(parent, {:attempt, Enum.map(entries, & &1.id)})
          {:error, :rejected}
        end
      )

    assert :ok = Queue.enqueue(name, %{id: :bad})
    _ = :sys.get_state(name)

    SystemsClock.advance(100)
    assert %{attempt: 0, batch: nil, timer: nil} = :sys.get_state(name)
    assert_received {:attempt, [:bad]}

    SystemsClock.advance(5_000)
    refute_received {:attempt, _}
  end
end
