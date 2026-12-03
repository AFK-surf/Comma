defmodule SalixAgent.CmftExternalInputTest do
  @moduledoc false
  use SystemsClock.Case, async: false

  alias SalixAgent.AgentActor.SessionDelivery
  alias SalixAgent.{InternalSession, InternalSessionFleet, InternalSessionStore}
  alias SalixStore.Keys

  # The CMFT inbound dispatcher of the test: the station acks at once.
  defmodule Dispatcher do
    def maybe_dispatch_staged_delivery(_agent_id, _entry, _opts),
      do: {:cmft_forward, fn -> {:ok, %{"ok" => true}} end}
  end

  @session "ses1_0000000000000091001"

  setup do
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    previous_dispatcher = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)
    previous_line = SystemsRuntime.get_env(:salix_store, :seal_line_bytes)
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, Dispatcher)
    # Small segments: a few inputs fill one, so a short test has the many
    # archived segments of a Router that has run for weeks.
    SystemsRuntime.put_env(:salix_store, :seal_line_bytes, 2_048)

    on_exit(fn ->
      restore(:salix_agent, :cmft_inbound_dispatcher, previous_dispatcher)
      restore(:salix_store, :seal_line_bytes, previous_line)
    end)

    SalixAgent.TestSupport.stop_all_agents()
    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id)
    %{agent_id: agent_id}
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp stage(agent_id, n) do
    source = "src_#{n}"

    SessionDelivery.stage(
      agent_id,
      %{
        source_message_id: source,
        payload: %{
          session_id: @session,
          kind: "user",
          role: "user",
          content: "input #{n} " <> String.duplicate("x", 200),
          trusted_origin: %{"provider" => "internal", "source_message_id" => source}
        }
      },
      cmft_check: true
    )
  end

  defp archive_all(agent_id, left \\ 64)
  defp archive_all(_agent_id, 0), do: flunk("archive target did not finish")

  defp archive_all(agent_id, left) do
    case InternalSessionStore.archive_pending(agent_id, @session) do
      {:ok, :archived} -> archive_all(agent_id, left - 1)
      {:ok, :nothing_to_archive} -> :ok
    end
  end

  # Archived segment objects this Session's reads fetched since the last reset.
  defp segment_gets(agent_id) do
    prefix = Keys.agent_internal_runtime_session_segments_prefix(agent_id, @session)

    Enum.count(SalixStore.S3.Fake.read_log(), fn
      {:get, key} -> String.starts_with?(key, prefix)
      _other -> false
    end)
  end

  defp stage_archived(agent_id, range) do
    for n <- range do
      assert {:ok, :committed, []} = stage(agent_id, n)
      if rem(n, 10) == 0, do: archive_all(agent_id)
    end

    archive_all(agent_id)
  end

  defp cold_read_gets(agent_id) do
    SalixStore.S3.Fake.reset_read_log()
    {:ok, session} = InternalSessionStore.read(agent_id, @session)
    {segment_gets(agent_id), session}
  end

  test "a long-running CMFT Session stays bounded: inputs commit on the owner's revision and a cold read hydrates only its recent window",
       %{agent_id: agent_id} do
    stage_archived(agent_id, 1..120)
    {early_gets, _session} = cold_read_gets(agent_id)

    # An input commits, is absorbed and is acknowledged over the revision the
    # owner holds. Only the first write after an archive publication reads
    # the Session back (every 10 inputs here), and that read is the window.
    SalixStore.S3.Fake.reset_read_log()
    stage_archived(agent_id, 121..240)
    staged_gets = segment_gets(agent_id)

    {gets, session} = cold_read_gets(agent_id)
    segments = length(InternalSessionStore.normalized_catalog(session))
    assert segments >= 60
    assert gets <= div(segments, 4)
    assert gets <= early_gets + 2
    # 12 publications, each read back once, over a window at most twice its
    # final size.
    assert staged_gets <= 2 * 12 * gets
    assert InternalSession.query(session, :input_queue_length) == 0

    # The kernel started a generation after the acknowledged input past the
    # retained window.
    last_ack = InternalSession.last_ack_message_id(session)
    compacted = InternalSession.compacted_through(session)
    assert %{"reason" => "external_runtime"} = InternalSession.get(session, :handover)
    assert is_integer(compacted) and compacted > 0 and compacted < last_ack

    messages = InternalSession.get(session, :messages)
    acked = Enum.count(messages, &(&1[:id] > compacted and &1[:id] <= last_ack))
    unacked = Enum.count(messages, &(&1[:id] > last_ack))
    assert acked in 16..32
    assert unacked in 32..64
    assert length(messages) == acked + unacked

    # The current turn still names its people.
    assert [%{"source_message_id" => "src_240"}] =
             InternalSession.current_turn_trusted_origins(session, ["src_240"])

    # Nothing left the history.
    {:ok, full} = InternalSessionStore.transcript(agent_id, session, :full)

    sources =
      full.messages
      |> Enum.map(&(&1["source_message_id"] || &1[:source_message_id]))
      |> Enum.filter(&is_binary/1)

    assert sources == Enum.map(1..240, &"src_#{&1}")
  end

  defp bound_call(agent_id, source) do
    InternalSessionFleet.execute_bound_tool(
      agent_id,
      @session,
      "fs.list_files",
      %{"prefix" => "/"},
      source_message_ids: [source],
      requester_source_message_ids: [source]
    )
  end

  test "bound tool calls read and commit on the owner's revision", %{agent_id: agent_id} do
    stage_archived(agent_id, 1..60)

    # The first write after the archive publication reads the window back;
    # every call after it works on the owner's revision.
    assert {:ok, _result} = bound_call(agent_id, "src_60")
    SalixStore.S3.Fake.reset_read_log()
    for _ <- 1..5, do: assert({:ok, _result} = bound_call(agent_id, "src_60"))
    assert segment_gets(agent_id) == 0
  end

  test "a write through the plain store API since the owner's revision loses nothing",
       %{agent_id: agent_id} do
    for n <- 1..20, do: assert({:ok, :committed, []} = stage(agent_id, n))
    {:ok, before} = InternalSessionStore.read_revision(agent_id, @session)

    # Nothing else writes the Session now: the owner holds `before`. The
    # write moves the stored revision past it, as a tool's direct capability
    # admission does.
    foreign = %{
      "type" => "session_event",
      "session_id" => @session,
      "event_id" => "foreign-write",
      "kind" => "test_note",
      "source" => "test",
      "event" => %{},
      "created_at" => 1
    }

    assert {:ok, _} = InternalSessionStore.prepare_commit(agent_id, @session, [foreign])

    # The call commits over the stored revision, and so does the next input.
    assert {:ok, %{id: call_id} = result} = bound_call(agent_id, "src_20")
    assert {:ok, :committed, []} = stage(agent_id, 21)

    {:ok, stored} = InternalSessionStore.read_revision(agent_id, @session)
    assert stored.revision > before.revision + 2
    session = stored.state

    # The foreign write, the call's events and the input are all there. A
    # call that finished at once may commit none; one still running commits
    # its start.
    assert Enum.any?(InternalSession.get(session, :events), &(&1["event_id"] == "foreign-write"))

    for %{"tool_call_id" => ^call_id} <- result[:events] || [] do
      found = InternalSession.lookup_async_call(session, call_id)
      assert match?({:ok, _}, found) or match?({:archived, _}, found)
    end

    assert [%{"source_message_id" => "src_21"}] =
             InternalSession.current_turn_trusted_origins(session, ["src_21"])
  end
end
