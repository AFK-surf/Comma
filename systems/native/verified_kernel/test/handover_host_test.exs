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
end
