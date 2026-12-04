defmodule SalixAgent.SessionOwnerRevisionTest do
  @moduledoc false
  # A Session tool call reads and commits on the owner's resident revision.
  # A write through the plain store API since that revision must lose nothing.
  use SystemsClock.Case, async: false

  alias SalixAgent.{InternalSession, InternalSessionFleet, InternalSessionStore}

  @session "ses1_0000000000000091001"

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id)
    %{agent_id: agent_id}
  end

  defp stage(agent_id, n) do
    source = "src_#{n}"

    entry = %{
      source_message_id: source,
      activate_on_admission: false,
      payload: %{
        session_id: @session,
        kind: "user",
        role: "user",
        no_wake: true,
        content: "input #{n}",
        trusted_origin: %{"provider" => "internal", "source_message_id" => source}
      }
    }

    InternalSessionFleet.stage_delivery(agent_id, @session, entry)
  end

  defp tool_call(agent_id, source) do
    InternalSessionFleet.execute_tool(
      agent_id,
      @session,
      "fs.list_files",
      %{"prefix" => "/"},
      source_message_ids: [source]
    )
  end

  test "a write through the plain store API since the owner's revision loses nothing",
       %{agent_id: agent_id} do
    for n <- 1..20, do: assert({:ok, :committed} = stage(agent_id, n))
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
    assert {:ok, %{id: call_id} = result} = tool_call(agent_id, "src_20")
    assert {:ok, :committed} = stage(agent_id, 21)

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

    assert InternalSession.duplicate_delivery?(session, "src_21")
  end
end
