defmodule SalixVerifiedKernel.HandoverHostTest do
  # Handover host data: the kernel decides whether a new context generation
  # starts, where it starts, and its events, in one step without a model call.
  # A host passes its cache facts and commits the events.
  use ExUnit.Case, async: true
  alias SalixVerifiedKernel.Session

  @origin %{
    "provider" => "internal",
    "source_actor_type" => "user",
    "conversation_kind" => "user_chat",
    "conversation_id" => "cnv1_alice",
    "source_message_id" => "m1"
  }

  # A settled exchange: the user asked, a tool ran, and the assistant answered
  # at generation 0 with `tokens` observed prompt tokens.
  defp session(patch \\ %{}, tokens \\ 190_000) do
    Session.new("agent", "ses1_0000000000000000001")
    |> Session.export()
    |> Map.merge(%{
      status: :idle,
      next_message_id: 5,
      last_seq: 4,
      last_ack_message_id: 4,
      messages: messages(tokens)
    })
    |> Map.merge(patch)
    |> Session.open()
  end

  defp messages(tokens, created_at \\ 1_000) do
    [
      %{id: 1, seq: 1, role: "user", content: "PRIVATE_REQUEST", trusted_origin: @origin},
      %{
        id: 2,
        seq: 2,
        role: "assistant",
        content: "",
        tool_calls: [%{"id" => "c1", "name" => "fs.read"}]
      },
      %{id: 3, seq: 3, role: "tool", tool_call_id: "c1", content: "file"},
      %{
        id: 4,
        seq: 4,
        role: "assistant",
        content: "PRIVATE_ANSWER",
        model: "claude-x",
        profile_id: "prf_a",
        protocol: "anthropic",
        input_tokens: tokens,
        request_summary_sequence: 0,
        request_compacted_through: 0,
        created_at: created_at
      }
    ]
  end

  defp facts(extra \\ %{}) do
    Map.merge(
      %{
        "now_ms" => 1_000_000,
        "context_tokens" => 200_000,
        "model" => "claude-x",
        "profile_id" => "prf_a",
        "protocol" => "anthropic"
      },
      extra
    )
  end

  defp prepare(state, mode, facts), do: Session.query(state, :compaction_prepare, {mode, facts})

  defp handed_over(state, mode, facts) do
    assert {:done, %{"status" => "handed_over"} = result, [event | _] = events} =
             prepare(state, mode, facts)

    assert event["type"] == "handover"
    {result, event, Session.apply_batch(state, events)}
  end

  test "a person's handover starts a generation at the newest settled message" do
    {result, event, next} = handed_over(session(), :handover, %{"source_message_id" => "src-1"})

    assert result["reason"] == "manual"
    assert event["summary_sequence"] == 1 and event["compacted_through"] == 4
    assert event["compacted_seq"] == 4

    preamble = event["handover"]
    assert preamble["mode"] == "afresh" and preamble["generation"] == 1
    assert preamble["user_message_count"] == 1
    assert [%{"id" => "cnv1_alice"}] = preamble["recent_conversations"]

    # The transcript stays; the context is the preamble alone.
    assert length(Session.get(next, :messages)) == 4
    assert Session.get(next, :summary) == nil
    assert Session.get(next, :provider_compaction) == nil
    assert Session.get(next, :handover)["generation"] == 1

    assert [%{role: "summary", content: text}] = Session.query(next, :provider_context)
    assert text =~ ~s(<context-handover generation="1" reason="manual">)
    assert text =~ "history.list"
    refute text =~ "PRIVATE_REQUEST"
    refute text =~ "PRIVATE_ANSWER"

    # The result binds to the request's source.
    assert Enum.any?(Session.get(next, :events), &(&1["source_message_id"] == "src-1"))
  end

  test "clear starts a generation that does not read earlier work back by default" do
    {_result, event, next} = handed_over(session(), :clear, %{})
    assert event["handover"]["mode"] == "clear"
    assert [%{content: text}] = Session.query(next, :provider_context)
    assert text =~ "Do not read your earlier work back by default"
  end

  test "fresh input stays in the new generation" do
    fresh = %{id: 5, seq: 5, role: "user", content: "next question", trusted_origin: @origin}
    state = session(%{messages: messages(190_000) ++ [fresh], next_message_id: 6, last_seq: 5})

    {_result, event, next} = handed_over(state, :maybe_compact, facts())
    assert event["handover"]["reason"] == "context_limit"
    assert event["compacted_through"] == 4

    assert [%{role: "summary"}, %{id: 5, content: content}] =
             Session.query(next, :provider_context)

    assert content =~ "next question"
  end

  # One human request (5) in generation 1 started a tool loop: a call (6)
  # answered (7), then a call (8) whose result (9) still needs a continuation
  # round. The request is not acknowledged until the activation ends.
  defp tool_loop(tokens, patch \\ %{}) do
    loop = [
      %{id: 5, seq: 5, role: "user", content: "investigate", trusted_origin: @origin},
      %{
        id: 6,
        seq: 6,
        role: "assistant",
        content: "",
        tool_calls: [%{"id" => "c2", "name" => "fs.read"}],
        request_summary_sequence: 1,
        request_input_through: 5
      },
      %{id: 7, seq: 7, role: "tool", tool_call_id: "c2", content: "a"},
      %{
        id: 8,
        seq: 8,
        role: "assistant",
        content: "",
        tool_calls: [%{"id" => "c3", "name" => "fs.read"}],
        model: "claude-x",
        profile_id: "prf_a",
        protocol: "anthropic",
        input_tokens: tokens,
        request_summary_sequence: 1,
        request_compacted_through: 4,
        request_input_through: 7,
        created_at: 1_000
      },
      %{id: 9, seq: 9, role: "tool", tool_call_id: "c3", content: "b"}
    ]

    session(
      Map.merge(
        %{
          messages: messages(1_000) ++ loop,
          next_message_id: 10,
          last_seq: 9,
          last_ack_message_id: 4,
          summary_sequence: 1,
          compacted_through: 4,
          compacted_seq: 4
        },
        patch
      )
    )
  end

  defp assert_loop_cut(state, reason) do
    {_result, event, next} = handed_over(state, :maybe_compact, facts())
    assert event["handover"]["reason"] == reason
    assert event["summary_sequence"] == 2
    # Every call before the boundary has its result before it.
    assert event["compacted_through"] == 7
    assert event["handover"]["pending_source_message_ids"] == [5]

    assert [%{role: "summary", content: text}, %{id: 8}, %{id: 9}] =
             Session.query(next, :provider_context)

    assert text =~ "history.get"
  end

  test "a long activation hands over inside its tool loop when it passes the window" do
    assert_loop_cut(tool_loop(195_000), "context_limit")
  end

  test "a rejected request hands over inside its tool loop" do
    marker = %{"transcript_hwm" => 9, "summary_sequence" => 1, "compacted_through" => 4}
    state = tool_loop(1_000, %{context_overflow_recovery: marker})
    assert Session.query(state, :context_overflow_pending?)
    assert_loop_cut(state, "context_overflow")
  end

  test "a person's handover is not held back by a request the model already read" do
    # The answer (6) to request 5 is written; the ack is still at 4.
    answer = %{
      id: 6,
      seq: 6,
      role: "assistant",
      content: "done",
      input_tokens: 1_000,
      request_summary_sequence: 1,
      request_input_through: 5,
      created_at: 1_000
    }

    request = %{id: 5, seq: 5, role: "user", content: "investigate", trusted_origin: @origin}

    state =
      session(%{
        messages: messages(1_000) ++ [request, answer],
        next_message_id: 7,
        last_seq: 6,
        last_ack_message_id: 4,
        summary_sequence: 1,
        compacted_through: 4,
        compacted_seq: 4
      })

    # The model read the request and answered it: the whole exchange is
    # before the cut.
    {_result, event, next} = handed_over(state, :handover, %{})
    assert event["compacted_through"] == 6
    assert [%{role: "summary"}] = Session.query(next, :provider_context)
  end

  test "automatic triggers read only calls of the current generation" do
    {_result, _event, next} = handed_over(session(), :maybe_compact, facts())

    # The newest call belongs to generation 0: generation 1 cannot hand over
    # again before it makes a call, at any size or age.
    old = facts(%{"now_ms" => 10_000_000_000, "cache_ttl_ms" => 1, "context_cap" => 10})
    refute Session.query(next, :compaction_required?, old)
    assert Session.query(next, :handover_reason, old) == nil
    assert Session.query(next, :handover_reason, Map.put(old, "profile_id", "prf_b")) == nil
  end

  test "the window, the soft cap, a switch, and a cold cache each trigger" do
    reason = fn state, facts ->
      Session.query(state, :handover_reason, facts)
    end

    assert reason.(session(), facts()) == "context_limit"
    assert reason.(session(%{}, 100_000), facts()) == nil
    assert reason.(session(%{}, 100_000), facts(%{"context_cap" => 90_000})) == "context_cap"

    assert reason.(session(%{}, 60_000), facts(%{"profile_id" => "prf_b"})) ==
             "model_or_profile_switch"

    # A small context is not worth a switch.
    assert reason.(session(%{}, 1_000), facts(%{"model" => "gpt-x"})) == nil

    cold = facts(%{"cache_ttl_ms" => 300_000, "now_ms" => 1_000_000 + 300_001})
    assert reason.(session(%{}, 60_000), cold) == "cold_cache"
    # A confirmed keepalive of this generation keeps the cache warm.
    warm = Map.merge(cold, %{"cache_touch_ms" => 1_200_000, "cache_touch_generation" => 0})
    assert reason.(session(%{}, 60_000), warm) == nil
    # A touch of another generation does not count.
    assert reason.(session(%{}, 60_000), %{warm | "cache_touch_generation" => 3}) == "cold_cache"
    # Below the size floor and unpriced: not worth it, unless the threshold is zero.
    assert reason.(session(%{}, 10_000), cold) == nil

    assert reason.(session(%{}, 10_000), Map.put(cold, "cold_threshold_micros", 0)) ==
             "cold_cache"

    assert reason.(session(%{}, 10_000), Map.put(cold, "reread_cost_micros", 1_000_000)) ==
             "cold_cache"

    # The Session's choice wins over the Group default.
    assert reason.(session(%{}, 60_000), Map.put(cold, "cold_override", false)) == nil

    assert reason.(
             session(%{}, 10),
             Map.merge(cold, %{"cold_override" => true, "cold_enabled" => false})
           ) ==
             "cold_cache"

    assert reason.(session(%{}, 60_000), Map.put(cold, "cold_enabled", false)) == nil
  end

  test "admission settles without a handover" do
    assert {:done, %{"status" => "noop", "reason" => "session_active"}, []} =
             prepare(session(%{status: :active}), :handover, %{})

    {_result, _event, next} = handed_over(session(), :handover, %{})

    assert {:done, %{"status" => "noop", "reason" => "no_new_live_messages"}, [event]} =
             prepare(next, :handover, %{"source_message_id" => "src-2"})

    assert event["type"] == "session_compact_result" and event["source_message_id"] == "src-2"
  end

  test "a stale or repeated handover event changes nothing" do
    {_result, event, next} = handed_over(session(), :handover, %{})
    again = Session.apply_batch(next, [event])
    assert Session.get(again, :summary_sequence) == 1
    assert Session.export(again).messages == Session.export(next).messages
  end

  test "a long Session tells the agent to check what people asked" do
    users =
      for id <- 5..30 do
        %{id: id, seq: id, role: "user", content: "u#{id}", trusted_origin: @origin}
      end

    closing = %{
      id: 31,
      seq: 31,
      role: "assistant",
      content: "ok",
      input_tokens: 10,
      request_summary_sequence: 0,
      request_input_through: 30,
      created_at: 1_000
    }

    state =
      session(%{
        messages: messages(10) ++ users ++ [closing],
        next_message_id: 32,
        last_seq: 31,
        last_ack_message_id: 31
      })

    {_result, event, next} = handed_over(state, :handover, %{})
    assert event["handover"]["user_message_count"] == 27
    assert event["handover"]["long_chat"] == true
    assert [%{content: text}] = Session.query(next, :provider_context)
    assert text =~ "This Session is long (27 user messages)"
  end

  test "a legacy summary still replays, and a handover replaces it" do
    legacy = %{
      "type" => "compaction",
      "session_id" => "ses1_0000000000000000001",
      "summary" => "<compacted-context>LEGACY_SUMMARY</compacted-context>",
      "compacted_through" => 2,
      "summary_sequence" => 1
    }

    replayed = Session.apply_batch(session(), [legacy])

    assert [
             %{role: "summary", content: "<compacted-context>LEGACY_SUMMARY</compacted-context>"}
             | _
           ] =
             Session.query(replayed, :provider_context)

    {_result, event, next} = handed_over(replayed, :handover, %{})
    assert event["summary_sequence"] == 2
    assert Session.get(next, :summary) == nil
    assert [%{content: text}] = Session.query(next, :provider_context)
    refute text =~ "LEGACY_SUMMARY"
  end

  test "a reason is its text, an atom's name, or an inspected term, at most 2048 bytes" do
    reason = fn value ->
      {result, _events} =
        Session.query(session(), :compaction_result_events, {"noop", value, nil})

      result["reason"]
    end

    assert reason.("plain") == "plain"
    assert reason.(:session_active) == "session_active"

    assert reason.({:dependency_crashed, :x, %RuntimeError{message: "x"}}) ==
             inspect({:dependency_crashed, :x, %RuntimeError{message: "x"}})

    long = reason.(String.duplicate("é", 1500))
    assert byte_size(long) == 2048 and String.valid?(long)
    assert String.ends_with?(long, "...[truncated]")
  end

  # A Session on an external runtime: input it absorbed (no model call read
  # it), acknowledged up to `last_ack`, with one tool call around message 5.
  defp external(count, last_ack, patch \\ %{}) do
    messages =
      Enum.flat_map(1..count, fn id ->
        case id do
          5 ->
            [
              %{
                id: 5,
                seq: 5,
                role: "assistant",
                content: "",
                tool_calls: [%{"id" => "x1", "name" => "fs.read"}]
              }
            ]

          7 ->
            [%{id: 7, seq: 7, role: "tool", tool_call_id: "x1", content: "file"}]

          _ ->
            [
              %{
                id: id,
                seq: id,
                role: "user",
                content: "input #{id}",
                no_wake: true,
                source_message_id: "src-#{id}",
                trusted_origin: Map.put(@origin, "source_message_id", "src-#{id}")
              }
            ]
        end
      end)

    Session.new("agent", "ses1_0000000000000000002")
    |> Session.export()
    |> Map.merge(%{
      status: :idle,
      next_message_id: count + 1,
      last_seq: count,
      last_ack_message_id: last_ack,
      messages: messages
    })
    |> Map.merge(patch)
    |> Session.open()
  end

  test "an external runtime's acknowledged input moves under a new generation; its current turn stays" do
    # 8 acknowledged messages, `over` 8: nothing yet.
    assert Session.query(external(12, 8), :external_handover, {2, 8}) == []

    # 10 acknowledged: the cut is before the newest 2 of them (at 8), at the
    # end of a tool-closed group.
    assert [event] = Session.query(external(14, 10), :external_handover, {2, 8})
    assert event["type"] == "handover" and event["compacted_through"] == 8
    assert event["handover"]["reason"] == "external_runtime"
    assert event["handover"]["mode"] == "afresh"

    next = Session.apply_batch(external(14, 10), [event])
    assert Session.get(next, :compacted_through) == 8
    assert Session.get(next, :compacted_seq) == 8

    assert [%{"source_message_id" => "src-14"}] =
             Session.query(next, :current_turn_trusted_origins, ["src-14"])

    assert Session.query(next, :external_handover, {2, 8}) == []

    # A cut inside the tool call (at 6) moves back to the group's start.
    assert [%{"compacted_through" => 4}] =
             Session.query(external(12, 9), :external_handover, {3, 5})

    assert Session.query(external(14, 10, %{status: :active}), :external_handover, {2, 8}) == []
  end

  test "fresh input keeps its paired pre-delivery source-context headers in the new generation" do
    source_id = "groupconv:cnv1_alice:msg1_next:ptp1_alice"

    multi_context = %{
      id: 5,
      seq: 5,
      role: "summary",
      no_wake: true,
      source_message_id: source_id <> ":multi-session-context",
      content: "Multi-session catchup context"
    }

    source_context = %{
      id: 6,
      seq: 6,
      role: "summary",
      no_wake: true,
      source_message_id: source_id <> ":source-context",
      content: "Inbound message source: cnv1_alice"
    }

    fresh = %{
      id: 7,
      seq: 7,
      role: "user",
      source_message_id: source_id,
      content: "next question",
      trusted_origin: Map.put(@origin, "source_message_id", source_id)
    }

    state =
      session(%{
        messages: messages(190_000) ++ [multi_context, source_context, fresh],
        next_message_id: 8,
        last_seq: 7
      })

    {_result, event, next} = handed_over(state, :maybe_compact, facts())
    assert event["handover"]["reason"] == "context_limit"
    assert event["compacted_through"] == 4
    assert event["handover"]["pending_source_message_ids"] == []

    assert [
             %{role: "summary"},
             %{id: 5, role: "summary", content: "Multi-session catchup context"},
             %{id: 6, role: "summary", content: "Inbound message source: cnv1_alice"},
             %{id: 7, role: "user", content: "next question"}
           ] = Session.query(next, :provider_context)
  end

  test "a handover generation normalizes with empty provider states and no adopted prior context" do
    fresh = %{id: 5, seq: 5, role: "user", content: "fresh turn", trusted_origin: @origin}
    state = session(%{messages: messages(190_000) ++ [fresh], next_message_id: 6, last_seq: 5})

    {_result, _event, next} = handed_over(state, :maybe_compact, facts())
    {:ok, normalized} = Session.lifecycle(next, :normalize)

    assert Session.get(normalized, :context_provider_states) == %{}
    refute Session.query(normalized, :adopted_llm_context?)
  end
end
