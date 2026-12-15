defmodule Comma.CmftLoopActivityStatusTest do
  @moduledoc """
  End-to-end test for external CMFT Worker Loop wakes whose `trusted_origin`
  lives under `entry.payload.trusted_origin`:
  SessionDelivery.stage + ack -> ActivityEvent.external ->
  AgentActor.participant_realtime_snapshot ->
  ConversationParticipantActivity.status_result ->
  Comma.Conversations.task_participant_statuses.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{ActivityEvent, AgentActor}
  alias SalixAgent.AgentActor.SessionDelivery
  alias SalixIM.ConversationParticipantActivity

  defmodule Machine do
    def maybe_dispatch_staged_delivery(_agent_id, _entry, _opts) do
      {:cmft_forward, fn -> {:ok, %{"ok" => true}} end}
    end
  end

  @session "ses1_0000000000000095777"

  setup do
    previous = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, Machine)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :cmft_inbound_dispatcher)

      SalixAgent.TestSupport.stop_all_agents()
    end)

    SalixAgent.TestSupport.stop_all_agents()
    agent_id = SalixAgent.TestSupport.new_agent_id()
    group_id = SalixStore.Ids.group_id_from_agent!(agent_id)
    tenant_id = SalixStore.Ids.tenant_id_from_group!(group_id)

    SalixAgent.TestSupport.create_control_agent!(agent_id, %{
      tenant_id: tenant_id,
      group_id: group_id,
      role: "worker"
    })

    %{agent_id: agent_id, group_id: group_id}
  end

  test "external CMFT Worker nested payload.trusted_origin loop wake exposes live tool only to matching Task",
       %{agent_id: agent_id, group_id: group_id} do
    task_id = SalixStore.Ids.new_conversation_id()
    other_task_id = SalixStore.Ids.new_conversation_id()
    worker_ptp = SalixStore.Ids.new_participant_id()
    other_ptp = SalixStore.Ids.new_participant_id()
    loop_source = "loop:cmft_run_42"

    trusted_origin = %{
      "provider" => "loop",
      "conversation_kind" => "agent_task",
      "agent_group_id" => group_id,
      "conversation_id" => task_id,
      "participant_id" => worker_ptp,
      "source_message_id" => loop_source
    }

    staged_entry = %{
      source_message_id: loop_source,
      conversation_source: %{
        "conversation_id" => task_id,
        "participant_id" => worker_ptp,
        "generation" => @session,
        "start_seq" => 0,
        "seq" => 1
      },
      payload: %{
        session_id: @session,
        kind: "user",
        role: "user",
        content: "Run external loop check",
        trusted_origin: trusted_origin
      }
    }

    assert {:ok, :committed, []} =
             SessionDelivery.stage(agent_id, staged_entry, cmft_check: true)

    {:ok, _} = AgentActor.external_activity(agent_id, @session, "working", nil)

    :ok =
      ActivityEvent.external(
        agent_id,
        @session,
        {:tool,
         %{
           "name" => "web.search",
           "args" => %{"query" => "release notes"},
           "goal" => "Checking release notes"
         }}
      )

    {:ok, snapshot} = AgentActor.participant_realtime_snapshot(agent_id, @session)

    assert snapshot["canonical"]["_active_source_message_ids"] == [loop_source]
    assert snapshot["canonical"]["_active_loop_origins"] == %{loop_source => trusted_origin}

    session_snapshot =
      ConversationParticipantActivity.session_snapshot(
        snapshot["canonical"],
        snapshot["activity"],
        snapshot["draft"]
      )

    # Matching Task + Group + Participant -> active_sources_match_participant == true & tool exposed
    match_status =
      ConversationParticipantActivity.status_result(
        group_id,
        task_id,
        worker_ptp,
        session_snapshot
      )

    assert match_status["active_sources_match_participant"] == true
    assert match_status["execution_activity"]["tool_name"] == "web.search"

    match_payload =
      Comma.Conversations.task_participant_statuses(%{
        group_id: group_id,
        conversation_id: task_id,
        task_participants: %{
          worker_ptp => %{
            conversation_id: task_id,
            participant_id: worker_ptp,
            actor_id: agent_id,
            actor_role: "worker",
            name: "CMFT Worker",
            status: match_status
          }
        },
        worker_sessions: []
      })

    assert [p] = match_payload["participants"]
    assert p["state"] == "active"
    assert p["tool_name"] == "web.search"
    assert p["tool_target"] == "release notes"

    # Mismatched Task / Group / Participant -> active_sources_match_participant == false & zero tool exposure
    for {g, c, ptp} <- [
          {"grp_other", task_id, worker_ptp},
          {group_id, other_task_id, worker_ptp},
          {group_id, task_id, other_ptp}
        ] do
      bad_status =
        ConversationParticipantActivity.status_result(g, c, ptp, session_snapshot)

      assert bad_status["active_sources_match_participant"] == false
      refute Map.has_key?(bad_status, "execution_activity")

      bad_payload =
        Comma.Conversations.task_participant_statuses(%{
          group_id: g,
          conversation_id: c,
          task_participants: %{
            ptp => %{
              conversation_id: c,
              participant_id: ptp,
              actor_id: agent_id,
              actor_role: "worker",
              name: "CMFT Worker",
              status: bad_status
            }
          },
          worker_sessions: []
        })

      assert [bp] = bad_payload["participants"]
      refute Map.has_key?(bp, "tool_name")
      refute Map.has_key?(bp, "tool_goal")
      refute Map.has_key?(bp, "tool_target")
    end
  end
end
