defmodule SalixAgent.CmftExternalDeliveryTest do
  # A CMFT input is kept by the store alone: a pending row before the
  # machine's ack, its dedupe row and frontier after it, both at the owner
  # epoch the delivery started with.
  use SystemsClock.Case, async: false

  alias SalixAgent.{ExternalToolCall, InternalSessionStore}
  alias SalixAgent.AgentActor.SessionDelivery
  alias SalixAgent.InternalSessionStore.PGCodec

  # The CMFT machine of the test: runs the step the test sets in the frame's
  # place (between the pending row and the ack), then answers it.
  defmodule Machine do
    def maybe_dispatch_staged_delivery(_agent_id, entry, _opts) do
      {:cmft_forward,
       fn ->
         {step, answer} = SystemsRuntime.PersistentTerm.get({__MODULE__, :station})
         step.(entry)
         answer
       end}
    end

    def set(step, answer),
      do: SystemsRuntime.PersistentTerm.put({__MODULE__, :station}, {step, answer})
  end

  @session "ses1_0000000000000095001"

  setup do
    previous = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, Machine)

    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase({Machine, :station})

      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :cmft_inbound_dispatcher)
    end)

    SalixAgent.TestSupport.stop_all_agents()
    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id)
    %{agent_id: agent_id}
  end

  defp entry(source, seq) do
    %{
      source_message_id: source,
      conversation_source: %{
        "conversation_id" => "cnv1_0000000000000095001",
        "participant_id" => "ptp1_0000000000000095001",
        "generation" => @session,
        "start_seq" => 0,
        "seq" => seq
      },
      payload: %{
        session_id: @session,
        kind: "user",
        role: "user",
        content: "input " <> source,
        trusted_origin: %{
          "provider" => "slack",
          "source_message_id" => source,
          "source_actor_type" => "provider_user",
          "source_text" => "input " <> source,
          "provider_context" => %{
            "connect_id" => "sl_1",
            "channel_id" => "C1",
            "thread_ts" => "T1"
          }
        }
      }
    }
  end

  defp owner_epoch(agent_id) do
    %{rows: [[epoch]]} =
      SalixStore.Repo.query!("SELECT owner_epoch FROM salix_agents WHERE agent_id = $1", [
        agent_id
      ])

    epoch
  end

  defp revision(agent_id),
    do:
      SalixStore.Repo.query!(
        "SELECT revision FROM salix_sessions WHERE agent_id = $1 AND session_id = $2",
        [agent_id, @session]
      ).rows

  defp stage(agent_id, entry), do: SessionDelivery.stage(agent_id, entry, cmft_check: true)

  # The dedupe key as every release reads it: a row under it is a duplicate.
  defp dedupe_rows(agent_id, source) do
    SalixStore.Repo.query!(
      "SELECT accepted_revision FROM salix_session_input_dedupe WHERE agent_id = $1 AND session_id = $2 AND dedupe_key = $3",
      [agent_id, @session, PGCodec.identity(source)]
    ).rows
  end

  defp rows(agent_id, table) do
    %{rows: [[count]]} =
      SalixStore.Repo.query!(
        "SELECT count(*) FROM #{table} WHERE agent_id = $1 AND session_id = $2",
        [agent_id, @session]
      )

    count
  end

  test "a refused input leaves no row any release reads as a duplicate; its origin is readable before the ack",
       %{agent_id: agent_id} do
    test_pid = SystemsRuntime.Proc.self()

    seen = fn entry ->
      SystemsRuntime.Proc.send(
        test_pid,
        {:before_ack,
         ExternalToolCall.resolve_origins(agent_id, @session, [entry.source_message_id])}
      )
    end

    Machine.set(seen, {:error, {:cmft_inbound_rejected, "busy"}})
    assert {:error, {:cmft_inbound_rejected, "busy"}} = stage(agent_id, entry("src_busy", 1))

    # The machine could read the input's origin while it held the frame.
    assert_received {:before_ack, {:ok, %{"src_busy" => %{"source_text" => "input src_busy"}}, _}}

    # No row under the input's dedupe key (an older release's duplicate
    # check), no acceptance, no frontier.
    assert dedupe_rows(agent_id, "src_busy") == []

    refute match?(
             {:ok, true},
             InternalSessionStore.input_committed?(agent_id, @session, "src_busy")
           )

    assert {:ok, %{}} == InternalSessionStore.load_session_sources(agent_id, @session)
    # A refused first input stores no Session.
    assert {:error, :not_found} = InternalSessionStore.read(agent_id, @session)

    # The retry the machine takes: one accepted dedupe row, the pending row
    # gone, the frontier at the input.
    Machine.set(seen, {:ok, %{"ok" => true}})
    assert {:ok, :committed, []} = stage(agent_id, entry("src_busy", 1))
    assert_received {:before_ack, {:ok, %{"src_busy" => _}, _}}
    assert [[accepted]] = dedupe_rows(agent_id, "src_busy")
    assert is_integer(accepted)
    assert rows(agent_id, "salix_session_input_dedupe") == 1

    assert {:ok, %{"ptp1_0000000000000095001" => %{"seq" => 1}}} =
             InternalSessionStore.load_session_sources(agent_id, @session)

    assert {:ok, :duplicate} = stage(agent_id, entry("src_busy", 1))
    assert rows(agent_id, "salix_session_records") == 0

    # The accepted input stored the Session once, empty: any release's
    # reader finds its frontier and its accepted input there.
    assert {:ok, true} = InternalSessionStore.input_committed?(agent_id, @session, "src_busy")
    {:ok, session} = InternalSessionStore.read(agent_id, @session)
    assert SalixAgent.InternalSession.get(session, :messages) == []

    assert %{"ptp1_0000000000000095001" => %{"seq" => 1}} =
             SalixAgent.InternalSession.conversation_sources(session)

    assert rows(agent_id, "salix_session_contexts") == 1
  end

  test "the machine's turn shows the inputs it took as the Session's active sources until it reports idle",
       %{agent_id: agent_id} do
    alias SalixAgent.AgentActor

    Machine.set(fn _entry -> :ok end, {:error, {:cmft_inbound_rejected, "busy"}})
    assert {:error, {:cmft_inbound_rejected, "busy"}} = stage(agent_id, entry("src_refused", 1))

    Machine.set(fn _entry -> :ok end, {:ok, %{"ok" => true}})
    assert {:ok, :committed, []} = stage(agent_id, entry("src_a", 1))
    assert {:ok, :committed, []} = stage(agent_id, entry("src_b", 2))
    assert {:ok, :duplicate} = stage(agent_id, entry("src_a", 1))

    # Before the machine reports its turn, the Session is idle.
    {:ok, idle} = AgentActor.participant_realtime_snapshot(agent_id, @session)
    assert idle["canonical"]["_active_source_message_ids"] == []

    {:ok, _} = AgentActor.external_activity(agent_id, @session, "working", nil)
    {:ok, working} = AgentActor.participant_realtime_snapshot(agent_id, @session)

    assert %{
             "state" => "active",
             "status" => "is thinking...",
             "_active_source_message_ids" => ["src_a", "src_b"]
           } = working["canonical"]

    # An input the machine takes during the turn joins it.
    assert {:ok, :committed, []} = stage(agent_id, entry("src_c", 3))
    {:ok, steered} = AgentActor.participant_realtime_snapshot(agent_id, @session)

    assert steered["canonical"]["_active_source_message_ids"] == ["src_a", "src_b", "src_c"]

    {:ok, _} = AgentActor.external_activity(agent_id, @session, "idle", nil)
    {:ok, ended} = AgentActor.participant_realtime_snapshot(agent_id, @session)
    assert ended["canonical"]["_active_source_message_ids"] == []
    refute ended["canonical"]["state"] == "active"

    # The next turn shows only what the machine takes after the last one.
    {:ok, _} = AgentActor.external_activity(agent_id, @session, "working", nil)
    {:ok, next} = AgentActor.participant_realtime_snapshot(agent_id, @session)
    assert next["canonical"]["_active_source_message_ids"] == []
  end

  test "a turn the machine keeps reporting holds its inputs past 30 minutes; a lost machine's are dropped",
       %{agent_id: agent_id} do
    alias SalixAgent.{AgentActor, ExternalTurnSources}

    Machine.set(fn _entry -> :ok end, {:ok, %{"ok" => true}})
    assert {:ok, :committed, []} = stage(agent_id, entry("src_long", 1))

    # Time moves only as the test says.
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    {:ok, _} = AgentActor.external_activity(agent_id, @session, "working", nil)

    # A 45-minute tool run: the machine reports the running step every 5 minutes.
    step = %{id: "t1", name: SalixAgent.ActivityEvent.external_tool_name("Bash"), args: %{}}

    for _report <- 1..9 do
      SystemsClock.advance(5 * 60_000)
      {:ok, _} = AgentActor.external_activity(agent_id, @session, "working", nil, step: step)
    end

    {:ok, long} = AgentActor.participant_realtime_snapshot(agent_id, @session)

    assert %{"state" => "active", "_active_source_message_ids" => ["src_long"]} =
             long["canonical"]

    # The machine is lost: no report and no idle for over 30 minutes.
    SystemsClock.advance(31 * 60_000)
    assert ExternalTurnSources.list(agent_id, @session) == []

    {:ok, lost} = AgentActor.participant_realtime_snapshot(agent_id, @session)
    refute lost["canonical"]["state"] == "active"
  end

  test "two first inputs accepted at once store the Session once", %{agent_id: agent_id} do
    Machine.set(fn _entry -> :ok end, {:ok, %{"ok" => true}})
    epoch = owner_epoch(agent_id)

    results =
      [entry("src_first_a", 1), entry("src_first_b", 2)]
      |> Enum.map(fn entry ->
        Task.async(fn ->
          InternalSessionStore.commit_external_delivery(agent_id, @session, entry, epoch)
        end)
      end)
      |> Enum.map(&Task.await(&1, :infinity))

    assert results == [{:ok, :committed}, {:ok, :committed}]
    assert rows(agent_id, "salix_session_contexts") == 1
    assert [[1]] = revision(agent_id)
    assert {:ok, true} = InternalSessionStore.input_committed?(agent_id, @session, "src_first_a")
    assert {:ok, true} = InternalSessionStore.input_committed?(agent_id, @session, "src_first_b")
    refute match?({:ok, true}, InternalSessionStore.input_committed?(agent_id, @session, "src_x"))
  end

  test "an owner superseded before the machine's ack commits nothing", %{agent_id: agent_id} do
    supersede = fn _entry ->
      SalixStore.Repo.query!(
        "UPDATE salix_agents SET owner_epoch = owner_epoch + 1 WHERE agent_id = $1",
        [agent_id]
      )
    end

    Machine.set(supersede, {:ok, %{"ok" => true}})
    assert {:error, {:fenced, _current}} = stage(agent_id, entry("src_fenced", 1))

    assert dedupe_rows(agent_id, "src_fenced") == []
    assert {:ok, %{}} == InternalSessionStore.load_session_sources(agent_id, @session)
    assert rows(agent_id, "salix_session_records") == 0
  end

  test "a same-node reclaim before the machine's ack fences the delivery", %{agent_id: agent_id} do
    reclaim = fn _entry ->
      [[node]] =
        SalixStore.Repo.query!("SELECT owner_node FROM salix_agents WHERE agent_id = $1", [
          agent_id
        ]).rows

      {:ok, owned} =
        SalixStore.Agent.claim(agent_id, node, SalixAgent.State,
          steal: true,
          on_claimed: fn owned -> SalixAgent.OwnershipCell.install(agent_id, owned.epoch) end
        )

      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:reclaimed, owned.epoch})
    end

    Machine.set(reclaim, {:ok, %{"ok" => true}})
    assert {:error, {:fenced, current}} = stage(agent_id, entry("src_reclaimed", 1))
    assert_received {:reclaimed, ^current}
    assert SalixAgent.OwnershipCell.fetch(agent_id) == {:ok, current}

    assert dedupe_rows(agent_id, "src_reclaimed") == []
    assert {:ok, %{}} == InternalSessionStore.load_session_sources(agent_id, @session)
  end

  test "the first delivery to an agent not yet running here commits", %{agent_id: agent_id} do
    refute SalixAgent.Fleet.server_running?(agent_id)

    # The frame's context starts the agent's owner, as the context bundle
    # does for a cold agent.
    start_owner = fn _entry ->
      {:ok, _pid} = SalixAgent.Placement.ensure_started(agent_id, create: false)
    end

    Machine.set(start_owner, {:ok, %{"ok" => true}})
    assert {:ok, :committed, []} = stage(agent_id, entry("src_cold", 1))
    assert [[_accepted]] = dedupe_rows(agent_id, "src_cold")
  end
end
