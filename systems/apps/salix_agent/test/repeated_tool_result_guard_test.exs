defmodule SalixAgent.RepeatedToolResultGuardTest do
  use SystemsClock.Case, async: true

  alias SalixAgent.InternalSession
  alias SalixAgent.TestSupport.SessionData

  defp base do
    "agent-repeat"
    |> InternalSession.new("ses1_0000000000000000910", %{})
    |> InternalSession.export()
  end

  defp input(id, attrs \\ %{}) do
    Map.merge(
      %{
        "type" => "delivery",
        "from_queue" => true,
        "message_id" => id,
        "role" => "user",
        "source_message_id" => "src-#{id}",
        "content" => "input"
      },
      attrs
    )
  end

  defp result(id, attrs \\ %{}) do
    Map.merge(
      %{
        "type" => "tool_result",
        "message_id" => id,
        "tool_call_id" => "call-#{id}",
        "tool_name" => "recommendation.begin",
        "input" => %{},
        "status" => "failed",
        "error" => true,
        "error_class" => "tool_error",
        "error_message" => "recommendation run rejected: :no_recommendation_sources",
        "content" => "error: recommendation run rejected"
      },
      attrs
    )
  end

  defp started(id) do
    %{
      "type" => "async_tool_call_started",
      "tool_call_id" => "bg-#{id}",
      "tool_name" => "recommendation.begin",
      "input" => %{},
      "status" => "running"
    }
  end

  defp failed(id, attrs \\ %{}) do
    Map.merge(
      %{
        "type" => "async_tool_call_failed",
        "tool_call_id" => "bg-#{id}",
        "error" => true,
        "error_class" => "tool_error",
        "error_message" => "recommendation run rejected: :no_recommendation_sources",
        "completed_at" => 1_000 + id
      },
      attrs
    )
  end

  defp refused(id, attrs \\ %{}) do
    result(
      id,
      Map.merge(
        %{
          "tool_name" => "call",
          "input" => %{"id" => "queue-pressure:#{id}"},
          "status" => "guidance",
          "error" => false,
          "error_class" => nil,
          "error_message" => nil,
          "guidance_reason" => "envelope_misuse",
          "content" => "get_runtime_message is not a tool."
        },
        attrs
      )
    )
  end

  defp assistant(id), do: %{"type" => "assistant", "message_id" => id, "content" => ""}

  # Model rounds `first..last`: each is one response and its one result.
  defp rounds(first..last//_, result),
    do: Enum.flat_map(first..last, &[assistant(2 * &1), result.(2 * &1 + 1)])

  test "a refused call repeats whatever its input, and a different refusal starts over" do
    four = SessionData.apply_events(base(), [input(1) | rounds(1..4, &refused/1)])
    assert SessionData.query(four, :consecutive_repeated_tool_results) == 4
    refute SessionData.query(four, :repeated_tool_results_exhausted?)

    other =
      SessionData.apply_events(
        four,
        rounds(5..5, &refused(&1, %{"content" => "wait_for is direct."}))
      )

    assert SessionData.query(other, :consecutive_repeated_tool_results) == 1

    five = SessionData.apply_events(four, rounds(5..5, &refused/1))
    assert SessionData.query(five, :consecutive_repeated_tool_results) == 5
    assert SessionData.query(five, :repeated_tool_results_exhausted?)
  end

  test "a real result with a different input is not a repeat" do
    results = rounds(1..5, &result(&1, %{"input" => %{"id" => &1}}))
    session = SessionData.apply_events(base(), [input(1) | results])
    assert SessionData.query(session, :consecutive_repeated_tool_results) == 1
  end

  # Staging, 2026-12-08: a Worker made ten refused calls in one response. The
  # ten identical refusals ended its execution before it saw one of them.
  test "identical results of one model round are one repeat" do
    batch = [assistant(2) | Enum.map(3..12, &refused/1)]
    once = SessionData.apply_events(base(), [input(1) | batch])
    assert SessionData.query(once, :consecutive_repeated_tool_results) == 1
    refute SessionData.query(once, :repeated_tool_results_exhausted?)

    # The same batch in the next round is the second repeat.
    again = SessionData.apply_events(once, [assistant(13) | Enum.map(14..23, &refused/1)])
    assert SessionData.query(again, :consecutive_repeated_tool_results) == 2
  end

  test "identical background results with no model round between them are one repeat" do
    calls = Enum.to_list(3..5)
    round = [assistant(2)] ++ Enum.map(calls, &started/1) ++ Enum.map(calls, &failed/1)
    once = SessionData.apply_events(base(), [input(1) | round])
    assert SessionData.query(once, :consecutive_repeated_tool_results) == 1

    # The model starts the call again and it fails the same way.
    again = SessionData.apply_events(once, [assistant(6), started(7), failed(7)])
    assert SessionData.query(again, :consecutive_repeated_tool_results) == 2
  end

  test "an identical result in five model rounds in a row parks the session; four do not" do
    four = SessionData.apply_events(base(), [input(1) | rounds(1..4, &result/1)])
    assert SessionData.query(four, :consecutive_repeated_tool_results) == 4
    refute SessionData.query(four, :repeated_tool_results_exhausted?)
    assert "stable_input_pending" in SessionData.query(four, :work_reasons)

    five = SessionData.apply_events(four, rounds(5..5, &result/1))
    assert SessionData.query(five, :consecutive_repeated_tool_results) == 5
    assert SessionData.query(five, :repeated_tool_results_exhausted?)
    assert SessionData.query(five, :repeated_tool_result_tool) == "recommendation.begin"
    assert SessionData.query(five, :activity_status) == :failed
    assert SessionData.query(five, :activity_issue) == "repeated_tool_result_parked"
    refute "stable_input_pending" in SessionData.query(five, :work_reasons)
  end
end
