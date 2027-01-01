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

  test "guards outcome=blocked with reply (Question Card) and enforces per-key multi-handoff coverage" do
    handoff_k1 =
      Map.merge(@handoff, %{
        "conversation_id" => "home-1",
        "proactive_handoff_key" => "k1",
        "proactive_handoff_generation" => 1
      })

    handoff_k2 =
      Map.merge(@handoff, %{
        "source_message_id" => "handoff-2",
        "conversation_id" => "home-1",
        "proactive_handoff_key" => "k2",
        "proactive_handoff_generation" => 1
      })

    question_card_blocked =
      end_turn(%{
        "outcome" => "blocked",
        "reason" => "waiting for user choice",
        "reply" => %{
          "tool" => "im_api.internal.send_message",
          "params" => %{
            "connect_id" => "internal",
            "conversation_id" => "home-1",
            "content" => [%{"type" => "question", "question" => "Proceed?"}]
          }
        }
      })

    question_card_other_conv =
      end_turn(%{
        "outcome" => "blocked",
        "reason" => "waiting for user choice",
        "reply" => %{
          "tool" => "im_api.internal.send_message",
          "params" => %{
            "connect_id" => "internal",
            "conversation_id" => "other-conv",
            "content" => [%{"type" => "question", "question" => "Proceed?"}]
          }
        }
      })

    # A single-handoff Question Card blocked-with-reply targeting another conversation is refused;
    # targeting Home itself is eligible for atomic single-turn commit_before_terminal_reply!
    assert refused?(question_card_other_conv, session(handoff_k1))

    # When proactive_adapter is absent, even a Home blocked-with-reply is refused.
    prev_adapter = SystemsRuntime.get_env(:salix_agent, :proactive_adapter)
    SystemsRuntime.delete_env(:salix_agent, :proactive_adapter)

    try do
      assert refused?(question_card_blocked, session(handoff_k1))
    after
      if is_nil(prev_adapter),
        do: SystemsRuntime.delete_env(:salix_agent, :proactive_adapter),
        else: SystemsRuntime.put_env(:salix_agent, :proactive_adapter, prev_adapter)
    end

    # When proactive_adapter is configured, single-handoff Home blocked-with-reply is admitted
    # AND commit_before_terminal_reply! atomically commits proactive.act(notify) for outcome=blocked.
    defmodule FakeProactiveAdapter do
      def authorize_notify(_ctx, _key, _generation), do: :ok

      def act(args, _ctx) do
        send(self(), {:implicit_notify_committed, args})
        {:ok, %{"ok" => true}}
      end
    end

    SystemsRuntime.put_env(:salix_agent, :proactive_adapter, FakeProactiveAdapter)

    try do
      refute refused?(question_card_blocked, session(handoff_k1))

      assert :ok =
               ProactiveHandoffGuard.commit_before_terminal_reply!(
                 "im_api.internal.send_message",
                 %{"connect_id" => "internal", "conversation_id" => "home-1"},
                 %{
                   proactive_implicit_notify: %{
                     key: "k1",
                     generation: 1,
                     conversation_id: "home-1"
                   },
                   terminal_decision_outcome: "blocked",
                   terminal_reply_binding: %{"kind" => "internal_system"},
                   tool_call_id: "tc-blocked-1"
                 }
               )

      assert_received {:implicit_notify_committed,
                       %{"action" => "notify", "key" => "k1", "generation" => 1}}
    after
      if is_nil(prev_adapter),
        do: SystemsRuntime.delete_env(:salix_agent, :proactive_adapter),
        else: SystemsRuntime.put_env(:salix_agent, :proactive_adapter, prev_adapter)
    end

    # Multi-handoff activation: recording only k1 must STILL refuse until k2 is also recorded.
    u1 = %{id: 1, role: "user", source_message_id: "handoff-1", trusted_origin: handoff_k1}
    u2 = %{id: 2, role: "user", source_message_id: "handoff-2", trusted_origin: handoff_k2}

    act_k1 =
      assistant(3, %{
        "id" => "a1",
        "name" => "call",
        "args" => %{"tool" => "proactive.act", "params" => %{"action" => "notify", "key" => "k1"}}
      })

    act_k2 =
      assistant(4, %{
        "id" => "a2",
        "name" => "call",
        "args" => %{"tool" => "proactive.act", "params" => %{"action" => "quiet", "key" => "k2"}}
      })

    multi_base =
      InternalSession.open(%{
        InternalSession.export(InternalSession.new("agent", @session_id))
        | messages: [u1, u2, act_k1],
          next_message_id: 4
      })

    done = end_turn(%{"outcome" => "done", "no_reply" => true})
    assert refused?(done, multi_base)
    assert refused?(question_card_blocked, multi_base)

    multi_both =
      InternalSession.open(%{
        InternalSession.export(InternalSession.new("agent", @session_id))
        | messages: [u1, u2, act_k1, act_k2],
          next_message_id: 5
      })

    refute refused?(done, multi_both)
    refute refused?(question_card_blocked, multi_both)
  end

  test "stays active when prior-turn compaction precedes the new handoff message and guards multi-call/premature sends" do
    # Reproduces real post-compaction session state: prior turn ack=10, trailing
    # no_wake runtime message compacted at id=11 (compacted_through=11 > ack=10),
    # and the new proactive handoff enters uncompacted at id=12.
    handoff_12 =
      Map.merge(@handoff, %{
        "source_message_id" => "handoff-12",
        "conversation_id" => "home-1",
        "proactive_handoff_key" => "k12",
        "proactive_handoff_generation" => 1
      })

    msg_12 = %{
      id: 12,
      role: "user",
      source_message_id: "handoff-12",
      trusted_origin: handoff_12
    }

    post_compaction =
      InternalSession.open(%{
        InternalSession.export(InternalSession.new("agent", @session_id))
        | messages: [msg_12],
          last_ack_message_id: 10,
          compacted_through: 11,
          next_message_id: 13
      })

    done = end_turn(%{"outcome" => "done", "no_reply" => true})
    assert refused?(done, post_compaction)

    # Once compaction reaches the handoff message itself (id=12), guard fails open.
    compacted_handoff =
      InternalSession.open(%{
        InternalSession.export(InternalSession.new("agent", @session_id))
        | messages: [msg_12],
          last_ack_message_id: 10,
          compacted_through: 12,
          next_message_id: 13
      })

    refute refused?(done, compacted_handoff)

    # Multi-call batch containing end_turn without proactive.act refuses end_turn.
    multi_end =
      {:assistant, "",
       [
         %{id: "r1", name: "call", args: %{"tool" => "proactive.state", "params" => %{}}},
         %{id: "e1", name: "end_turn", args: %{"outcome" => "done", "no_reply" => true}}
       ]}

    {:assistant, "", [read_call, refused_end]} =
      ProactiveHandoffGuard.guard(multi_end, post_compaction, "router")

    assert read_call[:guidance_reason] == nil
    assert refused_end[:guidance_reason] == "unrecorded_proactive_handoff"

    # Premature direct Home or personal IM send before proactive.act is refused.
    direct_home_send =
      {:assistant, "",
       [
         %{
           id: "s1",
           name: "call",
           args: %{
             "tool" => "im_api.internal.send_message",
             "params" => %{"connect_id" => "internal", "conversation_id" => "home-1"}
           }
         }
       ]}

    {:assistant, "", [refused_home]} =
      ProactiveHandoffGuard.guard(direct_home_send, post_compaction, "router")

    assert refused_home[:guidance_reason] == "unrecorded_proactive_handoff"
    assert [%{name: "call"}] = ProactiveHandoffGuard.model_calls([refused_home])

    direct_tg_send =
      {:assistant, "",
       [
         %{
           id: "s2",
           name: "call",
           args: %{
             "tool" => "im_api.telegram.send_message",
             "params" => %{"connect_id" => "tg1", "chat_id" => "1", "text" => "hi"}
           }
         }
       ]}

    {:assistant, "", [refused_tg]} =
      ProactiveHandoffGuard.guard(direct_tg_send, post_compaction, "router")

    assert refused_tg[:guidance_reason] == "unrecorded_proactive_handoff"

    # Guard stays active during visible-reply repair (e.g., after a Turn-1 refusal or model-only tool failure).
    {:assistant, "", [repair_refused_done]} =
      ProactiveHandoffGuard.guard(done, post_compaction, "router", {:repair_required, 0})

    assert repair_refused_done[:guidance_reason] == "unrecorded_proactive_handoff"

    {:assistant, "", [repair_refused_send]} =
      ProactiveHandoffGuard.guard(
        direct_home_send,
        post_compaction,
        "router",
        {:repair_required, 0}
      )

    assert repair_refused_send[:guidance_reason] == "unrecorded_proactive_handoff"

    # A batch that calls proactive.act(notify) alongside send passes unchanged.
    with_act =
      {:assistant, "",
       [
         %{
           id: "a1",
           name: "call",
           args: %{"tool" => "proactive.act", "params" => %{"action" => "notify", "key" => "k12"}}
         },
         %{
           id: "s3",
           name: "call",
           args: %{
             "tool" => "im_api.internal.send_message",
             "params" => %{"connect_id" => "internal", "conversation_id" => "home-1"}
           }
         }
       ]}

    assert ^with_act = ProactiveHandoffGuard.guard(with_act, post_compaction, "router")
  end

  test "open-web discovery blocks notify and outbound sends even after 2 refusals until non-empty web.read_pages succeeds on exact candidate URL, while allowing quiet" do
    cand_url = "https://events.example.com/shanghai/fgo-fes-2027"
    cand_digest = Base.encode16(:crypto.hash(:sha256, cand_url), case: :lower)
    open_web_key = Jason.encode!(["internal:open_web", cand_digest])

    origin = %{
      "provider" => "internal",
      "source_actor_type" => "system",
      "conversation_id" => "home-1",
      "source_message_id" => "src_ow_1",
      "proactive_handoff" => true,
      "proactive_handoff_key" => open_web_key,
      "proactive_handoff_generation" => 1
    }

    # Simulate 3 prior refusals — open-web write-gate MUST NOT fail open.
    refusals = [
      %{id: 2, role: "tool", tool_call_id: "r1", guidance_reason: "unrecorded_proactive_handoff"},
      %{id: 3, role: "tool", tool_call_id: "r2", guidance_reason: "unrecorded_proactive_handoff"},
      %{id: 4, role: "tool", tool_call_id: "r3", guidance_reason: "unverified_open_web_discovery"}
    ]

    sess = session(origin, refusals)

    assert ProactiveHandoffGuard.activation_read_page_urls(sess) == []
    assert :none == ProactiveHandoffGuard.single_handoff_notify_target(sess, "router")

    notify_call =
      {:assistant, "",
       [
         %{
           id: "n1",
           name: "call",
           args: %{
             "tool" => "proactive.act",
             "params" => %{"action" => "notify", "key" => open_web_key}
           }
         }
       ]}

    {:assistant, "", [refused_notify]} =
      ProactiveHandoffGuard.guard(notify_call, sess, "router")

    assert refused_notify[:guidance_reason] == "unverified_open_web_discovery"

    single_turn_reply =
      {:assistant, "",
       [
         %{
           id: "e_reply",
           name: "end_turn",
           args: %{
             "outcome" => "done",
             "reply" => %{
               "tool" => "im_api.internal.send_message",
               "params" => %{"connect_id" => "internal", "conversation_id" => "home-1"}
             }
           }
         }
       ]}

    {:assistant, "", [refused_reply]} =
      ProactiveHandoffGuard.guard(single_turn_reply, sess, "router")

    assert refused_reply[:guidance_reason] == "unverified_open_web_discovery"

    # Quiet action + no_reply pass unobstructed even without web.read_pages.
    quiet_call =
      {:assistant, "",
       [
         %{
           id: "q1",
           name: "call",
           args: %{
             "tool" => "proactive.act",
             "params" => %{"action" => "quiet", "key" => open_web_key}
           }
         }
       ]}

    assert ^quiet_call = ProactiveHandoffGuard.guard(quiet_call, sess, "router")

    # Empty web.read_pages text (even with non-empty highlights) does NOT unlock notify.
    empty_read_msgs =
      refusals ++
        [
          %{
            id: 5,
            role: "assistant",
            tool_calls: [
              %{id: "wr_empty", name: "web.read_pages", args: %{"urls" => [cand_url]}}
            ]
          },
          %{
            id: 6,
            role: "tool",
            tool_call_id: "wr_empty",
            content:
              Jason.encode!(%{
                "count" => 1,
                "results" => [
                  %{"url" => cand_url, "text" => "   ", "highlights" => ["snippet only"]}
                ]
              })
          }
        ]

    empty_read_session = session(origin, empty_read_msgs)
    assert ProactiveHandoffGuard.activation_read_page_urls(empty_read_session) == []

    # Reading a different URL on the SAME host does NOT satisfy exact-URL verification.
    same_host_other_url = "https://events.example.com/shanghai/unrelated-page"

    same_host_msgs =
      empty_read_msgs ++
        [
          %{
            id: 7,
            role: "assistant",
            tool_calls: [
              %{id: "wr_other", name: "web.read_pages", args: %{"urls" => [same_host_other_url]}}
            ]
          },
          %{
            id: 8,
            role: "tool",
            tool_call_id: "wr_other",
            content:
              Jason.encode!(%{
                "count" => 1,
                "results" => [%{"url" => same_host_other_url, "text" => "Unrelated event page"}]
              })
          }
        ]

    same_host_session = session(origin, same_host_msgs)

    assert ProactiveHandoffGuard.activation_read_page_urls(same_host_session) == [
             same_host_other_url
           ]

    assert :none ==
             ProactiveHandoffGuard.single_handoff_notify_target(same_host_session, "router")

    {:assistant, "", [refused_same_host]} =
      ProactiveHandoffGuard.guard(notify_call, same_host_session, "router")

    assert refused_same_host[:guidance_reason] == "unverified_open_web_discovery"

    # Non-empty web.read_pages on the exact candidate URL unlocks notify.
    verified_msgs =
      same_host_msgs ++
        [
          %{
            id: 9,
            role: "assistant",
            tool_calls: [
              %{
                id: "wr_ok",
                name: "call",
                args: %{"tool" => "web.read_pages", "params" => %{"urls" => [cand_url]}}
              }
            ]
          },
          %{
            id: 10,
            role: "tool",
            tool_call_id: "wr_ok",
            content:
              Jason.encode!(%{
                "count" => 1,
                "results" => [%{"url" => cand_url, "text" => "上海静安大悦城北座3F 免费预约"}]
              })
          }
        ]

    verified_session = session(origin, verified_msgs)
    assert cand_url in ProactiveHandoffGuard.activation_read_page_urls(verified_session)
    assert ^notify_call = ProactiveHandoffGuard.guard(notify_call, verified_session, "router")
  end
end
