defmodule SalixAgent.ProactiveHandoffGuardTest do
  use SystemsClock.Case, async: true

  alias SalixAgent.{InternalSession, ProactiveHandoffGuard}

  @session_id "ses1_0000000000000000932"

  @handoff %{
    "provider" => "internal",
    "source_actor_type" => "system",
    "source_message_id" => "handoff-1",
    "principal_ref" => %{"subject_id" => "usr_owner"},
    "proactive_handoff" => true
  }

  @plain_system %{
    "provider" => "internal",
    "source_actor_type" => "system",
    "source_message_id" => "sys-1",
    "principal_ref" => %{"subject_id" => "usr_owner"}
  }

  defp session(origin, later \\ [], fields \\ %{}) do
    source_id = origin["source_message_id"] || "handoff-1"
    user = %{id: 1, role: "user", source_message_id: source_id, trusted_origin: origin}

    InternalSession.open(
      Map.merge(
        %{
          InternalSession.export(InternalSession.new("agent", @session_id))
          | messages: [user | later],
            next_message_id: 2 + length(later)
        },
        fields
      )
    )
  end

  defp assistant(id, call),
    do: %{id: id, role: "assistant", content: "", tool_calls: [call]}

  defp end_turn(args), do: {:assistant, "", [%{id: "end", name: "end_turn", args: args}]}

  defp refused?(response, session, role \\ "router") do
    {:assistant, _, [call]} = ProactiveHandoffGuard.guard(response, session, role)
    call[:guidance_reason] == "unrecorded_proactive_handoff"
  end

  test "refuses Router done (even with no_reply or after sending a Home message) until proactive.act is called" do
    done_silent = end_turn(%{"outcome" => "done", "no_reply" => true})
    done_bare = end_turn(%{"outcome" => "done"})

    done_reply =
      end_turn(%{"outcome" => "done", "reply" => %{"tool" => "im_api.internal.send_message"}})

    home_send =
      assistant(2, %{
        "id" => "s1",
        "name" => "call",
        "args" => %{"tool" => "im_api.internal.send_message", "params" => %{}}
      })

    assert refused?(done_silent, session(@handoff))
    assert refused?(done_bare, session(@handoff))
    assert refused?(done_reply, session(@handoff))
    assert refused?(done_bare, session(@handoff, [home_send]))

    # The record preserves the model's original end_turn call.
    {:assistant, _, calls} = ProactiveHandoffGuard.guard(done_silent, session(@handoff), "router")

    assert [%{name: "end_turn", args: %{"outcome" => "done", "no_reply" => true}}] =
             ProactiveHandoffGuard.model_calls(calls)

    # Blocked, Worker sessions, and non-proactive system wakes settle unchanged.
    refute refused?(end_turn(%{"outcome" => "blocked", "reason" => "x"}), session(@handoff))
    refute refused?(done_silent, session(@handoff), "worker")
    refute refused?(done_silent, session(@plain_system))
  end

  test "allows done after proactive.act is called, after max refusals, or when compaction/async obscures the turn" do
    done = end_turn(%{"outcome" => "done", "no_reply" => true})

    act_call =
      assistant(2, %{
        "id" => "a1",
        "name" => "call",
        "args" => %{"tool" => "proactive.act", "params" => %{"action" => "notify"}}
      })

    refute refused?(done, session(@handoff, [act_call]))

    quiet_call =
      assistant(2, %{
        "id" => "q1",
        "name" => "call",
        "args" => %{"tool" => "proactive.act", "params" => %{"action" => "quiet"}}
      })

    snooze_call =
      assistant(2, %{
        "id" => "sn1",
        "name" => "proactive.act",
        "args" => %{"action" => "snooze"}
      })

    refute refused?(done, session(@handoff, [quiet_call]))
    refute refused?(done, session(@handoff, [snooze_call]))

    # Non-recording proactive.act actions (e.g. source/track) do not settle the handoff.
    source_call =
      assistant(2, %{
        "id" => "src1",
        "name" => "call",
        "args" => %{"tool" => "proactive.act", "params" => %{"action" => "source"}}
      })

    track_call =
      assistant(2, %{
        "id" => "trk1",
        "name" => "call",
        "args" => %{"tool" => "proactive.act", "params" => %{"action" => "track"}}
      })

    assert refused?(done, session(@handoff, [source_call]))
    assert refused?(done, session(@handoff, [track_call]))

    # Failed or guidance-rejected proactive.act calls do not count as recorded.
    failed_error = %{id: 3, role: "tool", tool_call_id: "a1", error: true}
    failed_is_error = %{id: 3, role: "tool", tool_call_id: "a1", is_error: true}

    held_guidance = %{
      id: 3,
      role: "tool",
      tool_call_id: "a1",
      guidance_reason: "queued_followup"
    }

    assert refused?(done, session(@handoff, [act_call, failed_error]))
    assert refused?(done, session(@handoff, [act_call, failed_is_error]))
    assert refused?(done, session(@handoff, [act_call, held_guidance]))

    # Two prior refusals cap retries so an uncooperative caller cannot loop indefinitely.
    prior_refusals = [
      %{id: 2, role: "tool", tool_call_id: "r1", guidance_reason: "unrecorded_proactive_handoff"},
      %{id: 3, role: "tool", tool_call_id: "r2", guidance_reason: "unrecorded_proactive_handoff"}
    ]

    refute refused?(done, session(@handoff, prior_refusals))

    # One prior refusal still enforces a second chance.
    assert refused?(done, session(@handoff, Enum.take(prior_refusals, 1)))

    # Compaction or running async calls fail open.
    refute refused?(done, session(@handoff, [], %{compacted_through: 1}))

    running = %{"a" => %{"status" => "running", "tool_call_id" => "a"}}
    refute refused?(done, session(@handoff, [], %{async_tool_calls: running}))
  end

  test "does not refuse Router done on close_advice handoffs where proactive.act is forbidden" do
    close_advice = Map.put(@handoff, "proactive_handoff_kind", "close_advice")
    done = end_turn(%{"outcome" => "done"})

    refute refused?(done, session(close_advice, []))
  end
end
