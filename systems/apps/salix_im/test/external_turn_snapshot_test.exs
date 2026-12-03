defmodule SalixIM.ExternalTurnSnapshotTest do
  @moduledoc """
  The read path of an external runtime's turn (CMFT):
  `AgentActor.participant_realtime_snapshot/3` neither loads a Session that is
  not resident from storage on each update, nor loses the turn's activity, or
  a draft already on the surface, to `:not_found` before the Session has a
  stored row. A cloud Session's snapshot is unchanged.

  Writing an external draft (`SessionCommand.external_activity/4`) still
  derives its reply scope from the stored Session, so a Session without a row
  gets no draft from it; these tests put the scoped draft on the surface.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{ActivityEvent, AgentActor, DraftSurface, InternalSessionActor}
  alias SalixIM.ConversationParticipantActivity

  @session_id "ses1_0000000000000000977"

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    on_exit(fn -> SalixAgent.TestSupport.stop_all_agents() end)

    agent = SalixAgent.TestSupport.new_agent_id()
    group_id = SalixStore.Ids.group_id_from_agent!(agent)
    tenant_id = SalixStore.Ids.tenant_id_from_group!(group_id)

    SalixAgent.TestSupport.create_control_agent!(agent, %{
      tenant_id: tenant_id,
      group_id: group_id,
      role: "worker"
    })

    {:ok, agent: agent, group_id: group_id}
  end

  test "a Session without a stored row keeps its external activity and a draft on the surface",
       %{agent: agent, group_id: group_id} do
    assert {:error, :not_found} = AgentActor.participant_realtime_snapshot(agent, @session_id)

    {:ok, _} = AgentActor.external_activity(agent, @session_id, "working", "drafting")
    # The external draft write needs the stored Session for its scope.
    assert DraftSurface.get(agent, @session_id) == nil
    assert :changed = DraftSurface.put(agent, @session_id, draft_scope(group_id), "drafting")

    assert {:ok,
            %{
              "canonical" => %{"state" => "stopped", "session_id" => @session_id},
              "activity" => %{"phase" => "messaging", "runtime_kind" => "external"},
              "draft" => %{"text" => "drafting", "status" => "streaming"}
            }} = AgentActor.participant_realtime_snapshot(agent, @session_id)
  end

  test "a cloud round's activity on a Session without a stored row is still not found",
       %{agent: agent} do
    :ok = ActivityEvent.typing(agent, @session_id)
    assert %{"phase" => "messaging"} = SalixAgent.ActivitySurface.get_session(agent, @session_id)
    assert {:error, :not_found} = AgentActor.participant_realtime_snapshot(agent, @session_id)
  end

  test "the turn's Participant gets its draft from a Session that is not resident, without a storage read",
       %{agent: agent, group_id: group_id} do
    commit_idle_session!(agent)
    {:ok, _} = AgentActor.external_activity(agent, @session_id, "working", "drafting")
    scope = draft_scope(group_id)
    assert :changed = DraftSurface.put(agent, @session_id, scope, "drafting")

    {snapshot, reads} = session_reads(fn -> snapshot!(agent) end)
    assert reads == 0

    session_snapshot =
      ConversationParticipantActivity.session_snapshot(
        snapshot["canonical"],
        snapshot["activity"],
        snapshot["draft"]
      )

    status = fn participant_id ->
      ConversationParticipantActivity.status_result(
        group_id,
        scope["conversation_id"],
        participant_id,
        session_snapshot
      )
    end

    assert %{
             "activity" => %{"state" => "stopped"},
             "draft" => %{"text" => "drafting", "response_key" => response_key}
           } = status.(scope["participant_id"])

    assert response_key == scope["response_identity"]

    other = status.("prt1_other_participant")
    refute Map.has_key?(other, "draft")
    refute Map.has_key?(other, "presentation_activity")
  end

  test "an external turn on a stored Session that is not resident is not read from storage",
       %{agent: agent} do
    commit_idle_session!(agent)
    {stored, reads} = session_reads(fn -> snapshot!(agent) end)
    assert reads >= 1

    {:ok, _} = AgentActor.external_activity(agent, @session_id, "working", nil)
    {snapshot, reads} = session_reads(fn -> snapshot!(agent) end)

    assert reads == 0
    assert :not_resident = InternalSessionActor.activity_snapshot(agent, @session_id)
    assert %{"phase" => "thinking", "runtime_kind" => "external"} = snapshot["activity"]

    # The idle Session's canonical activity, as storage would answer it.
    assert Map.take(snapshot["canonical"], ~w(session_id state status _active_source_message_ids)) ==
             Map.take(stored["canonical"], ~w(session_id state status _active_source_message_ids))

    # The turn ends: storage answers again.
    {:ok, _} = AgentActor.external_activity(agent, @session_id, "idle", nil)
    {after_turn, reads} = session_reads(fn -> snapshot!(agent) end)
    assert reads >= 1
    assert after_turn == stored
  end

  test "a resident Session answers an external turn's snapshot from its owner", %{agent: agent} do
    commit_idle_session!(agent)
    {:ok, _pid} = SalixAgent.InternalSessionFleet.ensure_started(agent, @session_id)
    assert {:ok, resident} = InternalSessionActor.activity_snapshot(agent, @session_id)

    {:ok, _} = AgentActor.external_activity(agent, @session_id, "working", nil)

    assert %{"canonical" => ^resident, "activity" => %{"runtime_kind" => "external"}} =
             snapshot!(agent)
  end

  test "a cloud round's activity on a Session that is not resident still reads storage",
       %{agent: agent} do
    commit_idle_session!(agent)
    {stored, _reads} = session_reads(fn -> snapshot!(agent) end)

    :ok = ActivityEvent.typing(agent, @session_id)
    {snapshot, reads} = session_reads(fn -> snapshot!(agent) end)

    assert reads >= 1
    assert snapshot["canonical"] == stored["canonical"]
    assert %{"phase" => "messaging"} = activity = snapshot["activity"]
    refute Map.has_key?(activity, "runtime_kind")
  end

  defp commit_idle_session!(agent) do
    {:ok, _} =
      SalixAgent.TestSupport.SessionFixture.commit(agent, @session_id, [
        %{"type" => "session_created", "session_id" => @session_id}
      ])
  end

  defp snapshot!(agent) do
    {:ok, snapshot} = AgentActor.participant_realtime_snapshot(agent, @session_id)
    snapshot
  end

  # Runs `fun` and counts the `salix_sessions` row reads this process makes.
  defp session_reads(fun) do
    owner = SystemsRuntime.Proc.self()
    counter = :counters.new(1, [])
    handler = "external-turn-snapshot-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:salix_store, :repo, :query],
        &__MODULE__.count_session_read/4,
        {owner, counter}
      )

    try do
      result = fun.()
      {result, :counters.get(counter, 1)}
    after
      :telemetry.detach(handler)
    end
  end

  @doc false
  def count_session_read(_event, _measurements, %{query: query}, {owner, counter})
      when is_binary(query) do
    if SystemsRuntime.Proc.self() == owner and String.contains?(query, "FROM salix_sessions"),
      do: :counters.add(counter, 1, 1)
  end

  def count_session_read(_event, _measurements, _metadata, _config), do: :ok

  defp draft_scope(group_id) do
    %{
      "agent_group_id" => group_id,
      "conversation_id" => "cnv1_external_turn",
      "participant_id" => "prt1_external_turn",
      "response_identity" =>
        "rsp_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false),
      "source_message_ids" => ["src-external-turn"],
      "source_messages" => [
        %{"source_message_id" => "src-external-turn", "message_id" => "msg-external-turn"}
      ]
    }
  end
end
