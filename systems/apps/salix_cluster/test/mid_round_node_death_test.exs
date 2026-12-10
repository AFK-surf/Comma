defmodule SalixCluster.MidRoundNodeDeathTest do
  @moduledoc """
  A worker finishes a short task when its node dies in the middle of a round
  and a node with another name finds the work.

  A node that dies releases nothing: the agent's lease keeps the name of the
  dead node until it runs out. A pod that Kubernetes replaces has a new name,
  so the next node is not the holder and cannot take the agent before that.

  The worker and its task are those of `SalixCluster.TestSupport.MidRoundTask`.

  One BEAM node is the node that dies and the node that finds the work, so
  `node_dies!/1` gives the lease the name of another node. The worker's
  processes stop one after the other, and none of them writes when it stops.
  A death in the middle of one durable write is not shown here.

  A write that never lands has no case here. The next node reads the same
  storage after a death as after a stop, and `SalixCluster.MidRoundRestartTest`
  shows that it reports the call as failed.

  The lease and the pause between two dispatches of a Session run on the
  database clock, which a test cannot move. `lease_runs_out!/1` moves these
  two instants of the worker instead.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  import SalixCluster.TestSupport.MidRoundTask,
    only: [await!: 2, settled?: 1, start_task!: 1, writes_asked: 1]

  alias SalixAgent.FaultRecoveryTask, as: RecoveryTask
  alias SalixAgent.ProviderFaultProxy, as: Proxy
  alias SalixAgent.{Fleet, OwnershipCell}
  alias SalixCluster.Recovery
  alias SalixCluster.TestSupport.MidRoundTask
  alias SalixStore.S3.Fake

  @dead_node "salix@10.0.0.7"

  setup do
    MidRoundTask.setup!()
  end

  # The provider has the request of the second step and has not answered.
  test "the next node takes the work of a dead node when the lease has run out" do
    run = start_task!(fault: :stream_never_starts)
    await!(run, fn -> Enum.any?(Proxy.calls(run.proxy), & &1.fault) end)
    asked = length(Proxy.calls(run.proxy))

    node_dies!(run)

    # The lease of the dead node still runs: the pass finds the work of the
    # Session and cannot start it here.
    assert %{session_work_rewoken: [], session_work_scanned: 1, session_work_failed: 1} =
             sweep!()

    assert holder(run) == @dead_node
    refute Fleet.running?(run.agent)
    assert length(Proxy.calls(run.proxy)) == asked

    lease_runs_out!(run)
    assert sweep!().session_work_rewoken == [run.agent]

    await!(run, fn -> RecoveryTask.done?(run.task) end)
    assert holder(run) == to_string(Node.self())
  end

  # The second write gets to storage after the node died, so its result
  # reached no Session. The next node finds the write and reports it as done.
  test "a write that lands after the node died is not asked for again" do
    run = start_task!(park_second_write: true)
    await!(run, &Fake.paused?/0)

    node_dies!(run)
    :ok = Fake.release_pause()
    lease_runs_out!(run)
    assert sweep!().session_work_rewoken == [run.agent]

    await!(run, fn -> settled?(run) end)
    assert RecoveryTask.done?(run.task)
    assert writes_asked(run) == 2
  end

  # Stops the worker's processes and keeps its lease, as a node that dies does.
  # The lease gets the name of a node that is not this one: the next node has
  # another name. The cell is the memory of a node: the next node has none.
  defp node_dies!(%{agent: agent}) do
    :ok = Fleet.stop_session_actors(agent)
    :ok = Fleet.stop(agent)
    :ok = OwnershipCell.clear(agent)
    refute Fleet.running?(agent)

    %{num_rows: 1} =
      SalixStore.Repo.query!(
        "UPDATE salix_agents SET owner_node = $2 WHERE agent_id = $1 AND owner_node = $3 AND lease_until > clock_timestamp()",
        [agent, @dead_node, to_string(Node.self())]
      )
  end

  # One pass of the recovery ticker of the node that runs.
  defp sweep! do
    assert {:ok, summary} =
             Recovery.sweep_once(oauth_purge: false, local_file_ref_cleanup: false)

    summary
  end

  # The time of one lease goes by on the database clock.
  defp lease_runs_out!(%{agent: agent}) do
    SalixStore.Repo.query!(
      "UPDATE salix_agents SET lease_until = clock_timestamp() - interval '1 second' WHERE agent_id = $1",
      [agent]
    )

    SalixStore.Repo.query!(
      "UPDATE salix_sessions SET dispatch_after = NULL WHERE agent_id = $1",
      [agent]
    )
  end

  defp holder(%{agent: agent}) do
    {:ok, head} = SalixStore.Agent.peek(agent)
    head.owner_node
  end
end
