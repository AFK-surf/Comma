defmodule SalixCluster.MidRoundRestartTest do
  @moduledoc """
  A worker finishes a short task when its node stops in the middle of a round
  and a node starts again.

  The node stops as a pod does on a rolling update: `SalixCluster.Drain` stops
  the worker and releases its lease. Then one pass of `SalixCluster.Recovery`
  finds the work of the Session, as the ticker of a running node does.

  The worker and its task are those of `SalixCluster.TestSupport.MidRoundTask`.

  One BEAM node is the node that stops and the node that starts. A node that
  dies without a drain keeps its lease, and the next node has another name:
  `SalixCluster.MidRoundNodeDeathTest` shows that recovery.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  import SalixCluster.TestSupport.MidRoundTask,
    only: [await!: 2, settled?: 1, start_task!: 1, writes_asked: 1]

  alias SalixAgent.FaultRecoveryTask, as: RecoveryTask
  alias SalixAgent.ProviderFaultProxy, as: Proxy
  alias SalixCluster.{Drain, NodeLifecycle, Recovery}
  alias SalixCluster.TestSupport.MidRoundTask
  alias SalixStore.S3.Fake

  defmodule LocalRing do
    @moduledoc false
    def owner(_agent_id), do: Node.self()
    def nodes, do: [Node.self()]
  end

  setup do
    MidRoundTask.setup!()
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
end
