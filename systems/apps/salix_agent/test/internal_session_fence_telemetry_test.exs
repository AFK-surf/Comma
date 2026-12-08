defmodule SalixAgent.InternalSessionFenceTelemetryTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  import SystemsClock.Assertions, only: [settle_receive: 1]

  alias SalixAgent.{InternalSessionActor, InternalSessionStore, OwnershipCell}
  alias SalixAgent.InternalSessionStore.PGCodec
  alias SalixStore.Repo

  @session "ses1_0000000000000000002"

  defmodule FenceLog do
    @moduledoc false
    def log(%{meta: %{session_fence: fields}}, %{config: %{owner: owner}}),
      do: SystemsRuntime.Proc.send(owner, {:session_fence, fields})

    def log(_event, _config), do: :ok
  end

  @doc false
  def operation(_event, _measurements, metadata, owner) do
    if metadata[:operation] == "session_fence",
      do: SystemsRuntime.Proc.send(owner, {:fence_operation, metadata})
  end

  setup do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    owner = SystemsRuntime.Proc.self()
    handler = {__MODULE__, :session_fence}

    :ok =
      SystemsRuntime.Telemetry.attach(
        handler,
        [:salix, :operation, :stop],
        &__MODULE__.operation/4,
        owner
      )

    :ok = :logger.add_handler(:session_fence_test, FenceLog, %{config: %{owner: owner}})

    on_exit(fn ->
      SystemsRuntime.Telemetry.detach(handler)
      :logger.remove_handler(:session_fence_test)
    end)
  end

  defp owned_session do
    agent = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.SessionFixture.cleanup_on_exit(agent)

    Repo.query!(
      """
      INSERT INTO salix_agents
        (agent_id,tenant_id,group_id,role,config_revision,config_payload,owner_node,owner_epoch,root_revision)
        VALUES ($1,'tenant','group','worker',1,$2,'owner',1,1)
      """,
      [agent, PGCodec.encode(%{})]
    )

    :ok = OwnershipCell.install(agent, 1)
    on_exit(fn -> OwnershipCell.clear(agent) end)

    {:ok, _} =
      Registry.register(SalixAgent.Registry, InternalSessionActor.key(agent, @session), nil)

    assert {:ok, _state} = InternalSessionStore.create(agent, @session)
    assert {:ok, version} = InternalSessionStore.read_revision(agent, @session)

    assert {:ok, staged} =
             InternalSessionStore.write_revision(version, [
               %{"type" => "status", "session_id" => @session, "status" => "active"}
             ])

    {agent, staged}
  end

  defp slow_prerequisite(result) do
    fn ->
      SystemsClock.advance(1_200)
      result
    end
  end

  defp observe(result, owner_ms, freeze_ms, write_ms) do
    started = SystemsClock.monotonic_time()
    SystemsClock.advance(owner_ms + freeze_ms)
    lap = SystemsClock.monotonic_time()
    SystemsClock.advance(write_ms)

    laps = %{
      owner_ms: System.convert_time_unit(owner_ms, :millisecond, :native),
      freeze_ms: System.convert_time_unit(freeze_ms, :millisecond, :native)
    }

    clock = %{kind: "direct", started: started, lap: lap, laps: laps}
    InternalSessionStore.observe_fence("agent", "session", result, clock)
  end

  test "a slow fence is measured and logged by phase" do
    observe({:ok, :revision}, 100, 200, 900)

    assert_received {:fence_operation, %{operation: "session_fence", outcome: "ok"}}

    assert_received {:session_fence,
                     %{
                       agent_id: "agent",
                       session_id: "session",
                       kind: "direct",
                       outcome: "ok",
                       owner_ms: 100,
                       freeze_ms: 200,
                       prerequisite_ms: 0,
                       schedule_ms: 0,
                       write_ms: 900
                     }}
  end

  test "a slow fence names the kernel calls inside its freeze and write steps" do
    {agent, staged} = owned_session()

    assert {:ok, _committed} =
             InternalSessionStore.durable_fence(agent, @session, staged, slow_prerequisite(:ok))

    assert_received {:session_fence, %{freeze_steps: steps, write_steps: write_steps}}
    assert Map.keys(steps) |> Enum.sort() == ~w(activity baseline delta reads view write)a
    assert Map.keys(write_steps) |> Enum.sort() == ~w(kernel_commit notify pg_tx)a
  end

  test "a fast fence is measured and not logged, and a failure counts as one" do
    observe({:error, :stale}, 0, 0, 999)

    assert_received {:fence_operation, %{operation: "session_fence", outcome: "error"}}
    refute_received {:session_fence, _fields}
  end

  test "a caller that does not own the Session is measured as a failed fence" do
    assert {:error, :not_session_owner} =
             InternalSessionStore.durable_fence("agent", @session, nil)

    assert_received {:fence_operation, %{operation: "session_fence", outcome: "error"}}
  end

  test "a fence times its prerequisite apart from its write" do
    {agent, staged} = owned_session()

    assert {:ok, _committed} =
             InternalSessionStore.durable_fence(agent, @session, staged, slow_prerequisite(:ok))

    assert_received {:session_fence,
                     %{kind: "direct", outcome: "ok", prerequisite_ms: 1_200, owner_ms: 0}}
  end

  test "a failed prerequisite is measured" do
    {agent, staged} = owned_session()
    prerequisite = slow_prerequisite({:error, :workspace})

    assert {:error, :workspace} =
             InternalSessionStore.durable_fence(agent, @session, staged, prerequisite)

    assert_received {:session_fence, %{outcome: "error", prerequisite_ms: 1_200, write_ms: 0}}
  end

  test "a started fence times its prerequisite apart from its freeze and splits write steps" do
    {agent, staged} = owned_session()

    assert {:ok, %InternalSessionStore.FenceTask{} = task} =
             InternalSessionStore.start_durable_fence(
               agent,
               @session,
               staged,
               slow_prerequisite(:ok)
             )

    assert {:ok, _committed} = InternalSessionStore.await_durable_fence(task)

    assert_received {:session_fence,
                     %{
                       kind: "started",
                       outcome: "ok",
                       prerequisite_ms: 1_200,
                       write_steps: write_steps
                     }}

    assert Map.keys(write_steps) |> Enum.sort() == ~w(kernel_commit notify pg_tx)a
  end

  test "update freeze skips archive_refs and started fence defers kernel commit until await" do
    {agent, staged} = owned_session()
    pending = InternalSessionStore.PG.freeze(staged, 1)
    assert pending.archive_refs == nil

    assert {:ok, %InternalSessionStore.FenceTask{task: bg_task} = fence} =
             InternalSessionStore.start_durable_fence(agent, @session, staged)

    # Background task returns the uncommitted storage outcome without calling
    # kernel commit, so it completes cleanly without acquiring the kernel mutex.
    assert {:ok,
            {{:storage_committed, %InternalSessionStore.PG.Pending{}, rev}, _clock, bg_steps, _,
             _}} =
             SystemsClock.yield(bg_task, :infinity)

    assert is_integer(rev)
    assert Map.has_key?(bg_steps, :pg_tx)
    assert Map.has_key?(bg_steps, :notify)
    refute Map.has_key?(bg_steps, :kernel_commit)

    # Finishing the storage outcome commits the revision in the kernel.
    assert {:ok, committed} =
             InternalSessionStore.PG.finish_storage({:storage_committed, pending, rev})

    assert committed.revision == rev
    assert is_map(SalixAgent.InternalSession.get(committed.state, :archive_refs))
    _ = fence
  end

  defp trace_kernel_nif(fun) do
    parent = SystemsRuntime.Proc.self()
    tracer = SystemsRuntime.Proc.spawn(fn -> nif_trace_collector(parent, 0, 0, 0, 0) end)

    :erlang.trace_pattern(
      {SalixVerifiedKernel.Native, :session, 2},
      [{:_, [], [{:return_trace}]}],
      [:local]
    )

    :erlang.trace(parent, true, [:call, {:tracer, tracer}])

    try do
      result = fun.()
      delivered = :erlang.trace_delivered(parent)
      settle_receive({:trace_delivered, _, ^delivered})
      SystemsRuntime.Proc.send(tracer, {:stats, parent})
      settle_receive({:nif_trace_stats, calls, returns, bytes_in, bytes_out})
      {result, %{calls: calls, returns: returns, bytes_in: bytes_in, bytes_out: bytes_out}}
    after
      :erlang.trace(parent, false, [:call])
      :erlang.trace_pattern({SalixVerifiedKernel.Native, :session, 2}, false, [:local])
      SystemsRuntime.Proc.exit(tracer, :kill)
    end
  end

  defp nif_trace_collector(parent, calls, returns, bytes_in, bytes_out) do
    SystemsRuntime.Proc.receive do
      {:trace, ^parent, :call, {SalixVerifiedKernel.Native, :session, [_resident, req_bytes]}} ->
        nif_trace_collector(
          parent,
          calls + 1,
          returns,
          bytes_in + byte_size(req_bytes),
          bytes_out
        )

      {:trace, ^parent, :return_from, {SalixVerifiedKernel.Native, :session, 2},
       {_next, resp_bytes}} ->
        nif_trace_collector(
          parent,
          calls,
          returns + 1,
          bytes_in,
          bytes_out + byte_size(resp_bytes)
        )

      {:stats, requester} ->
        SystemsRuntime.Proc.send(
          requester,
          {:nif_trace_stats, calls, returns, bytes_in, bytes_out}
        )
    end
  end

  test "update fence freeze and kernel_commit transfer O(1) NIF bytes from 1k to 10k archive segments" do
    agent = SalixAgent.TestSupport.new_agent_id()

    build_working = fn segment_count ->
      session_id = "ses1_" <> String.pad_leading(Integer.to_string(segment_count), 19, "0")

      archive_refs =
        Map.new(1..segment_count, fn i ->
          {i,
           %{
             "first_seq" => i,
             "last_seq" => i,
             "object_key" => "segments/#{i}.etf.zst",
             "encoding" => "etf_zstd",
             "record_count" => 1,
             "message_count" => 1,
             "uncompressed_bytes" => 64
           }}
        end)

      seed = SalixVerifiedKernel.Session.new(agent, session_id, %{created_at: 1})

      exported =
        try do
          SalixVerifiedKernel.Session.export(seed)
        after
          :ok = SalixVerifiedKernel.Session.release(seed)
        end

      state =
        exported
        |> Map.merge(%{
          archived_through: segment_count,
          compacted_seq: segment_count,
          last_seq: segment_count,
          archive_refs: archive_refs
        })
        |> SalixVerifiedKernel.Session.open()

      cursor =
        try do
          state
          |> SalixVerifiedKernel.Session.start_revision(1)
          |> SalixAgent.InternalSession.write_revision(
            [%{"type" => "status", "session_id" => session_id, "status" => "active"}],
            nil
          )
        after
          :ok = SalixVerifiedKernel.Session.release(state)
        end

      {view, rev, _pending?} = SalixAgent.InternalSession.revision_view(cursor)

      %InternalSessionStore.Revision{
        state: view,
        revision: rev,
        cursor: cursor
      }
    end

    measure = fn working, count ->
      {pending, freeze_nif} =
        trace_kernel_nif(fn ->
          InternalSessionStore.PG.freeze(working, 1)
        end)

      assert pending.archive_refs == nil

      {{:ok, committed}, commit_nif} =
        try do
          trace_kernel_nif(fn ->
            InternalSessionStore.PG.finish_storage({:storage_committed, pending, 2})
          end)
        after
          :ok = SalixAgent.InternalSession.release(pending.candidate.state)
          :ok = SalixAgent.InternalSession.release(pending.candidate.cursor)
        end

      try do
        preserved_refs = SalixAgent.InternalSession.get(committed.state, :archive_refs)
        assert map_size(preserved_refs) == count
        assert Map.has_key?(preserved_refs, count)
      after
        :ok = SalixAgent.InternalSession.release(committed.state)
        :ok = SalixAgent.InternalSession.release(committed.cursor)
      end

      {freeze_nif, commit_nif}
    end

    working_1k = build_working.(1_000)
    working_10k = build_working.(10_000)

    try do
      {freeze_1k, commit_1k} = measure.(working_1k, 1_000)
      {freeze_10k, commit_10k} = measure.(working_10k, 10_000)

      assert freeze_1k.calls > 0
      assert freeze_1k.returns == freeze_1k.calls
      assert freeze_1k.bytes_in > 0
      assert freeze_1k.bytes_out > 0
      assert commit_1k.calls > 0
      assert commit_1k.returns == commit_1k.calls
      assert commit_1k.bytes_in > 0
      assert commit_1k.bytes_out > 0
      assert freeze_10k == freeze_1k
      assert commit_10k == commit_1k
      assert freeze_10k.bytes_in < 4_096
      assert freeze_10k.bytes_out < 4_096
      assert commit_10k.bytes_in < 4_096
      assert commit_10k.bytes_out < 4_096
    after
      :ok = SalixAgent.InternalSession.release(working_1k.cursor)
      :ok = SalixAgent.InternalSession.release(working_10k.cursor)
    end
  end
end
