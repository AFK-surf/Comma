defmodule SalixVerifiedKernel.LocalFailureSettlementTest do
  use ExUnit.Case, async: true
  alias SalixVerifiedKernel.Session

  defp stopped(patch \\ %{}) do
    Session.new("agent", "session")
    |> Session.export()
    |> Map.merge(%{
      status: :idle,
      next_message_id: 3,
      last_seq: 2,
      repeated_tool_result_streak: %{"count" => 5},
      messages: [
        %{id: 1, seq: 1, role: "user", content: "notice", source_message_id: "old"},
        %{id: 2, seq: 2, role: "assistant", content: "stopped", tool_calls: []}
      ]
    })
    |> Map.merge(patch)
    |> Session.open()
  end

  test "no-destination failure retires locally without a notification" do
    {:ok, state} = Session.load(Session.persist(stopped()))
    events = Session.query(state, :guard_failure_local_settlement)
    assert is_list(events)
    refute Enum.any?(events, &(&1["type"] in ["assistant", "queue_ack", "queue_consume"]))
    retired = Session.apply_batch(state, events)
    assert Session.get(retired, :last_ack_message_id) == 2
    assert Session.query(retired, :guard_failure_local_settlement) == nil
    fact = Enum.find(events, &(&1["kind"] == "runtime_failure_disposed"))
    assert fact["event"]["notification_outcome"] == "unavailable"
    assert fact["event"]["outcome"] == "blocked"
  end

  test "a stopped activation abandons its owed Task cards, but waits for a pending visible commit" do
    card = %{
      activation_sources: %{
        "card" => %{
          "key" => "card",
          "kind" => "task_card",
          "provider" => "slack",
          "conversation_id" => "task"
        }
      }
    }

    events = Session.query(stopped(card), :guard_failure_local_settlement)

    assert [%{"obligation_key" => "card", "outcome" => "abandoned"}] =
             Enum.filter(events, &(&1["type"] == "provider_reply_obligation_resolved"))

    pending = %{visible_reply_intent: %{"idempotency_key" => "pending", "scope" => %{}}}
    assert Session.query(stopped(pending), :guard_failure_local_settlement) == nil
  end

  test "runaway settles through the same disposition and also abandons a pending visible commit" do
    state =
      stopped(%{
        runaway_unsettled_streak: %{"count" => 2},
        repeated_tool_result_streak: nil,
        visible_reply_intent: %{"idempotency_key" => "pending", "scope" => %{}}
      })

    events = Session.query(state, :guard_failure_local_settlement)
    assert Enum.any?(events, &(&1["type"] == "visible_reply_aborted"))
    assert Enum.any?(events, &(&1["kind"] == "runtime_runaway_retired"))
  end
end
