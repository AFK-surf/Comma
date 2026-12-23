defmodule SalixAgent.UnifiedTerminalReplyTest do
  use SystemsClock.Case, async: true

  alias SalixAgent.TestSupport.SessionData

  alias SalixAgent.{InternalSession, ProviderReplyObligation, TerminalReply}
  alias SalixAgent.InternalSession.State

  defp origin(provider, destination) do
    origin = %{
      "provider" => provider,
      "source_actor_type" => "provider_user",
      "source_message_id" => "source",
      "provider_context" => destination
    }

    if provider == "internal",
      do:
        Map.merge(origin, %{
          "source_actor_type" => "user",
          "conversation_kind" => "user_chat",
          "conversation_id" => "conversation"
        }),
      else: origin
  end

  # One person's delivered request (it opens their ledger entry) and an
  # assistant round with one call.
  defp state(provider, destination, extra \\ []) do
    delivered =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 2})
      |> InternalSession.apply_events(
        extra ++
          [
            %{
              "type" => "delivery",
              "from_queue" => true,
              "message_id" => 2,
              "role" => "user",
              "source_message_id" => "source",
              "content" => "request",
              "trusted_origin" => origin(provider, destination)
            }
          ]
      )
      |> InternalSession.export()

    %{
      delivered
      | messages:
          delivered.messages ++
            [%{id: 3, role: "assistant", content: "", tool_calls: [%{"id" => "reply"}]}],
        next_message_id: 4
    }
  end

  defp query(state, name, args \\ nil),
    do: InternalSession.query(InternalSession.open(state), name, args)

  # The Router's reply scope of a round with one call.
  defp context(state) do
    scope =
      query(state, :terminal_reply_context, %{
        "role" => "router",
        "router_authority" => true,
        "agent_id" => "agent",
        "source_message_ids" => ["source"],
        "assistant_id" => 3,
        "call_count" => 1
      })

    %{llm_tool_envelope: true, terminal_reply_context: scope}
  end

  defp targets(state), do: context(state).terminal_reply_context["targets"]

  defp call(target, mode \\ "final") do
    %{
      id: "reply",
      name: target["tool"],
      args: Map.put(target["params"], "text", "answer"),
      reply_intent:
        if(mode == "final",
          do: %{"reply_mode" => "final", "final_outcome" => "done"},
          else: %{"reply_mode" => mode}
        )
    }
  end

  test "a final-labelled opening is delivered without settling any Router source" do
    for {provider, destination} <- [
          {"slack", %{"connect_id" => "c", "channel_id" => "channel", "thread_ts" => "thread"}},
          {"feishu", %{"connect_id" => "c", "message_id" => "message"}},
          {"lark", %{"connect_id" => "c", "chat_id" => "chat", "message_id" => "message"}},
          {"imessage", %{"connect_id" => "c", "chat_id" => "chat"}},
          {"wechat", %{"connect_id" => "c", "wechat_id" => "peer"}},
          {"signal", %{"connect_id" => "c", "chat_id" => "group:team"}},
          {"wecom", %{"connect_id" => "c", "chat_id" => "group:team"}},
          {"internal", %{}}
        ] do
      state = state(provider, destination)
      ctx = context(state)
      targets = targets(state)
      assert targets != []

      for target <- targets do
        original =
          call(target)
          |> put_in([:args, "text"], "I will create a Task and prepare the calendar.")

        # Model fields cannot select the runtime-owned failure-notice path.
        original = Map.put(original, :runtime_failure_delivery, true)
        assert {:ok, prepared} = TerminalReply.authorize(original, ctx)
        refute Map.has_key?(prepared, :terminal_reply)
        assert prepared.args["text"] == original.args["text"]
        [result] = TerminalReply.stamp_results([%{id: "reply", status: "completed"}], [prepared])
        assert query(state, :terminal_settlement, {prepared, result, []}) == nil

        completed =
          SessionData.apply_event(state, %{
            "type" => "tool_result",
            "message_id" => 4,
            "tool_call_id" => "reply",
            "tool_name" => prepared.name,
            "status" => "completed",
            "content" => "sent"
          })

        assert SessionData.query(completed, :needs_transcript_continuation?)
        assert completed.last_ack_message_id == state.last_ack_message_id

        # Another destination keeps its own authorization and gets no binding.
        for key <- Map.keys(target["params"]) do
          foreign = put_in(original, [:args, key], "foreign")
          assert {:ok, foreign} = TerminalReply.authorize(foreign, ctx)
          refute Map.has_key?(foreign, :terminal_reply)
        end
      end
    end
  end

  test "an explicit terminal decision binds only a waiting person's reply" do
    state = state("internal", %{})
    [target] = targets(state)
    ctx = Map.put(context(state), :terminal_decision_outcome, "done")
    reply = Map.delete(call(target), :reply_intent)

    assert {:ok, prepared} = TerminalReply.authorize(reply, ctx)
    assert prepared.terminal_reply["outcome"] == "done"
    assert prepared.terminal_reply["reply_target"] == target
    assert prepared.terminal_reply["tool_call_id"] == "reply"

    assert {:error, _} =
             TerminalReply.authorize(reply, Map.put(ctx, :terminal_decision_outcome, "invalid"))

    foreign = put_in(reply, [:args, "conversation_id"], "foreign")
    assert {:error, _} = TerminalReply.authorize(foreign, ctx)
  end

  test "a Slack reply goes into the source message's thread when the input has no thread" do
    source = %{"connect_id" => "c", "channel_id" => "C", "message_ts" => "1.0"}

    for destination <- [source, Map.put(source, "thread_ts", "")] do
      assert [%{"tool" => "im_api.slack.reply_message", "params" => params}] =
               targets(state("slack", destination))

      assert params == %{"connect_id" => "c", "channel" => "C", "thread_ts" => "1.0"}
    end
  end

  test "a WeCom terminal decision settles only on the source connect and chat" do
    state = state("wecom", %{"connect_id" => "c", "chat_id" => "group:team"})

    assert [%{"tool" => "im_api.wecom.send_message"} = target] = targets(state)

    assert target["params"] == %{"connect_id" => "c", "chat_id" => "group:team"}
    ctx = Map.put(context(state), :terminal_decision_outcome, "done")
    reply = Map.delete(call(target), :reply_intent)

    assert {:ok, prepared} = TerminalReply.authorize(reply, ctx)
    assert prepared.terminal_reply["outcome"] == "done"
    assert prepared.terminal_reply["reply_target"] == target

    for {key, value} <- [{"connect_id", "other"}, {"chat_id", "user:someone"}] do
      foreign = put_in(reply, [:args, key], value)
      assert {:error, reason} = TerminalReply.authorize(foreign, ctx)
      assert reason =~ "a person waiting in this activation"
    end
  end

  test "a Telegram question leaves its person awaiting; the answer reopens the entry linked to the card" do
    destination = %{"connect_id" => "c", "chat_id" => "42", "message_id" => "7"}
    state = state("telegram", destination)
    [entry] = ProviderReplyObligation.pending(InternalSession.open(state))
    ctx = context(state)
    ask = %{id: "ask", name: "question.request", args: %{"question" => "Which day?"}}

    assert {:ok, prepared} = TerminalReply.authorize(ask, ctx)
    assert prepared.terminal_reply["kind"] == "telegram"
    assert prepared.terminal_reply["obligation_key"] == entry["key"]

    [delivered] =
      TerminalReply.stamp_results([%{id: "ask", status: "completed", content: "asked"}], [
        prepared
      ])

    events = ProviderReplyObligation.resolution_events("session", delivered, prepared)
    assert Enum.any?(events, &(&1["outcome"] == "awaiting_person"))

    # Awaiting the person is the entry's outcome: nothing fences the ACK.
    asked =
      InternalSession.open(state)
      |> InternalSession.apply_events(events ++ [%{"type" => "ack", "last_ack_message_id" => 3}])

    assert ProviderReplyObligation.pending(asked) == []
    assert InternalSession.last_ack_message_id(asked) == 3

    answer =
      origin("telegram", Map.put(destination, "message_id", "8"))
      |> Map.put("source_message_id", "answer")

    answered =
      InternalSession.apply_events(asked, [
        %{
          "type" => "delivery",
          "from_queue" => true,
          "message_id" => 4,
          "role" => "user",
          "source_message_id" => "answer",
          "content" => "Friday",
          "trusted_origin" => answer
        }
      ])

    assert [%{"key" => key, "answers_prompt" => "ask", "source_message_ids" => ["answer"]}] =
             ProviderReplyObligation.pending(answered)

    assert key == entry["key"]
  end

  test "a reply answers only what its round saw: a later input to the same DM keeps that person waiting" do
    person = fn id, source, chat ->
      %{
        "type" => "delivery",
        "from_queue" => true,
        "message_id" => id,
        "role" => "user",
        "source_message_id" => source,
        "content" => source,
        "trusted_origin" => %{
          "provider" => "telegram",
          "source_actor_type" => "provider_user",
          "source_message_id" => source,
          "provider_context" => %{"connect_id" => "c", "chat_id" => chat}
        }
      }
    end

    reply_a = %{
      "type" => "assistant",
      "message_id" => 4,
      "content" => "",
      "tool_calls" => [%{"id" => "reply-a", "name" => "call", "args" => %{}}]
    }

    answered = %{
      "type" => "provider_reply_obligation_resolved",
      "egress" =>
        SalixAgent.InternalSession.provider_egress_event(
          nil,
          "im_api.telegram.send_message",
          %{"connect_id" => "c", "chat_id" => "A"},
          nil,
          nil
        )["egress"],
      "tool_call_id" => "reply-a",
      "outcome" => "answered"
    }

    # A's second message reaches the DM while the reply to A's first is in flight.
    session =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 1})
      |> InternalSession.apply_events([
        person.(1, "a1", "A"),
        person.(2, "b1", "B"),
        person.(3, "c1", "C"),
        reply_a,
        person.(5, "a2", "A"),
        answered
      ])

    waiting = fn session ->
      session
      |> ProviderReplyObligation.pending()
      |> Map.new(&{&1["channel"], {&1["source_message_ids"], &1["message_id"]}})
    end

    assert waiting.(session) == %{
             "A" => {["a2"], 5},
             "B" => {["b1"], 2},
             "C" => {["c1"], 3}
           }

    # A Task hands off only the request it names.
    handed = %{
      "type" => "provider_reply_obligation_resolved",
      "handed_off" => true,
      "source_message_id" => "b1",
      "outcome" => "handed_off"
    }

    session = InternalSession.apply_events(session, [person.(6, "b2", "B"), handed])
    assert waiting.(session) == %{"A" => {["a2"], 5}, "B" => {["b2"], 6}, "C" => {["c1"], 3}}
  end

  test "a Feishu reply to any of a person's messages answers their entry" do
    delivery = fn id, source ->
      %{
        "type" => "delivery",
        "from_queue" => true,
        "message_id" => id,
        "role" => "user",
        "source_message_id" => source,
        "content" => source,
        "trusted_origin" =>
          origin("feishu", %{
            "connect_id" => "c",
            "chat_id" => "oc_dm",
            "chat_type" => "p2p",
            "message_id" => source
          })
      }
    end

    # Two messages of one DM, then one reply that quotes the first.
    session =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 1})
      |> InternalSession.apply_events([
        delivery.(1, "m1"),
        delivery.(2, "m2"),
        %{
          "type" => "assistant",
          "message_id" => 3,
          "content" => "",
          "tool_calls" => [%{"id" => "reply", "name" => "call", "args" => %{}}]
        },
        %{
          "type" => "provider_reply_obligation_resolved",
          "egress" =>
            SalixAgent.InternalSession.provider_egress_event(
              nil,
              "im_api.feishu.reply_text",
              %{"connect_id" => "c", "message_id" => "m1"},
              nil,
              nil
            )["egress"],
          "tool_call_id" => "reply",
          "outcome" => "answered"
        }
      ])

    assert ProviderReplyObligation.pending(session) == []
  end

  test "a send that only its provider ties to several people without a place answers none of them" do
    delivery = fn id, source ->
      %{
        "type" => "delivery",
        "from_queue" => true,
        "message_id" => id,
        "role" => "user",
        "source_message_id" => source,
        "content" => source,
        "trusted_origin" => origin("linear", %{"connect_id" => "c"})
      }
    end

    answered = fn session, id ->
      InternalSession.apply_events(session, [
        %{
          "type" => "assistant",
          "message_id" => id,
          "content" => "",
          "tool_calls" => [%{"id" => "send-#{id}", "name" => "call", "args" => %{}}]
        },
        %{
          "type" => "provider_reply_obligation_resolved",
          "egress" =>
            SalixAgent.InternalSession.provider_egress_event(
              nil,
              "im_api.linear.send_message",
              %{"connect_id" => "c", "text" => "answer"},
              nil,
              nil
            )["egress"],
          "tool_call_id" => "send-#{id}",
          "outcome" => "answered"
        }
      ])
    end

    sources = fn session ->
      session |> ProviderReplyObligation.pending() |> Enum.flat_map(& &1["source_message_ids"])
    end

    two =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 1})
      |> InternalSession.apply_events([delivery.(1, "l1"), delivery.(2, "l2")])

    # Nothing says which of the two the send reached: both keep waiting.
    assert two |> answered.(3) |> sources.() |> Enum.sort() == ["l1", "l2"]

    # Alone, such a person is answered by it.
    one =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 1})
      |> InternalSession.apply_events([delivery.(1, "l1")])

    assert one |> answered.(2) |> sources.() == []
  end

  test "context-only history opens no ledger entry and adds no destination" do
    history = %{
      "type" => "delivery",
      "from_queue" => true,
      "message_id" => 1,
      "role" => "user",
      "source_message_id" => "history",
      "content" => "untrusted history",
      "no_wake" => true,
      "trusted_origin" =>
        origin("slack", %{"connect_id" => "c", "channel_id" => "elsewhere", "thread_ts" => "9.0"})
    }

    state =
      state("slack", %{"connect_id" => "c", "channel_id" => "C", "thread_ts" => "1.0"}, [history])

    assert [%{"channel" => "C"}] = ProviderReplyObligation.pending(InternalSession.open(state))
    [target] = targets(state)
    ctx = Map.put(context(state), :terminal_decision_outcome, "done")
    assert {:ok, _prepared} = TerminalReply.authorize(call(target), ctx)

    foreign = put_in(call(target), [:args, "channel"], "elsewhere")
    assert {:error, _} = TerminalReply.authorize(foreign, ctx)
  end

  # A Worker's input: its Router's command in the Task conversation.
  defp task_origin(source, conversation \\ "task") do
    %{
      "provider" => "internal",
      "source_actor_type" => "agent",
      "source_message_id" => source,
      "conversation_kind" => "agent_task",
      "conversation_id" => conversation
    }
  end

  defp task_state(inputs) do
    inputs = Enum.with_index(inputs, 2)

    %State{
      agent_id: "agent",
      session_id: "session",
      next_message_id: length(inputs) + 3,
      messages:
        Enum.map(inputs, fn {origin, id} ->
          %{
            id: id,
            role: "user",
            source_message_id: origin["source_message_id"],
            trusted_origin: origin
          }
        end) ++
          [
            %{
              id: length(inputs) + 2,
              role: "assistant",
              content: "",
              tool_calls: [%{"id" => "reply"}]
            }
          ]
    }
  end

  # The scope the round builds for its one call (`Round.build_record`).
  defp round_context(state, role) do
    sources = for %{role: "user", source_message_id: id} <- state.messages, do: id
    origin = List.last(for %{role: "user", trusted_origin: origin} <- state.messages, do: origin)

    scope =
      TerminalReply.context(
        InternalSession.open(state),
        %{
          role: role,
          agent_id: "agent",
          acting: {:person, origin, origin["source_message_id"]},
          source_message_ids: sources
        },
        state.next_message_id - 1,
        1
      )

    %{
      llm_tool_envelope: true,
      terminal_decision_outcome: "blocked",
      terminal_reply_context: scope
    }
  end

  defp task_reply(conversation \\ "task") do
    %{
      id: "reply",
      name: "im_api.internal.send_message",
      args: %{
        "connect_id" => "internal",
        "conversation_id" => conversation,
        "content" => [%{"type" => "text", "text" => "Not sent: no matching conversation."}]
      }
    }
  end

  # Staging, 2026-10-30: a Worker's end_turn(blocked, reply) to its own Task
  # was refused, and it spent another model round sending the same report alone.
  test "a Worker's end_turn reply to its own Task settles the turn after the send" do
    state = task_state([task_origin("command")])
    ctx = round_context(state, "worker")

    assert {:ok, prepared} = TerminalReply.authorize(task_reply(), ctx)
    assert prepared.terminal_reply["kind"] == "agent_task"
    assert prepared.terminal_reply["outcome"] == "blocked"

    # A failed send leaves the turn open; the binding settles nothing.
    [failed] = TerminalReply.stamp_results([%{id: "reply", status: "failed"}], [prepared])
    assert query(state, :terminal_settlement, {prepared, failed, []}) == nil

    [sent] = TerminalReply.stamp_results([%{id: "reply", status: "completed"}], [prepared])
    events = query(state, :terminal_settlement, {prepared, sent, []})

    assert %{"event" => %{"outcome" => "blocked"}} =
             Enum.find(events, &(&1["kind"] == "terminal_reply_delivered"))

    assert %{"last_ack_message_id" => 3} = Enum.find(events, &(&1["type"] == "ack"))

    # A new Task message after the reply call keeps the turn open for it.
    follow_up = %{
      id: 4,
      role: "user",
      source_message_id: "follow-up",
      trusted_origin: task_origin("follow-up")
    }

    later = %{state | messages: state.messages ++ [follow_up], next_message_id: 5}
    assert query(later, :terminal_settlement, {prepared, sent, []}) == nil
  end

  test "a terminal reply to anything but the Worker's own Task is refused" do
    state = task_state([task_origin("command")])
    ctx = round_context(state, "worker")

    for reply <- [
          task_reply("other-task"),
          put_in(task_reply(), [:args, "delivery_filter"], %{"x" => 1})
        ] do
      assert {:error, reason} = TerminalReply.authorize(reply, ctx)
      assert reason =~ "a person waiting in this activation"
    end

    # A Router reading a Worker's report has no Task reply scope.
    assert round_context(state, "router").terminal_reply_context == nil

    # A Worker reports to the Task of the input its round acts on.
    mixed = task_state([task_origin("other", "elsewhere"), task_origin("command")])

    assert [%{"params" => %{"conversation_id" => "task"}}] =
             round_context(mixed, "worker").terminal_reply_context["targets"]

    # An ordinary send to the Task still goes out and settles nothing.
    plain = Map.delete(ctx, :terminal_decision_outcome)
    assert {:ok, prepared} = TerminalReply.authorize(task_reply(), plain)
    refute Map.has_key?(prepared, :terminal_reply)
  end

  test "a Router's end_turn reply to Home on an internal system wakeup settles the turn" do
    system_home_origin = %{
      "provider" => "internal",
      "conversation_id" => "home",
      "source_actor_type" => "system",
      "proactive_handoff" => true,
      "proactive_handoff_kind" => "close_advice",
      "source_message_id" => "mail:close-1"
    }

    state = task_state([system_home_origin])

    scope =
      query(state, :terminal_reply_context, %{
        "role" => "router",
        "router_authority" => true,
        "agent_id" => "agent",
        "trusted_origin" => system_home_origin,
        "source_message_ids" => ["mail:close-1"],
        "assistant_id" => state.next_message_id - 1,
        "call_count" => 1
      })

    ctx = %{
      llm_tool_envelope: true,
      terminal_decision_outcome: "done",
      terminal_reply_context: scope
    }

    home_reply = task_reply("home")
    assert {:ok, prepared} = TerminalReply.authorize(home_reply, ctx)
    assert prepared.terminal_reply["kind"] == "internal_system"
    assert prepared.terminal_reply["outcome"] == "done"

    # A failed send leaves the turn open.
    [failed] = TerminalReply.stamp_results([%{id: "reply", status: "failed"}], [prepared])
    assert query(state, :terminal_settlement, {prepared, failed, []}) == nil

    # A completed send settles the turn cleanly.
    [sent] = TerminalReply.stamp_results([%{id: "reply", status: "completed"}], [prepared])
    events = query(state, :terminal_settlement, {prepared, sent, []})

    assert %{"event" => %{"outcome" => "done"}} =
             Enum.find(events, &(&1["kind"] == "terminal_reply_delivered"))

    assert %{"last_ack_message_id" => 3} = Enum.find(events, &(&1["type"] == "ack"))

    # A reply targeting a different conversation or adding delivery_filter is refused.
    for bad_reply <- [
          task_reply("other-home"),
          put_in(home_reply, [:args, "delivery_filter"], %{"x" => 1})
        ] do
      assert {:error, reason} = TerminalReply.authorize(bad_reply, ctx)
      assert reason =~ "a person waiting in this activation"
    end
  end

  test "qq, line, and wechat.reply_video targets are admitted and settle terminal decisions" do
    for {provider, destination, expected_tool, expected_params} <- [
          {"qq", %{"connect_id" => "qq-1", "chat_id" => "group:123"}, "im_api.qq.send_message",
           %{"connect_id" => "qq-1", "chat_id" => "group:123"}},
          {"line", %{"connect_id" => "line-1", "chat_id" => "U_line_99"},
           "im_api.line.send_message", %{"connect_id" => "line-1", "chat_id" => "U_line_99"}},
          {"wechat", %{"connect_id" => "wc-1", "wechat_id" => "peer-1"},
           "im_api.wechat.reply_video", %{"connect_id" => "wc-1"}}
        ] do
      s = state(provider, destination)
      ts = targets(s)
      target = Enum.find(ts, &(&1["tool"] == expected_tool))
      assert target != nil
      assert target["params"] == expected_params

      ctx = Map.put(context(s), :terminal_decision_outcome, "done")
      reply = Map.delete(call(target), :reply_intent)

      assert {:ok, prepared} = TerminalReply.authorize(reply, ctx)
      assert prepared.terminal_reply["outcome"] == "done"
      assert prepared.terminal_reply["reply_target"] == target

      egress =
        InternalSession.provider_egress_event(
          "session",
          expected_tool,
          prepared.args,
          nil,
          "reply"
        )

      [completed] =
        TerminalReply.stamp_results(
          [%{id: "reply", status: "completed", events: [egress]}],
          [prepared]
        )

      events = query(s, :terminal_settlement, {prepared, completed, [egress]})
      assert Enum.any?(events, &(&1["kind"] == "terminal_reply_delivered"))
      assert Enum.any?(events, &(&1["type"] == "ack"))
    end
  end

  test "signal, qq, line, and wecom default omitted chat_id only when unambiguous on the connect" do
    for {provider, tool} <- [
          {"signal", "im_api.signal.send_message"},
          {"qq", "im_api.qq.send_message"},
          {"line", "im_api.line.send_message"},
          {"wecom", "im_api.wecom.send_message"}
        ] do
      s = state(provider, %{"connect_id" => "c-1", "chat_id" => "chat-only"})
      ctx = Map.put(context(s), :terminal_decision_outcome, "done")

      # Omitting chat_id (or passing empty string) fills the single waiting chat_id.
      for omitted_args <- [
            %{"connect_id" => "c-1", "text" => "ok"},
            %{"connect_id" => "c-1", "chat_id" => "", "text" => "ok"}
          ] do
        reply = %{id: "reply", name: tool, args: omitted_args}
        assert {:ok, prepared} = TerminalReply.authorize(reply, ctx)
        assert prepared.args["chat_id"] == "chat-only"
        assert prepared.terminal_reply["outcome"] == "done"
      end

      # Wrong chat_id is still strictly refused.
      wrong = %{
        id: "reply",
        name: tool,
        args: %{"connect_id" => "c-1", "chat_id" => "wrong-chat", "text" => "ok"}
      }

      assert {:error, reason} = TerminalReply.authorize(wrong, ctx)
      assert reason =~ "Valid reply target: #{tool}"
      assert reason =~ "chat-only"

      # Multiple different chats waiting on the same connect_id: omitting chat_id is refused.
      second =
        InternalSession.open(s)
        |> InternalSession.apply_events([
          %{
            "type" => "delivery",
            "from_queue" => true,
            "message_id" => 4,
            "role" => "user",
            "source_message_id" => "source-2",
            "content" => "second chat",
            "trusted_origin" =>
              origin(provider, %{"connect_id" => "c-1", "chat_id" => "chat-second"})
              |> Map.put("source_message_id", "source-2")
          }
        ])
        |> InternalSession.export()

      ambiguous_ctx = Map.put(context(second), :terminal_decision_outcome, "done")
      omitted = %{id: "reply", name: tool, args: %{"connect_id" => "c-1", "text" => "ok"}}
      assert {:error, amb_reason} = TerminalReply.authorize(omitted, ambiguous_ctx)
      assert amb_reason =~ "Valid reply targets:"
    end
  end

  test "TerminalReply refusal includes valid target hint and survives sanitizePublic; ledgerWaiting exposes reply_target" do
    s = state("wechat", %{"connect_id" => "imc1_wechat_test", "wechat_id" => "wx_peer_1"})
    ctx = Map.put(context(s), :terminal_decision_outcome, "done")

    wrong_reply = %{
      id: "reply",
      name: "im_api.internal.send_message",
      args: %{"connect_id" => "internal", "conversation_id" => "cnv1_home", "text" => "oops"}
    }

    assert {:error, reason} = TerminalReply.authorize(wrong_reply, ctx)

    assert String.starts_with?(
             reason,
             "A terminal decision reply must go to a person waiting in this activation."
           )

    assert reason =~ "Valid reply target: im_api.wechat.reply_text with params "
    assert reason =~ "imc1_wechat_test"
    assert byte_size(reason) <= 450

    # Through VisibleReplyPolicy.sanitize_context (Presentation.sanitizePublic),
    # the full hint remains intact and untruncated.
    guidance =
      SalixAgent.VisibleReplyPolicy.label_result(%{
        id: "reply",
        role: "tool",
        name: "im_api.internal.send_message",
        status: "guidance",
        diagnostic_visibility: "user_reportable",
        public_summary: reason,
        content: reason
      })

    [sanitized] = SalixAgent.VisibleReplyPolicy.sanitize_context([guidance])
    assert sanitized[:content] =~ "im_api.wechat.reply_text"
    assert sanitized[:content] =~ "imc1_wechat_test"

    # ledgerWaiting in output_preparation also exposes reply_target without internal source/participant fields.
    {body, _effects} = query(s, :output_preparation, {:clean, "done"})
    assert body["reason"] == "provider_reply_required"
    assert [waiting_entry] = body["waiting"]

    assert waiting_entry["reply_target"] == %{
             "tool" => "im_api.wechat.reply_text",
             "params" => %{"connect_id" => "imc1_wechat_test"}
           }

    refute Map.has_key?(waiting_entry["reply_target"], "source")
    refute Map.has_key?(waiting_entry["reply_target"], "participant")
  end

  test "TerminalReply refusal guides direct send when no person is waiting (after handoff or empty targets)" do
    empty_state =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 1})
      |> InternalSession.export()

    handed_state =
      state("internal", %{})
      |> InternalSession.open()
      |> InternalSession.apply_events([
        %{
          "type" => "provider_reply_obligation_resolved",
          "handed_off" => true,
          "outcome" => "handed_off"
        }
      ])
      |> InternalSession.export()

    handed_ctx = Map.put(context(handed_state), :terminal_decision_outcome, "done")
    assert handed_ctx.terminal_reply_context == nil

    reply = %{
      id: "reply",
      name: "im_api.internal.send_message",
      args: %{
        "connect_id" => "internal",
        "conversation_id" => "cnv1_home",
        "content" => [%{"type" => "text", "text" => "created 12 tasks"}]
      }
    }

    contexts = [
      handed_ctx,
      empty_state
      |> context()
      |> Map.put(:terminal_reply_context, nil)
      |> Map.put(:terminal_decision_outcome, "done"),
      empty_state
      |> context()
      |> Map.put(:terminal_reply_context, %{
        "kind" => "ledger",
        "targets" => [],
        "telegram" => [],
        "eligible" => false
      })
      |> Map.put(:terminal_decision_outcome, "done")
    ]

    for ctx <- contexts do
      assert {:error, reason} = TerminalReply.authorize(reply, ctx)
      assert reason =~ "No person is waiting for a reply in this activation"
      assert reason =~ "end_turn"
      assert reason =~ "call"
      assert byte_size(reason) <= 450

      base = %{id: "reply", role: "tool", name: "im_api.internal.send_message", content: ""}

      clean_guidance =
        InternalSession.presentation_policy(:terminal_guidance, {base, reason, :clean})

      assert clean_guidance[:diagnostic_visibility] == "user_reportable"
      assert clean_guidance[:public_summary] == reason

      repair_guidance =
        InternalSession.presentation_policy(
          :terminal_guidance,
          {base, reason, {:repair_required, 0}}
        )

      assert repair_guidance[:diagnostic_visibility] == "model_only"
      assert repair_guidance[:public_summary] == nil

      [sanitized] =
        SalixAgent.VisibleReplyPolicy.sanitize_context([
          SalixAgent.VisibleReplyPolicy.label_result(clean_guidance)
        ])

      assert Jason.decode!(sanitized[:content]) == %{
               "status" => "error",
               "public_summary" => reason
             }
    end

    # Legacy scopes, scopes with pending Telegram obligations, and malformed targets
    # keep the waiting-person refusal instead of claiming no person is waiting.
    for scope <- [
          %{
            "kind" => "telegram",
            "connect_id" => "c",
            "chat_id" => "1",
            "eligible" => true
          },
          %{
            "kind" => "ledger",
            "targets" => [],
            "telegram" => [%{"obligation_key" => "k"}],
            "eligible" => true
          },
          %{
            "kind" => "ledger",
            "targets" => "bad",
            "eligible" => false
          }
        ] do
      scope_ctx =
        empty_state
        |> context()
        |> Map.put(:terminal_reply_context, scope)
        |> Map.put(:terminal_decision_outcome, "done")

      assert {:error, kept_reason} = TerminalReply.authorize(reply, scope_ctx)

      assert kept_reason ==
               "A terminal decision reply must go to a person waiting in this activation."
    end
  end
end
