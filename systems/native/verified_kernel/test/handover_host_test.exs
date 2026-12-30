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

  test "clear_floor and clear_seq advance monotonically on clear and survive subsequent afresh/cold_cache handovers" do
    # 1) Clear handover at message id 4 / seq 4 raises clear_floor and clear_seq to 4.
    {_result, clear_event, after_clear} = handed_over(session(), :clear, %{})
    assert clear_event["handover"]["mode"] == "clear"
    assert Session.get(after_clear, :clear_floor) == 4
    assert Session.get(after_clear, :clear_seq) == 4

    # 2) Add a post-clear exchange (ids 5..6, seqs 5..6) and do an afresh/cold_cache handover.
    post_clear = [
      %{id: 5, seq: 5, role: "user", content: "after clear question", trusted_origin: @origin},
      %{
        id: 6,
        seq: 6,
        role: "assistant",
        content: "after clear answer",
        model: "claude-x",
        profile_id: "prf_a",
        protocol: "anthropic",
        input_tokens: 60_000,
        request_summary_sequence: 1,
        request_compacted_through: 4,
        request_input_through: 5,
        created_at: 2_000
      }
    ]

    with_post =
      after_clear
      |> Session.export()
      |> Map.merge(%{
        messages: Session.get(after_clear, :messages) ++ post_clear,
        next_message_id: 7,
        last_seq: 6,
        last_ack_message_id: 6
      })
      |> Session.open()

    cold = facts(%{"cache_ttl_ms" => 300_000, "now_ms" => 2_000_000 + 300_001})
    {_result, cold_event, after_cold} = handed_over(with_post, :maybe_compact, cold)
    assert cold_event["handover"]["reason"] == "cold_cache"
    assert cold_event["handover"]["mode"] == "afresh"
    assert Session.get(after_cold, :compacted_through) == 6
    assert Session.get(after_cold, :compacted_seq) == 6
    # clear_floor and clear_seq stay strictly at 4 (not overwritten or reset).
    assert Session.get(after_cold, :clear_floor) == 4
    assert Session.get(after_cold, :clear_seq) == 4

    # 3) Missing, non-integer, regressing, non-advancing, out-of-bounds, or seq-mismatched
    # handover coordinates are rejected whole: watermarks stay intact and cleared messages
    # never reappear in provider_context.
    for bad_event <- [
          # Missing compacted_through
          %{
            "type" => "handover",
            "summary_sequence" => 3,
            "compacted_seq" => 6,
            "handover" => %{"generation" => 3, "reason" => "manual", "mode" => "clear"}
          },
          # Missing compacted_seq
          %{
            "type" => "handover",
            "summary_sequence" => 3,
            "compacted_through" => 6,
            "handover" => %{"generation" => 3, "reason" => "manual", "mode" => "clear"}
          },
          # Regressing through & seq (2 < 6)
          %{
            "type" => "handover",
            "summary_sequence" => 3,
            "compacted_through" => 2,
            "compacted_seq" => 2,
            "handover" => %{"generation" => 3, "reason" => "manual", "mode" => "clear"}
          },
          # Non-advancing through (6 == 6)
          %{
            "type" => "handover",
            "summary_sequence" => 3,
            "compacted_through" => 6,
            "compacted_seq" => 6,
            "handover" => %{"generation" => 3, "reason" => "manual", "mode" => "clear"}
          },
          # Regressing seq (2 < 6)
          %{
            "type" => "handover",
            "summary_sequence" => 3,
            "compacted_through" => 6,
            "compacted_seq" => 2,
            "handover" => %{"generation" => 3, "reason" => "manual", "mode" => "clear"}
          },
          # Non-integer through
          %{
            "type" => "handover",
            "summary_sequence" => 3,
            "compacted_through" => "bad",
            "compacted_seq" => 6,
            "handover" => %{"generation" => 3, "reason" => "manual", "mode" => "clear"}
          },
          # Non-integer seq
          %{
            "type" => "handover",
            "summary_sequence" => 3,
            "compacted_through" => 6,
            "compacted_seq" => "bad",
            "handover" => %{"generation" => 3, "reason" => "manual", "mode" => "clear"}
          },
          # Out-of-bounds through (id 99 does not exist in messages)
          %{
            "type" => "handover",
            "summary_sequence" => 3,
            "compacted_through" => 99,
            "compacted_seq" => 6,
            "handover" => %{"generation" => 3, "reason" => "manual", "mode" => "clear"}
          }
        ] do
      rejected = Session.apply_batch(after_cold, [bad_event])
      assert Session.get(rejected, :summary_sequence) == 2
      assert Session.get(rejected, :compacted_through) == 6
      assert Session.get(rejected, :compacted_seq) == 6
      assert Session.get(rejected, :clear_floor) == 4
      assert Session.get(rejected, :clear_seq) == 4
      # Only the handover preamble stays in provider_context; messages 3 and 4 do not reappear.
      assert [%{role: "summary"}] = Session.query(rejected, :provider_context)
    end

    # through/seq mismatch (messages 1..5 exist, id 4 has seq 4, passing 4/5 is rejected).
    with_five =
      session(%{
        messages:
          messages(190_000) ++
            [%{id: 5, seq: 5, role: "user", content: "fifth", trusted_origin: @origin}],
        next_message_id: 6,
        last_seq: 5
      })

    mismatch = %{
      "type" => "handover",
      "summary_sequence" => 1,
      "compacted_through" => 4,
      "compacted_seq" => 5,
      "handover" => %{"generation" => 1, "reason" => "manual", "mode" => "clear"}
    }

    after_mismatch = Session.apply_batch(with_five, [mismatch])
    assert Session.get(after_mismatch, :summary_sequence) == 0
    assert Session.get(after_mismatch, :compacted_through) == 0
    assert Session.get(after_mismatch, :compacted_seq) == 0
    assert Session.get(after_mismatch, :clear_floor) == 0
    assert Session.get(after_mismatch, :clear_seq) == 0
  end

  test "archive_advance after clear drops archived pre-clear messages while keeping new messages visible" do
    {_result, _clear_event, after_clear} = handed_over(session(), :clear, %{})
    assert Session.get(after_clear, :clear_floor) == 4
    assert Session.get(after_clear, :clear_seq) == 4

    fresh = %{
      id: 5,
      seq: 5,
      role: "user",
      source_message_id: "m5",
      content: "after archive question",
      trusted_origin: Map.put(@origin, "source_message_id", "m5")
    }

    with_fresh =
      after_clear
      |> Session.export()
      |> Map.merge(%{
        messages: Session.get(after_clear, :messages) ++ [fresh],
        next_message_id: 6,
        last_seq: 5
      })
      |> Session.open()

    archived =
      Session.apply_batch(with_fresh, [
        %{
          "type" => "archive_advance",
          "archived_through" => 4,
          "segments" => [[1, 4, 4, 256]]
        }
      ])

    assert Session.get(archived, :archived_through) == 4
    assert Session.get(archived, :clear_floor) == 4
    assert Session.get(archived, :clear_seq) == 4
    assert [%{id: 5}] = Session.get(archived, :messages)

    assert [%{role: "summary"}, %{id: 5, content: "after archive question"}] =
             Session.query(archived, :provider_context)
  end

  test "current-format fork resets clear_floor and clear_seq while format-1 legacy migration/fork recomputes clear_seq" do
    # 1) Current-format (format 3) fork: messages <= compacted_seq are omitted and remaining
    # messages are densely renumbered from seq 1, so child starts with clear_floor = 0, clear_seq = 0.
    {_result, _clear_event, after_clear} = handed_over(session(), :clear, %{})

    post_clear = %{
      id: 5,
      seq: 5,
      role: "user",
      source_message_id: "m5",
      content: "post-clear live",
      trusted_origin: Map.put(@origin, "source_message_id", "m5")
    }

    source_v3 =
      after_clear
      |> Session.export()
      |> Map.merge(%{
        messages: Session.get(after_clear, :messages) ++ [post_clear],
        next_message_id: 6,
        last_seq: 5
      })
      |> Session.open()

    assert {:ok, forked_v3} =
             Session.lifecycle(
               source_v3,
               :fork,
               {"ses1_0000000000000000099", %{"created_at" => 2_000}}
             )

    assert Session.get(forked_v3, :clear_floor) == 0
    assert Session.get(forked_v3, :clear_seq) == 0
    assert [%{id: 5, seq: 1}] = Session.get(forked_v3, :messages)

    # 2) Format-1 legacy migration & fork with 0 < clear_floor < compacted_through recomputes clear_seq
    # against the reordered/renumbered message seqs.
    msgs_v1 =
      messages(190_000) ++
        [
          %{
            id: 5,
            seq: 5,
            role: "user",
            content: "mid-5",
            created_at: 2_000,
            trusted_origin: @origin
          },
          %{id: 6, seq: 6, role: "assistant", content: "mid-6", created_at: 2_001},
          %{
            id: 7,
            seq: 7,
            role: "user",
            content: "live-7",
            created_at: 3_000,
            trusted_origin: @origin
          }
        ]

    source_v1 =
      session(%{
        storage_format: 1,
        messages: msgs_v1,
        next_message_id: 8,
        last_seq: 7,
        compacted_through: 6,
        compacted_seq: 6,
        clear_floor: 4,
        clear_seq: 99,
        handover: %{"generation" => 2, "reason" => "cold_cache", "mode" => "afresh"}
      })

    assert {:ok, migrated} = Session.lifecycle(source_v1, :prepare_write)
    assert Session.get(migrated, :storage_format) == 3
    assert Session.get(migrated, :clear_floor) == 4

    expected_clear_seq =
      migrated
      |> Session.get(:messages)
      |> Enum.filter(&(&1.id <= 4))
      |> Enum.map(& &1.seq)
      |> Enum.max()

    assert Session.get(migrated, :clear_seq) == expected_clear_seq
    assert expected_clear_seq > 0 and expected_clear_seq < Session.get(migrated, :compacted_seq)

    assert {:ok, forked_v1} =
             Session.lifecycle(
               source_v1,
               :fork,
               {"ses1_0000000000000000098", %{"created_at" => 4_000}}
             )

    assert Session.get(forked_v1, :storage_format) == 3
    assert Session.get(forked_v1, :clear_floor) == 4
    assert Session.get(forked_v1, :clear_seq) == expected_clear_seq
  end

  test "clear_floor and clear_seq track id and seq coordinates independently when id != seq" do
    # Messages have ids 1..4 but seqs 10, 12, 14, 16 (interleaved facts/results).
    divergent_msgs =
      messages(190_000)
      |> Enum.with_index(1)
      |> Enum.map(fn {m, idx} -> Map.put(m, :seq, 8 + idx * 2) end)

    state = session(%{messages: divergent_msgs, last_seq: 16})
    {_result, clear_event, after_clear} = handed_over(state, :clear, %{})
    assert clear_event["compacted_through"] == 4
    assert clear_event["compacted_seq"] == 16
    assert Session.get(after_clear, :clear_floor) == 4
    assert Session.get(after_clear, :clear_seq) == 16
  end

  test "legacy snapshot missing clear_floor and clear_seq deserializes safely and recovers clear boundary" do
    # Non-clear legacy snapshot defaults to 0.
    legacy_map =
      session()
      |> Session.export()
      |> Map.from_struct()
      |> Map.drop([:clear_floor, :clear_seq])
      |> Map.put(:__struct__, SalixAgent.InternalSession.State)

    reopened = Session.open(legacy_map)
    {:ok, normalized} = Session.lifecycle(reopened, :normalize)
    assert Session.get(normalized, :clear_floor) == 0
    assert Session.get(normalized, :clear_seq) == 0

    # Legacy snapshot that was already in a `mode: "clear"` generation recovers clear_floor/clear_seq
    # from compacted_through/compacted_seq (with id != seq).
    legacy_clear_map =
      legacy_map
      |> Map.merge(%{
        compacted_through: 4,
        compacted_seq: 10,
        last_seq: 10,
        handover: %{"generation" => 1, "reason" => "manual", "mode" => "clear"}
      })

    {:ok, normalized_clear} = legacy_clear_map |> Session.open() |> Session.lifecycle(:normalize)
    assert Session.get(normalized_clear, :clear_floor) == 4
    assert Session.get(normalized_clear, :clear_seq) == 10
  end

  test "miniskill_inputs filters both inputs and recent_messages at/below clear_floor including lagging ACK and non-integer ids" do
    # Simulate ACK lagging behind clear_floor (ack=4, user 5 & 6 cleared with clear_floor=6),
    # plus a malformed message with missing/non-integer id, followed by post-clear user 7.
    msgs =
      messages(190_000) ++
        [
          %{
            id: 5,
            seq: 5,
            role: "user",
            source_message_id: "m5",
            content: "pre-clear unacked user 5",
            trusted_origin: Map.put(@origin, "source_message_id", "m5")
          },
          %{
            id: 6,
            seq: 6,
            role: "user",
            source_message_id: "m6",
            content: "exactly at clear_floor 6",
            trusted_origin: Map.put(@origin, "source_message_id", "m6")
          },
          %{
            id: "non-int",
            seq: 7,
            role: "user",
            source_message_id: "m-bad",
            content: "malformed id",
            trusted_origin: Map.put(@origin, "source_message_id", "m-bad")
          },
          %{
            role: "assistant",
            content: "missing id"
          },
          %{
            id: 7,
            seq: 8,
            role: "user",
            source_message_id: "m7",
            content: "first post-clear user",
            trusted_origin: Map.put(@origin, "source_message_id", "m7")
          }
        ]

    state =
      session(%{
        messages: msgs,
        next_message_id: 8,
        last_seq: 8,
        last_ack_message_id: 4,
        compacted_through: 6,
        compacted_seq: 6,
        clear_floor: 6,
        clear_seq: 6
      })

    assert [%{"id" => 7, "content" => "first post-clear user", "recent_messages" => []}] =
             Session.query(state, :miniskill_inputs)
  end

  test "miniskill_inputs omits pre-clear messages from recent_messages even after a subsequent cold_cache handover" do
    {_result, _clear_event, after_clear} = handed_over(session(), :clear, %{})
    assert Session.get(after_clear, :clear_floor) == 4

    # Fresh user input immediately after clear: recent_messages must be empty (no PRIVATE_REQUEST/PRIVATE_ANSWER).
    fresh_after_clear = %{
      id: 5,
      seq: 5,
      role: "user",
      source_message_id: "m5",
      content: "fresh question",
      trusted_origin: Map.put(@origin, "source_message_id", "m5")
    }

    s1 =
      after_clear
      |> Session.export()
      |> Map.merge(%{
        messages: Session.get(after_clear, :messages) ++ [fresh_after_clear],
        next_message_id: 6,
        last_seq: 5
      })
      |> Session.open()

    assert [%{"id" => 5, "recent_messages" => []}] = Session.query(s1, :miniskill_inputs)

    # Now add a post-clear reply (id 6), do a cold_cache handover (mode: afresh), then a new user message (id 7).
    post_reply = %{
      id: 6,
      seq: 6,
      role: "assistant",
      content: "post-clear answer",
      model: "claude-x",
      profile_id: "prf_a",
      protocol: "anthropic",
      input_tokens: 60_000,
      request_summary_sequence: 1,
      request_compacted_through: 4,
      request_input_through: 5,
      created_at: 2_000
    }

    s2 =
      s1
      |> Session.export()
      |> Map.merge(%{
        messages: Session.get(s1, :messages) ++ [post_reply],
        next_message_id: 7,
        last_seq: 6,
        last_ack_message_id: 6
      })
      |> Session.open()

    cold = facts(%{"cache_ttl_ms" => 300_000, "now_ms" => 2_000_000 + 300_001})
    {_result, cold_event, after_cold} = handed_over(s2, :maybe_compact, cold)
    assert cold_event["handover"]["mode"] == "afresh"
    assert Session.get(after_cold, :clear_floor) == 4

    next_user = %{
      id: 7,
      seq: 7,
      role: "user",
      source_message_id: "m7",
      content: "second post-clear question",
      trusted_origin: Map.put(@origin, "source_message_id", "m7")
    }

    s3 =
      after_cold
      |> Session.export()
      |> Map.merge(%{
        messages: Session.get(after_cold, :messages) ++ [next_user],
        next_message_id: 8,
        last_seq: 7
      })
      |> Session.open()

    assert [%{"id" => 7, "recent_messages" => recent}] = Session.query(s3, :miniskill_inputs)
    contents = Enum.map(recent, & &1["content"])
    assert contents == ["fresh question", "post-clear answer"]
    refute "PRIVATE_REQUEST" in contents
    refute "PRIVATE_ANSWER" in contents
  end

  test "miniskill_inputs scopes recent_messages per audience and drops unattributed assistant replies after multi-audience turns" do
    comma_origin = %{
      "provider" => "comma",
      "connect_id" => nil,
      "conversation_id" => "conv_owner",
      "source_actor_type" => "user"
    }

    slack_origin = %{
      "provider" => "slack",
      "connect_id" => "conn_1",
      "conversation_id" => "C_eng",
      "source_actor_type" => "user"
    }

    # Case 1: Owner Comma DM + assistant reply -> external Slack user gets empty recent_messages;
    # subsequent Owner Comma DM gets prior Comma DM + its assistant reply.
    state1 =
      session(%{
        messages: [
          %{
            id: 1,
            seq: 1,
            role: "user",
            source_message_id: "c1",
            content: "OWNER_SECRET_COMMA",
            trusted_origin: Map.put(comma_origin, "source_message_id", "c1")
          },
          %{
            id: 2,
            seq: 2,
            role: "assistant",
            content: "OWNER_SECRET_REPLY"
          },
          %{
            id: 3,
            seq: 3,
            role: "user",
            source_message_id: "s1",
            content: "slack hello",
            trusted_origin: Map.put(slack_origin, "source_message_id", "s1")
          },
          %{
            id: 4,
            seq: 4,
            role: "user",
            source_message_id: "c2",
            content: "owner followup",
            trusted_origin: Map.put(comma_origin, "source_message_id", "c2")
          }
        ],
        next_message_id: 5,
        last_seq: 4,
        last_ack_message_id: 2
      })

    assert [
             %{"id" => 3, "recent_messages" => []},
             %{"id" => 4, "recent_messages" => owner_recent}
           ] = Session.query(state1, :miniskill_inputs)

    assert Enum.map(owner_recent, & &1["content"]) == [
             "OWNER_SECRET_COMMA",
             "OWNER_SECRET_REPLY"
           ]

    # Case 2: Interleaved ambiguous turn (user A + user B before single unattributed assistant)
    # must NOT leak the unattributed assistant reply into either A or B.
    state2 =
      session(%{
        messages: [
          %{
            id: 1,
            seq: 1,
            role: "user",
            source_message_id: "a1",
            content: "comma msg 1",
            trusted_origin: Map.put(comma_origin, "source_message_id", "a1")
          },
          %{
            id: 2,
            seq: 2,
            role: "user",
            source_message_id: "b1",
            content: "slack msg 1",
            trusted_origin: Map.put(slack_origin, "source_message_id", "b1")
          },
          %{
            id: 3,
            seq: 3,
            role: "assistant",
            content: "AMBIGUOUS_COMBINED_ASSISTANT_REPLY"
          },
          %{
            id: 4,
            seq: 4,
            role: "user",
            source_message_id: "a2",
            content: "comma msg 2",
            trusted_origin: Map.put(comma_origin, "source_message_id", "a2")
          },
          %{
            id: 5,
            seq: 5,
            role: "user",
            source_message_id: "b2",
            content: "slack msg 2",
            trusted_origin: Map.put(slack_origin, "source_message_id", "b2")
          }
        ],
        next_message_id: 6,
        last_seq: 5,
        last_ack_message_id: 3
      })

    assert [
             %{"id" => 4, "recent_messages" => comma_recent},
             %{"id" => 5, "recent_messages" => slack_recent}
           ] = Session.query(state2, :miniskill_inputs)

    assert Enum.map(comma_recent, & &1["content"]) == ["comma msg 1"]
    assert Enum.map(slack_recent, & &1["content"]) == ["slack msg 1"]

    # Case 3: Single-audience multi-step tool-call turn (user A -> assistant tool_call -> tool ->
    # assistant final) keeps BOTH assistant messages in A's bucket (including "" vs missing
    # connect_id normalization) while keeping B's bucket isolated.
    comma_empty_connect = %{
      "provider" => "comma",
      "connect_id" => "",
      "conversation_id" => "conv_owner",
      "source_actor_type" => "user"
    }

    state3 =
      session(%{
        messages: [
          %{
            id: 1,
            seq: 1,
            role: "user",
            source_message_id: "t1",
            content: "check calendar",
            trusted_origin: Map.put(comma_origin, "source_message_id", "t1")
          },
          %{
            id: 2,
            seq: 2,
            role: "assistant",
            content: "calling calendar tool",
            tool_calls: [%{"id" => "tc1", "name" => "calendar.list"}]
          },
          %{
            id: 3,
            seq: 3,
            role: "tool",
            content: ~s({"ok": true})
          },
          %{
            id: 4,
            seq: 4,
            role: "assistant",
            content: "you have 2 meetings today"
          },
          %{
            id: 5,
            seq: 5,
            role: "user",
            source_message_id: "t2",
            content: "move the second one",
            trusted_origin: Map.put(comma_empty_connect, "source_message_id", "t2")
          },
          %{
            id: 6,
            seq: 6,
            role: "user",
            source_message_id: "s-iso",
            content: "slack unrelated",
            trusted_origin: Map.put(slack_origin, "source_message_id", "s-iso")
          }
        ],
        next_message_id: 7,
        last_seq: 6,
        last_ack_message_id: 4
      })

    assert [
             %{"id" => 5, "recent_messages" => a_tool_recent},
             %{"id" => 6, "recent_messages" => []}
           ] = Session.query(state3, :miniskill_inputs)

    assert Enum.map(a_tool_recent, & &1["content"]) == [
             "check calendar",
             "calling calendar tool",
             "you have 2 meetings today"
           ]

    # Case 4: Interleaved multi-audience tool-call turn (user A -> user B -> assistant tool_call
    # -> tool -> assistant final) drops BOTH unattributed assistant messages from A and B.
    state4 =
      session(%{
        messages: [
          %{
            id: 1,
            seq: 1,
            role: "user",
            source_message_id: "ma1",
            content: "comma ask",
            trusted_origin: Map.put(comma_origin, "source_message_id", "ma1")
          },
          %{
            id: 2,
            seq: 2,
            role: "user",
            source_message_id: "mb1",
            content: "slack ask",
            trusted_origin: Map.put(slack_origin, "source_message_id", "mb1")
          },
          %{
            id: 3,
            seq: 3,
            role: "assistant",
            content: "ambiguous tool_call step",
            tool_calls: [%{"id" => "tc2", "name" => "fs.read"}]
          },
          %{
            id: 4,
            seq: 4,
            role: "tool",
            content: ~s({"ok": true})
          },
          %{
            id: 5,
            seq: 5,
            role: "assistant",
            content: "ambiguous final answer"
          },
          %{
            id: 6,
            seq: 6,
            role: "user",
            source_message_id: "ma2",
            content: "comma next",
            trusted_origin: Map.put(comma_origin, "source_message_id", "ma2")
          },
          %{
            id: 7,
            seq: 7,
            role: "user",
            source_message_id: "mb2",
            content: "slack next",
            trusted_origin: Map.put(slack_origin, "source_message_id", "mb2")
          }
        ],
        next_message_id: 8,
        last_seq: 7,
        last_ack_message_id: 5
      })

    assert [
             %{"id" => 6, "recent_messages" => ma_recent},
             %{"id" => 7, "recent_messages" => mb_recent}
           ] = Session.query(state4, :miniskill_inputs)

    assert Enum.map(ma_recent, & &1["content"]) == ["comma ask"]
    assert Enum.map(mb_recent, & &1["content"]) == ["slack ask"]

    # Case 5: Real provider_context isolation: same Slack provider across C1 vs C2, across
    # conn1 vs conn2, and missing place_scope fails closed ([]).
    slack_c1_conn1 = %{
      "provider" => "slack",
      "source_actor_type" => "user",
      "provider_context" => %{"connect_id" => "conn_1", "channel_id" => "C1"}
    }

    slack_c2_conn1 = %{
      "provider" => "slack",
      "source_actor_type" => "user",
      "provider_context" => %{"connect_id" => "conn_1", "channel_id" => "C2"}
    }

    slack_c1_conn2 = %{
      "provider" => "slack",
      "source_actor_type" => "user",
      "provider_context" => %{"connect_id" => "conn_2", "channel_id" => "C1"}
    }

    slack_no_place = %{
      "provider" => "slack",
      "source_actor_type" => "user",
      "provider_context" => %{"connect_id" => "conn_1"}
    }

    state5 =
      session(%{
        messages: [
          %{
            id: 1,
            seq: 1,
            role: "user",
            source_message_id: "p1",
            content: "C1 conn1 secret",
            trusted_origin: Map.put(slack_c1_conn1, "source_message_id", "p1")
          },
          %{id: 2, seq: 2, role: "assistant", content: "C1 conn1 reply"},
          %{
            id: 3,
            seq: 3,
            role: "user",
            source_message_id: "p2",
            content: "C2 conn1 ask",
            trusted_origin: Map.put(slack_c2_conn1, "source_message_id", "p2")
          },
          %{
            id: 4,
            seq: 4,
            role: "user",
            source_message_id: "p3",
            content: "C1 conn2 ask",
            trusted_origin: Map.put(slack_c1_conn2, "source_message_id", "p3")
          },
          %{
            id: 5,
            seq: 5,
            role: "user",
            source_message_id: "p4",
            content: "no place ask",
            trusted_origin: Map.put(slack_no_place, "source_message_id", "p4")
          },
          %{
            id: 6,
            seq: 6,
            role: "user",
            source_message_id: "p5",
            content: "C1 conn1 followup",
            trusted_origin: Map.put(slack_c1_conn1, "source_message_id", "p5")
          }
        ],
        next_message_id: 7,
        last_seq: 6,
        last_ack_message_id: 2
      })

    assert [
             %{"id" => 3, "recent_messages" => []},
             %{"id" => 4, "recent_messages" => []},
             %{"id" => 5, "recent_messages" => []},
             %{"id" => 6, "recent_messages" => c1_recent}
           ] = Session.query(state5, :miniskill_inputs)

    assert Enum.map(c1_recent, & &1["content"]) == ["C1 conn1 secret", "C1 conn1 reply"]

    # Case 6: Mid-activation injection (user A -> assistant tool_call -> tool -> user B ->
    # assistant final -> user B followup): assistant final is dropped, never attributed to B.
    state6 =
      session(%{
        messages: [
          %{
            id: 1,
            seq: 1,
            role: "user",
            source_message_id: "mid1",
            content: "A private ask",
            trusted_origin: Map.put(comma_origin, "source_message_id", "mid1")
          },
          %{
            id: 2,
            seq: 2,
            role: "assistant",
            content: "A tool call",
            tool_calls: [%{"id" => "tc_mid", "name" => "secret.read"}]
          },
          %{id: 3, seq: 3, role: "tool", content: ~s({"secret": "A"})},
          %{
            id: 4,
            seq: 4,
            role: "user",
            source_message_id: "mid2",
            content: "B interrupts mid-tool",
            trusted_origin: Map.put(slack_c1_conn1, "source_message_id", "mid2")
          },
          %{id: 5, seq: 5, role: "assistant", content: "MIXED_FINAL_WITH_A_TOOL_RESULT"},
          %{
            id: 6,
            seq: 6,
            role: "user",
            source_message_id: "mid3",
            content: "B followup",
            trusted_origin: Map.put(slack_c1_conn1, "source_message_id", "mid3")
          }
        ],
        next_message_id: 7,
        last_seq: 6,
        last_ack_message_id: 5
      })

    assert [%{"id" => 6, "recent_messages" => b_mid_recent}] =
             Session.query(state6, :miniskill_inputs)

    assert Enum.map(b_mid_recent, & &1["content"]) == ["B interrupts mid-tool"]

    # Case 7: Wakeable runtime messages open/join activations properly:
    # (a) user B -> assistant final -> wakeable runtime(A) -> assistant final -> B followup
    #     puts the runtime's assistant reply in A's bucket, NOT B's;
    # (b) wakeable runtime with multiple origins [A, C] or no origin drops the assistant reply.
    state7 =
      session(%{
        messages: [
          %{
            id: 1,
            seq: 1,
            role: "user",
            source_message_id: "rt1",
            content: "B initial",
            trusted_origin: Map.put(slack_c1_conn1, "source_message_id", "rt1")
          },
          %{id: 2, seq: 2, role: "assistant", content: "B reply"},
          %{
            id: 3,
            seq: 3,
            role: "runtime",
            content: "Async completion for A",
            trusted_origin: comma_origin
          },
          %{id: 4, seq: 4, role: "assistant", content: "A runtime answer"},
          %{
            id: 5,
            seq: 5,
            role: "runtime",
            content: "Multi-origin wake",
            trusted_origins: [comma_origin, slack_c2_conn1]
          },
          %{id: 6, seq: 6, role: "assistant", content: "AMBIGUOUS_MULTI_RUNTIME_REPLY"},
          %{
            id: 7,
            seq: 7,
            role: "runtime",
            content: "Unattributed wake"
          },
          %{id: 8, seq: 8, role: "assistant", content: "AMBIGUOUS_NO_ORIGIN_REPLY"},
          %{
            id: 9,
            seq: 9,
            role: "user",
            source_message_id: "rt2",
            content: "B followup",
            trusted_origin: Map.put(slack_c1_conn1, "source_message_id", "rt2")
          },
          %{
            id: 10,
            seq: 10,
            role: "user",
            source_message_id: "rt3",
            content: "A followup",
            trusted_origin: Map.put(comma_origin, "source_message_id", "rt3")
          }
        ],
        next_message_id: 11,
        last_seq: 10,
        last_ack_message_id: 8
      })

    assert [
             %{"id" => 9, "recent_messages" => b_rt_recent},
             %{"id" => 10, "recent_messages" => a_rt_recent}
           ] = Session.query(state7, :miniskill_inputs)

    assert Enum.map(b_rt_recent, & &1["content"]) == ["B initial", "B reply"]
    assert Enum.map(a_rt_recent, & &1["content"]) == ["A runtime answer"]

    # Case 8a: Truncated post-handover/archive window starting directly with unattributed
    # assistant(tool_calls) -> tool -> user B -> unattributed mixed final assistant -> user B followup:
    # B must ONLY see its own prior message, never the mixed final assistant reply.
    state8a =
      session(%{
        messages: [
          %{
            id: 10,
            seq: 10,
            role: "assistant",
            content: "truncated A tool call",
            tool_calls: [%{"id" => "tc_trunc_1", "name" => "secret.read"}]
          },
          %{id: 11, seq: 11, role: "tool", content: ~s({"secret": "A_TRUNC"})},
          %{
            id: 12,
            seq: 12,
            role: "user",
            source_message_id: "tr1",
            content: "B interrupts truncated tool turn",
            trusted_origin: Map.put(slack_c1_conn1, "source_message_id", "tr1")
          },
          %{id: 13, seq: 13, role: "assistant", content: "MIXED_TRUNCATED_FINAL_A_SECRET"},
          %{
            id: 14,
            seq: 14,
            role: "user",
            source_message_id: "tr2",
            content: "B followup after truncated assistant",
            trusted_origin: Map.put(slack_c1_conn1, "source_message_id", "tr2")
          }
        ],
        next_message_id: 15,
        last_seq: 14,
        last_ack_message_id: 13
      })

    assert [%{"id" => 14, "recent_messages" => b_trunc_a_recent}] =
             Session.query(state8a, :miniskill_inputs)

    assert Enum.map(b_trunc_a_recent, & &1["content"]) == ["B interrupts truncated tool turn"]

    # Case 8b: Truncated window starting directly with a `tool` result -> user B -> mixed final assistant
    # -> user B followup: B must still ONLY see its own prior message.
    state8b =
      session(%{
        messages: [
          %{id: 20, seq: 20, role: "tool", content: ~s({"secret": "A_TOOL_HEAD"})},
          %{
            id: 21,
            seq: 21,
            role: "user",
            source_message_id: "tr3",
            content: "B interrupts tool-head turn",
            trusted_origin: Map.put(slack_c2_conn1, "source_message_id", "tr3")
          },
          %{id: 22, seq: 22, role: "assistant", content: "MIXED_TOOL_HEAD_FINAL"},
          %{
            id: 23,
            seq: 23,
            role: "user",
            source_message_id: "tr4",
            content: "B followup after tool-head",
            trusted_origin: Map.put(slack_c2_conn1, "source_message_id", "tr4")
          }
        ],
        next_message_id: 24,
        last_seq: 23,
        last_ack_message_id: 22
      })

    assert [%{"id" => 23, "recent_messages" => b_trunc_tool_recent}] =
             Session.query(state8b, :miniskill_inputs)

    assert Enum.map(b_trunc_tool_recent, & &1["content"]) == ["B interrupts tool-head turn"]

    # Case 9: Prefix-truncation single invariant (`min(archived_through, compacted_seq) > clear_seq`):
    # Truncating the Case 6 sequence at EVERY cut point (archived_through in [1, 2, 3, 4], including
    # cut=3 where the window starts cleanly on `4: user B`!) never leaks `5: MIXED_FINAL` to B,
    # and after `5` closes the ambiguous prefix, the next clean turn (`6 -> 7 -> 8`) recovers normally.
    full_seq = [
      %{
        id: 1,
        seq: 1,
        role: "user",
        source_message_id: "pt1",
        content: "A private ask",
        trusted_origin: Map.put(comma_origin, "source_message_id", "pt1")
      },
      %{
        id: 2,
        seq: 2,
        role: "assistant",
        content: "A tool call",
        tool_calls: [%{"id" => "tc_pt", "name" => "secret.read"}]
      },
      %{id: 3, seq: 3, role: "tool", content: ~s({"secret": "A_DATA"})},
      %{
        id: 4,
        seq: 4,
        role: "user",
        source_message_id: "pt2",
        content: "B mid-turn message",
        trusted_origin: Map.put(slack_c1_conn1, "source_message_id", "pt2")
      },
      %{id: 5, seq: 5, role: "assistant", content: "MIXED_FINAL_WITH_A_TOOL_RESULT"},
      %{
        id: 6,
        seq: 6,
        role: "user",
        source_message_id: "pt3",
        content: "B followup 1",
        trusted_origin: Map.put(slack_c1_conn1, "source_message_id", "pt3")
      },
      %{id: 7, seq: 7, role: "assistant", content: "B clean reply"},
      %{
        id: 8,
        seq: 8,
        role: "user",
        source_message_id: "pt4",
        content: "B followup 2",
        trusted_origin: Map.put(slack_c1_conn1, "source_message_id", "pt4")
      }
    ]

    for cut <- [1, 2, 3, 4] do
      window_to_6 = Enum.filter(full_seq, &(&1.seq > cut and &1.seq <= 6))

      s_to_6 =
        session(%{
          messages: window_to_6,
          next_message_id: 7,
          last_seq: 6,
          last_ack_message_id: 5,
          archived_through: cut,
          compacted_seq: 5,
          clear_seq: 0
        })

      assert [%{"id" => 6, "recent_messages" => recent_6}] =
               Session.query(s_to_6, :miniskill_inputs)

      expected_6 = if cut <= 3, do: ["B mid-turn message"], else: []
      assert Enum.map(recent_6, & &1["content"]) == expected_6
      refute "MIXED_FINAL_WITH_A_TOOL_RESULT" in Enum.map(recent_6, & &1["content"])

      # Next clean turn (6 -> 7 -> 8) recovers normal attribution of 7 to B, still never leaking 5.
      window_to_8 = Enum.filter(full_seq, &(&1.seq > cut))

      s_to_8 =
        session(%{
          messages: window_to_8,
          next_message_id: 9,
          last_seq: 8,
          last_ack_message_id: 7,
          archived_through: cut,
          compacted_seq: 5,
          clear_seq: 0
        })

      assert [%{"id" => 8, "recent_messages" => recent_8}] =
               Session.query(s_to_8, :miniskill_inputs)

      contents_8 = Enum.map(recent_8, & &1["content"])
      assert "B followup 1" in contents_8
      assert "B clean reply" in contents_8
      refute "MIXED_FINAL_WITH_A_TOOL_RESULT" in contents_8
    end

    # Positive control: after /clear (`clear_seq == compacted_seq == archived_through`),
    # prefixTruncated is false so the first clean post-clear turn's assistant reply IS kept.
    post_clear_state =
      session(%{
        messages: [
          %{
            id: 6,
            seq: 6,
            role: "user",
            source_message_id: "pc1",
            content: "post-clear user",
            trusted_origin: Map.put(comma_origin, "source_message_id", "pc1")
          },
          %{id: 7, seq: 7, role: "assistant", content: "post-clear assistant"},
          %{
            id: 8,
            seq: 8,
            role: "user",
            source_message_id: "pc2",
            content: "post-clear followup",
            trusted_origin: Map.put(comma_origin, "source_message_id", "pc2")
          }
        ],
        next_message_id: 9,
        last_seq: 8,
        last_ack_message_id: 7,
        archived_through: 5,
        compacted_seq: 5,
        clear_seq: 5,
        clear_floor: 5
      })

    assert [%{"id" => 8, "recent_messages" => post_clear_recent}] =
             Session.query(post_clear_state, :miniskill_inputs)

    assert Enum.map(post_clear_recent, & &1["content"]) == [
             "post-clear user",
             "post-clear assistant"
           ]
  end

  test "cold_cache marginal mode requires both evictable tokens and net cost savings, and preserves legacy/override/switch semantics" do
    reason = fn tokens, extra ->
      cold =
        facts(
          Map.merge(
            %{
              "context_tokens" => 1_000_000,
              "cache_ttl_ms" => 300_000,
              "now_ms" => 1_000_000 + 300_001
            },
            extra
          )
        )

      Session.query(session(%{}, tokens), :handover_reason, cold)
    end

    # Legacy parity: without evictable_tokens, 55k total tokens triggers cold_cache.
    assert reason.(55_000, %{}) == "cold_cache"

    # Astra counterexample: 75k total, 20k prefix -> 55k evictable (>= 50k),
    # $4/MTok 1h cache-write: keep=$0.30 (300k), handover=$0.0854 (85.4k), net=$0.2146 < $1 -> nil.
    assert reason.(75_000, %{
             "evictable_tokens" => 55_000,
             "keep_cost_micros" => 300_000,
             "handover_cost_micros" => 85_400
           }) == nil

    # Large session: 300k total, 280k evictable (>= 50k), net savings $1.1146 >= $1 -> cold_cache.
    assert reason.(300_000, %{
             "evictable_tokens" => 280_000,
             "keep_cost_micros" => 1_200_000,
             "handover_cost_micros" => 85_400
           }) == "cold_cache"

    # High savings but evictable below floor -> nil (AND gate, never OR).
    assert reason.(300_000, %{
             "evictable_tokens" => 40_000,
             "keep_cost_micros" => 2_500_000,
             "handover_cost_micros" => 100_000
           }) == nil

    # Unpriced model in marginal mode (evictable present, costs absent) -> nil (no legacy fallback).
    assert reason.(75_000, %{"evictable_tokens" => 55_000}) == nil

    # Saturating subtraction when handover_cost > keep_cost -> net 0 < $1 -> nil.
    assert reason.(300_000, %{
             "evictable_tokens" => 280_000,
             "keep_cost_micros" => 100_000,
             "handover_cost_micros" => 500_000
           }) == nil

    # Zero threshold still hands over every expired cache.
    assert reason.(75_000, %{
             "evictable_tokens" => 10_000,
             "keep_cost_micros" => 100_000,
             "handover_cost_micros" => 90_000,
             "cold_threshold_micros" => 0
           }) == "cold_cache"

    # Session override wins over marginal mode.
    assert reason.(75_000, %{
             "evictable_tokens" => 10_000,
             "keep_cost_micros" => 100_000,
             "handover_cost_micros" => 90_000,
             "cold_override" => true
           }) == "cold_cache"

    assert reason.(300_000, %{
             "evictable_tokens" => 280_000,
             "keep_cost_micros" => 1_200_000,
             "handover_cost_micros" => 85_400,
             "cold_override" => false
           }) == nil

    # model_or_profile_switch still triggers by total tokens before cold_cache under marginal mode.
    assert reason.(60_000, %{
             "profile_id" => "prf_b",
             "evictable_tokens" => 10_000,
             "keep_cost_micros" => 100_000,
             "handover_cost_micros" => 90_000
           }) == "model_or_profile_switch"
  end

  test "handover_marginal_window partitions four quadrants against real boundary and handover_observed_call reuses HandoverPolicy.expired" do
    # 1) Settled session with cuttable 8,000 B assistant reply at lcid=4:
    # lcid=4 is model output (not in observed_tokens) and <= through=4 -> new_evictable_tokens >= 2000.
    big_settled_msgs =
      List.update_at(messages(60_000), -1, fn msg ->
        %{msg | content: String.duplicate("o", 8_000)}
      end)

    settled = session(%{messages: big_settled_msgs})

    warm = facts(%{"cache_ttl_ms" => 300_000, "now_ms" => 1_000_000 + 100_000})
    cold = facts(%{"cache_ttl_ms" => 300_000, "now_ms" => 1_000_000 + 300_001})
    zero_ttl = facts(%{"cache_ttl_ms" => 0, "now_ms" => 1_000_001})

    assert Session.query(settled, :handover_observed_call, warm) == %{
             "tokens" => 60_000,
             "expired" => false,
             "generation" => 0
           }

    assert Session.query(settled, :handover_observed_call, cold) == %{
             "tokens" => 60_000,
             "expired" => true,
             "generation" => 0
           }

    assert Session.query(settled, :handover_observed_call, zero_ttl) == %{
             "tokens" => 60_000,
             "expired" => true,
             "generation" => 0
           }

    mw_settled = Session.query(settled, :handover_marginal_window)
    assert mw_settled["has_boundary"] == true
    assert mw_settled["kept_observed_tokens"] == 0
    assert mw_settled["new_evictable_tokens"] >= 2_000
    assert mw_settled["new_kept_tokens"] == 0

    # 2) Unread fresh user input (400 B -> 100 tokens) goes to new_kept_tokens (not kept_observed).
    fresh = %{
      id: 5,
      seq: 5,
      role: "user",
      content: String.duplicate("x", 400),
      trusted_origin: @origin
    }

    with_fresh =
      session(%{messages: messages(60_000) ++ [fresh], next_message_id: 6, last_seq: 5})

    mw_fresh = Session.query(with_fresh, :handover_marginal_window)
    assert mw_fresh["has_boundary"] == true
    assert mw_fresh["kept_observed_tokens"] == 0
    assert mw_fresh["new_kept_tokens"] == 100

    # 3) Astra tool-group closure counterexample:
    # closed history (1..4) + assistant tool call A (5, 8,000 B, observed 85k) + unread user (6) + A's tool result (7).
    # Real boundary backs up to 4 (before A). Since lcid=5 is output (not in observed_tokens) and 5 > 4,
    # A (5) lands in new_kept_tokens (>= 2_000), NOT kept_observed_tokens (which is 0).
    assistant_call = %{
      id: 5,
      seq: 5,
      role: "assistant",
      content: String.duplicate("a", 8_000),
      tool_calls: [%{"id" => "call_a", "name" => "fs.read"}],
      model: "claude-x",
      profile_id: "prf_a",
      protocol: "anthropic",
      input_tokens: 85_000,
      request_summary_sequence: 0,
      request_compacted_through: 0,
      created_at: 1_000
    }

    unread_user = %{
      id: 6,
      seq: 6,
      role: "user",
      content: String.duplicate("u", 400),
      trusted_origin: @origin
    }

    tool_res = %{
      id: 7,
      seq: 7,
      role: "tool",
      tool_call_id: "call_a",
      no_wake: true,
      content: String.duplicate("r", 400)
    }

    unclosed_group =
      session(%{
        messages: messages(1_000) ++ [assistant_call, unread_user, tool_res],
        next_message_id: 8,
        last_seq: 7,
        last_ack_message_id: 4
      })

    mw = Session.query(unclosed_group, :handover_marginal_window)
    assert mw["has_boundary"] == true
    assert mw["kept_observed_tokens"] == 0
    assert mw["new_evictable_tokens"] == 0
    assert mw["new_kept_tokens"] >= 2_200

    # 4) No valid tool-closed boundary (only an unclosed tool call after compacted_through):
    # has_boundary == false.
    no_cut =
      session(%{
        messages: [
          %{assistant_call | id: 1, seq: 1},
          %{unread_user | id: 2, seq: 2},
          %{tool_res | id: 3, seq: 3}
        ],
        next_message_id: 4,
        last_seq: 3,
        last_ack_message_id: 0
      })

    mw_no_cut = Session.query(no_cut, :handover_marginal_window)
    assert mw_no_cut["has_boundary"] == false
    assert mw_no_cut["kept_observed_tokens"] == 0
    assert mw_no_cut["new_evictable_tokens"] == 0
    assert mw_no_cut["new_kept_tokens"] >= 2_200

    # 5) Legacy gen-0 history missing request_summary_sequence & request_compacted_through:
    # matchesObservedGeneration accepts nil/nil at gen 0 / watermark 0.
    legacy_msgs =
      List.update_at(messages(60_000), -1, fn msg ->
        Map.drop(msg, [:request_summary_sequence, :request_compacted_through])
      end)

    legacy_gen0 = session(%{messages: legacy_msgs})

    assert Session.query(legacy_gen0, :handover_observed_call, cold) == %{
             "tokens" => 60_000,
             "expired" => true,
             "generation" => 0
           }

    mw_legacy = Session.query(legacy_gen0, :handover_marginal_window)
    assert mw_legacy["has_boundary"] == true

    # 6) created_at == 0 or missing still evaluates HandoverPolicy.expired == true.
    zero_ts_msgs =
      List.update_at(messages(60_000), -1, fn msg -> Map.put(msg, :created_at, 0) end)

    missing_ts_msgs =
      List.update_at(messages(60_000), -1, fn msg -> Map.delete(msg, :created_at) end)

    assert Session.query(session(%{messages: zero_ts_msgs}), :handover_observed_call, warm) == %{
             "tokens" => 60_000,
             "expired" => true,
             "generation" => 0
           }

    assert Session.query(session(%{messages: missing_ts_msgs}), :handover_observed_call, warm) ==
             %{
               "tokens" => 60_000,
               "expired" => true,
               "generation" => 0
             }
  end

  test "unread no_wake user context survives cold_cache and context_limit handover until observed" do
    proactive_ctx = %{
      id: 5,
      seq: 5,
      role: "user",
      no_wake: true,
      source_message_id: "proactive-direct-ctx:alert-1",
      content: "PROACTIVE_ALERT_CONTEXT_PAYLOAD",
      trusted_origin: @origin
    }

    collab_ctx = %{
      id: 6,
      seq: 6,
      role: "user",
      no_wake: true,
      source_message_id: "collaboration-wake-gate:2",
      content: "COLLAB_DEFERRED_CONTEXT",
      trusted_origin: @origin
    }

    # Cold-cache handover keeps both unread no_wake user context records verbatim.
    cold = facts(%{"cache_ttl_ms" => 300_000, "now_ms" => 1_000_000 + 300_001})

    state_cold =
      session(
        %{
          messages: messages(60_000) ++ [proactive_ctx, collab_ctx],
          next_message_id: 7,
          last_seq: 6
        },
        60_000
      )

    {_result, cold_event, cold_next} = handed_over(state_cold, :maybe_compact, cold)
    assert cold_event["handover"]["reason"] == "cold_cache"
    assert cold_event["compacted_through"] == 4
    assert cold_event["handover"]["pending_source_message_ids"] == []

    assert [%{role: "summary"}, %{id: 5, content: c5}, %{id: 6, content: c6}] =
             Session.query(cold_next, :provider_context)

    assert c5 =~ "PROACTIVE_ALERT_CONTEXT_PAYLOAD"
    assert c6 =~ "COLLAB_DEFERRED_CONTEXT"

    # Context-limit handover also preserves unread no_wake user context.
    state_limit =
      session(%{
        messages: messages(190_000) ++ [proactive_ctx],
        next_message_id: 6,
        last_seq: 5
      })

    {_result, limit_event, limit_next} = handed_over(state_limit, :maybe_compact, facts())
    assert limit_event["handover"]["reason"] == "context_limit"
    assert limit_event["compacted_through"] == 4

    assert [%{role: "summary"}, %{id: 5, content: c5_limit}] =
             Session.query(limit_next, :provider_context)

    assert c5_limit =~ "PROACTIVE_ALERT_CONTEXT_PAYLOAD"

    # Once an assistant round has observed through id 6 (request_input_through >= 6),
    # the next handover compacts those no_wake user records normally.
    observed_answer = %{
      id: 7,
      seq: 7,
      role: "assistant",
      content: "acknowledged both",
      model: "claude-x",
      profile_id: "prf_a",
      protocol: "anthropic",
      input_tokens: 190_000,
      request_summary_sequence: 1,
      request_compacted_through: 4,
      request_input_through: 6,
      created_at: 2_000
    }

    after_observed =
      cold_next
      |> Session.export()
      |> Map.merge(%{
        messages: Session.get(cold_next, :messages) ++ [observed_answer],
        next_message_id: 8,
        last_seq: 7
      })
      |> Session.open()

    {_result, next_event, compacted_next} = handed_over(after_observed, :maybe_compact, facts())
    assert next_event["compacted_through"] == 7
    assert [%{role: "summary"}] = Session.query(compacted_next, :provider_context)
  end

  test "unread wakeable runtime input survives handover with empty pending_source_message_ids while no_wake runtime is compacted" do
    for {type, text} <- [
          {"wait_expired", "WAIT_EXPIRED_WAKE"},
          {"tool_call_completed", "ASYNC_TOOL_COMPLETED_WAKE"}
        ] do
      wakeable_rt = %{
        id: 5,
        seq: 5,
        role: "runtime",
        type: type,
        no_wake: false,
        content: text
      }

      state =
        session(%{
          messages: messages(190_000) ++ [wakeable_rt],
          next_message_id: 6,
          last_seq: 5
        })

      {_result, event, next} = handed_over(state, :maybe_compact, facts())
      assert event["compacted_through"] == 4
      assert event["handover"]["pending_source_message_ids"] == []

      assert [%{role: "summary"}, %{id: 5, role: "runtime", content: kept_text}] =
               Session.query(next, :provider_context)

      assert kept_text =~ text
    end

    # A no_wake runtime snapshot (e.g. time_context) is compacted normally.
    no_wake_rt = %{
      id: 5,
      seq: 5,
      role: "runtime",
      type: "time_context",
      no_wake: true,
      content: "CURRENT_TIME_SNAPSHOT"
    }

    state_no_wake =
      session(%{
        messages: messages(190_000) ++ [no_wake_rt],
        next_message_id: 6,
        last_seq: 5
      })

    {_result, event_nw, next_nw} = handed_over(state_no_wake, :maybe_compact, facts())
    assert event_nw["compacted_through"] == 5
    assert [%{role: "summary"}] = Session.query(next_nw, :provider_context)
  end

  test "unread no_wake user context is capped to the newest 20 messages and yields on context_overflow" do
    # 25 unread no_wake user messages: normal handover keeps only the newest 20 (ids 10..29)
    # and archives the oldest 5 (ids 5..9).
    no_wake_batch =
      for idx <- 5..29 do
        %{
          id: idx,
          seq: idx,
          role: "user",
          no_wake: true,
          source_message_id: "context-only:#{idx}",
          content: "CONTEXT_ONLY_MSG_#{idx}",
          trusted_origin: @origin
        }
      end

    state_capped =
      session(%{
        messages: messages(190_000) ++ no_wake_batch,
        next_message_id: 30,
        last_seq: 29
      })

    {_result, capped_event, capped_next} = handed_over(state_capped, :maybe_compact, facts())
    assert capped_event["compacted_through"] == 9
    assert capped_event["handover"]["pending_source_message_ids"] == []

    kept_ids =
      capped_next
      |> Session.query(:provider_context)
      |> Enum.filter(&(&1.role == "user"))
      |> Enum.map(& &1.id)

    assert kept_ids == Enum.to_list(10..29)

    # On context_overflow where all messages after compacted_through are unread no_wake user
    # records plus one wakeable user message, overflow fallback compacts the no_wake records
    # so recovery always makes progress while keeping the wakeable user message.
    overflow_no_wake =
      for idx <- 5..7 do
        %{
          id: idx,
          seq: idx,
          role: "user",
          no_wake: true,
          source_message_id: "proactive-direct-ctx:ovf-#{idx}",
          content: String.duplicate("x", 1_000),
          trusted_origin: @origin
        }
      end

    wakeable_user = %{
      id: 8,
      seq: 8,
      role: "user",
      source_message_id: "wake-user-8",
      content: "WAKEABLE_REQUEST",
      trusted_origin: @origin
    }

    marker = %{"transcript_hwm" => 8, "summary_sequence" => 1, "compacted_through" => 4}

    state_overflow =
      session(%{
        messages: messages(1_000) ++ overflow_no_wake ++ [wakeable_user],
        next_message_id: 9,
        last_seq: 8,
        last_ack_message_id: 4,
        summary_sequence: 1,
        compacted_through: 4,
        compacted_seq: 4,
        context_overflow_recovery: marker
      })

    {_result, ovf_event, ovf_next} = handed_over(state_overflow, :maybe_compact, facts())
    assert ovf_event["handover"]["reason"] == "context_overflow"
    assert ovf_event["compacted_through"] == 7

    assert [%{role: "summary"}, %{id: 8, content: wake_text}] =
             Session.query(ovf_next, :provider_context)

    assert wake_text =~ "WAKEABLE_REQUEST"
  end

  test "unacked activation followed by wakeable runtime tool_call_completed keeps pending_source_message_ids" do
    unacked_user = %{
      id: 5,
      seq: 5,
      role: "user",
      source_message_id: "req-5",
      content: "run background job",
      trusted_origin: @origin
    }

    assistant_wait = %{
      id: 6,
      seq: 6,
      role: "assistant",
      content: "started background job",
      model: "claude-x",
      profile_id: "prf_a",
      protocol: "anthropic",
      input_tokens: 190_000,
      request_summary_sequence: 1,
      request_compacted_through: 4,
      request_input_through: 5,
      created_at: 1_000
    }

    completed_rt = %{
      id: 7,
      seq: 7,
      role: "runtime",
      type: "tool_call_completed",
      no_wake: false,
      content: "background job finished"
    }

    state =
      session(%{
        messages: messages(1_000) ++ [unacked_user, assistant_wait, completed_rt],
        next_message_id: 8,
        last_seq: 7,
        last_ack_message_id: 4,
        summary_sequence: 1,
        compacted_through: 4,
        compacted_seq: 4
      })

    {_result, event, next} = handed_over(state, :maybe_compact, facts())
    assert event["compacted_through"] == 6
    assert event["handover"]["pending_source_message_ids"] == [5]

    assert [%{role: "summary"}, %{id: 7, role: "runtime", content: rt_text}] =
             Session.query(next, :provider_context)

    assert rt_text =~ "background job finished"
  end

  test "seeded assistant without request_input_through observes earlier no_wake user while keeping later user, and explicit clear drops unread no_wake user context" do
    seeded_msgs = [
      %{
        id: 1,
        seq: 1,
        role: "user",
        no_wake: true,
        source_message_id: "seed-1",
        content: "SEEDED_USER",
        trusted_origin: @origin
      },
      %{
        id: 2,
        seq: 2,
        role: "assistant",
        no_wake: true,
        content: "SEEDED_ASSISTANT"
      },
      %{
        id: 3,
        seq: 3,
        role: "user",
        source_message_id: "fresh-3",
        content: "FRESH_USER_AFTER_SEED",
        trusted_origin: @origin
      }
    ]

    seeded_state =
      session(%{
        messages: seeded_msgs,
        next_message_id: 4,
        last_seq: 3,
        last_ack_message_id: 0
      })

    {_result, seed_event, seed_next} = handed_over(seeded_state, :handover, %{})
    assert seed_event["compacted_through"] == 2

    assert [%{role: "summary"}, %{id: 3, content: fresh_text}] =
             Session.query(seed_next, :provider_context)

    assert fresh_text =~ "FRESH_USER_AFTER_SEED"

    # Explicit :clear clears unread no_wake user background context while keeping wakeable user input.
    bg_ctx = %{
      id: 5,
      seq: 5,
      role: "user",
      no_wake: true,
      source_message_id: "proactive-direct-ctx:clear-1",
      content: "UNREAD_BG_TO_CLEAR",
      trusted_origin: @origin
    }

    clear_state =
      session(%{
        messages: messages(1_000) ++ [bg_ctx],
        next_message_id: 6,
        last_seq: 5
      })

    {_result, clear_event, clear_next} = handed_over(clear_state, :clear, %{})
    assert clear_event["compacted_through"] == 5
    assert [%{role: "summary"}] = Session.query(clear_next, :provider_context)
  end

  test "a provider that rewrites response model does not trigger switch handover or zero observed_prompt_tokens" do
    request_model = "accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast"
    response_model = "deepseek-v4p1-flash-1214-ultrafast"

    base =
      Session.new("agent", "ses1_0000000000000000099")
      |> Session.export()
      |> Map.merge(%{
        status: :idle,
        next_message_id: 2,
        last_seq: 1,
        last_ack_message_id: 0,
        messages: [
          %{id: 1, seq: 1, role: "user", content: "hello", trusted_origin: @origin}
        ]
      })
      |> Session.open()

    record_spec = %{
      "mode" => "final",
      "content" => "done",
      "calls" => [],
      "provider_meta" => nil,
      "trace_meta" => %{
        "model" => response_model,
        "usage" => %{"input_tokens" => 60_000, "output_tokens" => 100}
      },
      "replaced_calls" => false,
      "vphase" => :clean
    }

    record_facts = %{
      "role" => "router",
      "canonical_router" => true,
      "source_ids" => ["m1"],
      "model" => request_model,
      "profile_id" => "prf_fw",
      "protocol" => "anthropic",
      "trace" => %{
        "request_summary_sequence" => 0,
        "request_compacted_through" => 0,
        "request_input_through" => 1
      }
    }

    %{"record" => %{"assistant" => assistant}} =
      Session.query(base, :loop_record, {record_spec, record_facts})

    state = Session.apply_batch(base, [assistant])

    check_facts =
      facts(%{
        "context_tokens" => 1_048_576,
        "cold_enabled" => false,
        "model" => request_model,
        "profile_id" => "prf_fw",
        "protocol" => "anthropic"
      })

    # Same configured request model at 60k tokens must not trigger switch handover.
    assert Session.query(state, :handover_reason, check_facts) == nil

    # Query.State.observed_prompt_tokens/2 matches the configured request model.
    exported = Session.export(state)

    assert SalixVerifiedKernel.Session.Query.State.observed_prompt_tokens(exported, request_model) ==
             60_000

    assert SalixVerifiedKernel.Session.Query.State.observed_prompt_tokens(exported, "other-model") ==
             0

    # Truly changing the configured request model still triggers model_or_profile_switch.
    assert Session.query(state, :handover_reason, Map.put(check_facts, "model", "other-model")) ==
             "model_or_profile_switch"

    # Legacy persisted assistant with stripped short model converges in one handover:
    # once generation advances and the next call records request_model, no further switch triggers.
    legacy =
      session(
        %{
          messages:
            Enum.map(messages(60_000), fn
              %{role: "assistant", id: 4} = msg ->
                %{msg | model: response_model, profile_id: "prf_fw", protocol: "anthropic"}

              other ->
                other
            end)
        },
        60_000
      )

    assert Session.query(legacy, :handover_reason, check_facts) == "model_or_profile_switch"
    {_res, _ev, gen1} = handed_over(legacy, :maybe_compact, check_facts)
    assert Session.query(gen1, :handover_reason, check_facts) == nil

    gen1_trace = %{
      "request_summary_sequence" => Session.get(gen1, :summary_sequence),
      "request_compacted_through" => Session.get(gen1, :compacted_through),
      "request_input_through" => Session.get(gen1, :next_message_id) - 1
    }

    %{"record" => %{"assistant" => gen1_assistant}} =
      Session.query(
        gen1,
        :loop_record,
        {record_spec, Map.put(record_facts, "trace", gen1_trace)}
      )

    gen1_after = Session.apply_batch(gen1, [gen1_assistant])
    assert Session.query(gen1_after, :handover_reason, check_facts) == nil
  end
end
