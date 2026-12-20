defmodule SalixVerifiedKernel.AgentLoopTest do
  use ExUnit.Case, async: true
  alias SalixVerifiedKernel.AgentLoop, as: Kernel

  test "reference identities survive the boundary and stale events cannot consume the owner" do
    for {token, stale} <- [
          {make_ref(), make_ref()},
          {%{__struct__: SystemsRuntime.Ref, id: 1}, %{__struct__: SystemsRuntime.Ref, id: 2}}
        ] do
      copy = token |> :erlang.term_to_binary() |> :erlang.binary_to_term()

      for {event, command} <- [
            result: :accept_result,
            timeout: :accept_timeout,
            down: :accept_down
          ] do
        assert Kernel.dependency_step({:running, token}, {copy, event}) ==
                 {{:retained, token}, command}

        assert Kernel.dependency_step({:running, token}, {stale, event}) ==
                 {{:running, token}, :ignore}

        assert Kernel.dependency_step({:retained, token}, {copy, event}) ==
                 {{:retained, token}, :ignore}

        assert Kernel.dependency_step(:retired, {copy, event}) == {:retired, :ignore}
      end

      assert Kernel.dependency_step({:running, token}, {token, :irrelevant}) ==
               {{:running, token}, :ignore}
    end

    token = make_ref()

    assert {:error, :agent_loop, _} =
             SalixVerifiedKernel.invoke(
               :agent_loop,
               :dependency_step,
               {{:running, token}, {token, :result}}
             )
  end

  test "both terminal identity components must match, including missing identity" do
    for os <- [nil, "", "session"],
        oc <- [nil, "", "call"],
        s <- [nil, "", "session"],
        c <- [nil, "", "call"] do
      assert Kernel.terminal_owner(os, oc, s, c) == (os === s and oc === c)
    end
  end

  test "invalid explicit schema fails closed" do
    assert {:error, :agent_loop, _} =
             SalixVerifiedKernel.invoke(:agent_loop, :terminal_owner, {123, nil, 123, nil})
  end

  test "a pending sibling holds the completion wake and speculation; direct polls never activate" do
    notice = %{"type" => "queue_append", "kind" => "runtime_message", "wake" => true}
    completion = %{"type" => "async_tool_call_completed", "tool_call_id" => "a"}
    events = [completion, notice]

    assert Kernel.completion_wake(nil, [], events, false) == {events, true, true}
    assert Kernel.completion_wake(nil, ["direct_poll"], events, false) == {events, true, true}

    assert Kernel.completion_wake(nil, ["direct_poll", nil], events, false) ==
             {[completion, %{notice | "wake" => false}], true, false}

    assert Kernel.completion_wake("direct_poll", [], events, false) == {events, false, false}
  end

  test "in a wait the first result wakes while its sibling still runs" do
    notice = %{"type" => "queue_append", "kind" => "runtime_message", "wake" => true}
    completion = %{"type" => "async_tool_call_completed", "tool_call_id" => "a"}
    events = [completion, notice]

    assert Kernel.completion_wake(nil, [nil], events, true) == {events, true, false}
  end

  test "terminal_reply_admission handles matching target, false fallback, and non-map params" do
    scope = %{
      "kind" => "ledger",
      "eligible" => true,
      "targets" => [
        %{"tool" => "im_api.slack.post_message", "params" => %{"channel" => "C1"}}
      ]
    }

    call = %{
      "id" => "tc-1",
      "name" => "im_api.slack.post_message",
      "args" => %{"channel" => "C1", "text" => "hi"}
    }

    flags = %{"llm_tool_envelope" => true, "terminal_decision_outcome" => "done"}

    assert {:ok, %{"channel" => "C1", "text" => "hi"}, binding} =
             Kernel.terminal_reply_admission(call, scope, flags)

    assert binding["outcome"] == "done"
    assert binding["tool_call_id"] == "tc-1"

    assert binding["reply_target"] == %{
             "tool" => "im_api.slack.post_message",
             "params" => %{"channel" => "C1"}
           }

    # `false` in `args` / `reply_intent` falls back to empty map (matching Lean Term.default).
    assert {:ok, %{}, nil} =
             Kernel.terminal_reply_admission(
               %{"id" => "tc-2", "name" => "search", "args" => false, "reply_intent" => false},
               %{},
               %{}
             )

    # Non-map target `params` fails schema rather than returning false.
    bad_scope = %{
      "kind" => "ledger",
      "eligible" => true,
      "targets" => [%{"tool" => "im_api.slack.post_message", "params" => "not_a_map"}]
    }

    assert_raise ArgumentError, ~r/invalid_terminal_reply_call/, fn ->
      Kernel.terminal_reply_admission(call, bad_scope, flags)
    end
  end

  test "validate_tool_events checks plain maps, MapSet, and rejects non-MapSet structs" do
    assert :ok = Kernel.validate_tool_events([%{"type" => "tool_result"}])

    assert {:error, {:invalid_tool_side_effect_event, "queue_ack"}} =
             Kernel.validate_tool_events([%{"type" => "queue_ack"}])

    assert {:error, {:invalid_tool_side_effect_event, "queue_consume"}} =
             Kernel.validate_tool_events([MapSet.new([{"type", "queue_consume"}])])

    assert :ok = Kernel.validate_tool_events([MapSet.new([{"type", "ok"}, :other])])

    assert {:error, {:invalid_tool_side_effect_event, :not_a_map}} =
             Kernel.validate_tool_events([URI.parse("https://example.com")])
  end

  test "round_step, classify_turn_outcome, decide_wait_extension, and call_envelope parity" do
    assert Kernel.round_step(:ready, :start) == {:await_intent, :commit_intent}
    assert Kernel.round_step(:await_intent, :committed) == {:await_tools, :execute_tools}
    assert Kernel.round_step(:await_tools, :executed) == {:await_results, :commit_results}
    assert Kernel.round_step(:await_results, :committed) == {:settled, :continue}
    assert Kernel.round_step(:await_tools, :failed) == {:failed, :stop}
    assert Kernel.round_step(:settled, :start) == {:settled, :ignore}

    assert {:settle, %{outcome: "done", reason: nil, no_reply: true, declined: ["m1"]}} =
             Kernel.classify_turn_outcome([
               %{
                 "name" => "end_turn",
                 "args" => %{
                   "outcome" => "done",
                   "no_reply" => true,
                   "declined_source_message_ids" => ["m1", ""]
                 }
               }
             ])

    assert :execute_tools =
             Kernel.classify_turn_outcome([
               %{"name" => "end_turn", "args" => %{"outcome" => "blocked"}}
             ])

    wait = %{"source" => "wait_for", "wait_id" => "w1", "timeout_seconds" => 10}
    assert {:extend, extended} = Kernel.decide_wait_extension(wait, true, 1_000, 30_000)
    assert extended["wait_id"] == "w1-x1"
    assert extended["deadline_ms"] == 11_000
    assert Kernel.decide_wait_extension(wait, false, 1_000, 30_000) == :wake

    # String `false` falls back to atom key (matching Lean Term.default).
    assert {:ok, "search", %{"q" => "hi"}, %{}} =
             Kernel.call_envelope(%{
               "tool" => false,
               :tool => "search",
               "params" => false,
               :params => %{"q" => "hi"}
             })

    assert {:ok, "search", %{"q" => "hi"}, %{"reply_mode" => "final"}} =
             Kernel.call_envelope(%{
               "tool" => "search",
               "params" => %{"q" => "hi"},
               "reply_mode" => "final"
             })

    assert {:error, _, "call"} = Kernel.call_envelope(%{"tool" => "call", "params" => %{}})
  end
end
