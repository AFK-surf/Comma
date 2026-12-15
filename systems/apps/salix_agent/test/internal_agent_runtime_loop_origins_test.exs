defmodule SalixAgent.InternalAgentRuntimeLoopOriginsTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.{ExternalTurnSources, InternalAgentRuntime, InternalSession}

  defp origin_for(group_id, conv_id, ptp_id, extra \\ %{}) do
    Map.merge(
      %{
        "provider" => "loop",
        "conversation_kind" => "agent_task",
        "agent_group_id" => group_id,
        "conversation_id" => conv_id,
        "participant_id" => ptp_id
      },
      extra
    )
  end

  defp load_session(agent_id, session_id, overrides) do
    base =
      agent_id
      |> InternalSession.new(session_id, %{})
      |> InternalSession.export()

    {:ok, session} = InternalSession.load(:erlang.term_to_binary(struct(base, overrides)))
    session
  end

  test "project_session_activity resolves single matching loop origin and ignores acked history" do
    agent_id = "agt_loop_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = SalixStore.Ids.new_session_id()
    task_id = SalixStore.Ids.new_conversation_id()
    ptp_id = SalixStore.Ids.new_participant_id()

    acked_loop = "loop:run_acked"
    active_loop = "loop:run_active"
    acked_origin = origin_for("grp_1", task_id, ptp_id)
    active_origin = origin_for("grp_1", task_id, ptp_id)

    session =
      load_session(agent_id, session_id,
        status: :active,
        activity_status: :execution,
        last_ack_message_id: 2,
        active_source_message_ids: [acked_loop, active_loop],
        messages: [
          %{
            "id" => 1,
            "role" => "user",
            "source_message_id" => acked_loop,
            "trusted_origin" => acked_origin,
            "content" => "old acked loop wake"
          },
          %{"id" => 2, "role" => "assistant", "content" => "done"},
          %{
            "id" => 3,
            "role" => "user",
            "source_message_id" => active_loop,
            "trusted_origin" => active_origin,
            "content" => "current loop wake"
          }
        ]
      )

    canonical = InternalAgentRuntime.project_session_activity(agent_id, session)
    assert canonical["_active_loop_origins"] == %{active_loop => active_origin}
  end

  test "project_session_activity fails closed on conflicting loop origins and isolates distinct tasks" do
    agent_id = "agt_loop_conflict_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = SalixStore.Ids.new_session_id()
    task_a = SalixStore.Ids.new_conversation_id()
    task_b = SalixStore.Ids.new_conversation_id()
    ptp_id = SalixStore.Ids.new_participant_id()

    loop_a = "loop:run_a"
    loop_b = "loop:run_b"
    origin_a = origin_for("grp_1", task_a, ptp_id)
    origin_b = origin_for("grp_1", task_b, ptp_id)

    # Same loop source resolving to conflicting 5-tuples fails closed (omitted).
    conflict_session =
      load_session(agent_id, session_id,
        status: :active,
        activity_status: :execution,
        last_ack_message_id: 0,
        active_source_message_ids: [loop_a],
        messages: [
          %{
            "id" => 1,
            "role" => "user",
            "source_message_id" => loop_a,
            "trusted_origin" => origin_a,
            "content" => "first"
          },
          %{
            "id" => 2,
            "role" => "user",
            "source_message_id" => loop_a,
            "trusted_origin" => origin_b,
            "content" => "conflicting"
          }
        ]
      )

    conflict_canonical = InternalAgentRuntime.project_session_activity(agent_id, conflict_session)
    refute Map.has_key?(conflict_canonical, "_active_loop_origins")

    # Distinct loop sources from different tasks stay keyed separately for downstream isolation.
    cross_session =
      load_session(agent_id, session_id,
        status: :active,
        activity_status: :execution,
        last_ack_message_id: 0,
        active_source_message_ids: [loop_a, loop_b],
        messages: [
          %{
            "id" => 1,
            "role" => "user",
            "source_message_id" => loop_a,
            "trusted_origin" => origin_a,
            "content" => "task a"
          },
          %{
            "id" => 2,
            "role" => "user",
            "source_message_id" => loop_b,
            "trusted_origin" => origin_b,
            "content" => "task b"
          }
        ]
      )

    cross_canonical = InternalAgentRuntime.project_session_activity(agent_id, cross_session)

    assert cross_canonical["_active_loop_origins"] == %{
             loop_a => origin_a,
             loop_b => origin_b
           }
  end

  test "ExternalTurnSources records loop trusted_origin and sets truncated? past 32 inputs" do
    agent_id = "agt_ext_src_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = SalixStore.Ids.new_session_id()
    loop_origin = origin_for("grp_1", "cnv_task", "ptp_1")

    ExternalTurnSources.clear(agent_id, session_id)
    on_exit(fn -> ExternalTurnSources.clear(agent_id, session_id) end)

    :ok =
      ExternalTurnSources.taken(agent_id, session_id, "loop:run_1", trusted_origin: loop_origin)

    :ok =
      ExternalTurnSources.taken(agent_id, session_id, "msg:plain", trusted_origin: loop_origin)

    assert {["loop:run_1", "msg:plain"], %{"loop:run_1" => ^loop_origin}, false} =
             ExternalTurnSources.snapshot(agent_id, session_id)

    for i <- 1..32 do
      :ok = ExternalTurnSources.taken(agent_id, session_id, "msg:extra_#{i}")
    end

    {sources, origins, truncated?} = ExternalTurnSources.snapshot(agent_id, session_id)
    assert length(sources) == 32
    assert origins == %{}
    assert truncated? == true
  end
end
