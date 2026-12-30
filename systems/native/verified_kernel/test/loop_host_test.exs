defmodule SalixVerifiedKernel.LoopHostTest do
  # The loop's host data: the kernel builds tool-batch events, records, reply
  # scopes and call operations, so a host answers each loop effect with one
  # query and its own I/O facts.
  use ExUnit.Case, async: true
  alias SalixVerifiedKernel.{AgentLoop, Session}

  @origin %{
    "provider" => "internal",
    "source_actor_type" => "user",
    "conversation_kind" => "user_chat",
    "conversation_id" => "alice",
    "source_message_id" => "m1"
  }

  # One Comma user's delivered message: it opens their ledger entry.
  defp session(patch \\ %{}) do
    Session.new("agent", "ses1_0000000000000000001")
    |> Session.export()
    |> Map.merge(%{status: :active})
    |> Session.open()
    |> Session.apply_batch([
      %{
        "type" => "delivery",
        "from_queue" => true,
        "message_id" => 1,
        "role" => "user",
        "content" => "hi",
        "source_message_id" => "m1",
        "trusted_origin" => @origin
      }
    ])
    |> Session.export()
    |> Map.merge(patch)
    |> Session.open()
  end

  defp comma_send do
    %{
      id: "c1",
      name: "im_api.internal.send_message",
      status: "completed",
      content: "ok",
      input: ~s({"connect_id":"internal","conversation_id":"alice","content":"x"})
    }
  end

  describe "tool_batch_events" do
    test "results take consecutive ids from the next message id" do
      results = [
        %{id: "c1", name: "fs.list", status: "completed", content: "a", output: "a"},
        %{
          id: "c2",
          name: "fs.read",
          status: "error",
          content: "b",
          started_at: 1_790_000_000_000,
          duration_ms: 5
        }
      ]

      assert {:ok, events, 3} =
               Session.query(session(), :tool_batch_events, {%{}, results, %{turn_id: "turn-1"}})

      [first, second | _] = Enum.filter(events, &(&1["type"] == "tool_result"))
      assert {first["message_id"], second["message_id"]} == {2, 3}
      assert first["error"] == false and first["output"] == nil and first["turn_id"] == "turn-1"

      assert second["execution_timing"]["completed_at_ms"] == 1_790_000_000_005
      assert second["completed_at"] == 1_790_000_000_005
    end

    test "a side-effect event that retires input fails the batch" do
      result = %{
        id: "c1",
        name: "x",
        status: "completed",
        content: "",
        events: [%{"type" => "queue_ack"}]
      }

      assert {:error, {:invalid_tool_side_effect_event, "queue_ack"}} =
               Session.query(session(), :tool_batch_events, {%{}, [result], %{}})
    end

    test "a send answers its place by the egress fact its provider seam recorded" do
      params = %{"connect_id" => "internal", "conversation_id" => "alice", "content" => "x"}

      egress =
        Session.query(
          session(),
          :provider_egress_event,
          {"ses1_0000000000000000001", "im_api.internal.send_message", params, nil, "c1"}
        )

      assert egress["egress"]["chat"] == "alice"
      assert egress["tool_call_id"] == "c1"
      # Content stays out of the fact.
      refute inspect(egress) =~ "\"x\""

      # The provider confirmed the send: its fact rides with the result and the
      # reducer closes the entry at that place.
      {:ok, events, _hwm} =
        Session.query(
          session(),
          :tool_batch_events,
          {%{}, [Map.put(comma_send(), :events, [egress])], %{}}
        )

      assert 0 ==
               session()
               |> Session.apply_batch(events)
               |> Session.query(:pending_obligation_count, nil)

      # A send result without its egress fact answers nobody.
      {:ok, bare, _hwm} = Session.query(session(), :tool_batch_events, {%{}, [comma_send()], %{}})
      refute Enum.any?(bare, &(&1["type"] == "provider_reply_obligation_resolved"))

      # An operation that sends nothing records no egress.
      assert nil ==
               Session.query(
                 session(),
                 :provider_egress_event,
                 {"ses1_0000000000000000001", "im_api.slack.list_channels", %{}, nil, "c2"}
               )
    end

    test "a Task creation adds a card candidate unless it has no card" do
      create = fn params ->
        %{
          id: "c1",
          name: "im_api.internal.task.create",
          status: "completed",
          content: ~s({"conversation_id":" task-1 "}),
          args: params
        }
      end

      {:ok, events, _hwm} =
        Session.query(session(), :tool_batch_events, {%{}, [create.(%{})], %{}})

      assert [%{"conversation_id" => "task-1", "limit" => 1000}] =
               Enum.filter(events, &(&1["type"] == "provider_card_obligation_added"))

      # TaskCard reports that a Slack bot or app source gets no card.
      no_card =
        ~s({"created":true,"conversation_id":"task-1","task_card":{"status":"not_applicable"}})

      {:ok, bot, _hwm} =
        Session.query(session(), :tool_batch_events, {
          %{},
          [%{create.(%{}) | content: no_card}],
          %{}
        })

      refute Enum.any?(bot, &(&1["type"] == "provider_card_obligation_added"))
    end
  end

  describe "loop_record" do
    defp spec(mode, calls, extra \\ %{}) do
      Map.merge(
        %{
          "mode" => mode,
          "content" => "",
          "calls" => calls,
          "provider_meta" => nil,
          "trace_meta" => %{"model" => "m", "usage" => %{"input_tokens" => 7}},
          "replaced_calls" => false,
          "vphase" => :clean
        },
        extra
      )
    end

    defp facts(extra \\ %{}),
      do:
        Map.merge(
          %{"role" => "router", "canonical_router" => true, "source_ids" => ["m1"]},
          extra
        )

    defp call(name, args), do: %{id: "c-#{name}", name: name, args: args}

    test "the assistant follows the activation's runtime messages" do
      leading = [%{"type" => "context", "content" => "note", "created_at" => 5}]
      calls = [call("call", %{"tool" => "fs.list", "params" => %{}})]

      %{"record" => record, "scope" => scope} =
        Session.query(
          session(),
          :loop_record,
          {spec("tools", calls), facts(%{"leading" => leading})}
        )

      assert record["base"] == 2 and record["aid"] == 3
      [runtime, assistant, activity] = record["intent"]
      assert runtime["message_id"] == 2 and runtime["created_at"] == 5 and runtime["no_wake"]
      assert assistant["message_id"] == 3 and assistant["input_tokens"] == 7
      assert assistant["record_input_through"] == 1
      assert activity["activity_status"] == "execution"
      assert scope["assistant_id"] == 3 and scope["eligible"] == true
      assert record["admission"] == nil and record["speculative"] == false
    end

    test "a batch of sends only is messaging" do
      send = %{"tool" => "im_api.internal.send_message", "params" => %{}}

      phase = fn calls ->
        %{"record" => %{"intent" => intent}} =
          Session.query(session(), :loop_record, {spec("tools", calls), facts()})

        List.last(intent)["activity_status"]
      end

      assert phase.([call("call", send)]) == "messaging"
      assert phase.([call("im_api.internal.send_message", %{})]) == "messaging"
      assert phase.([call(" im_api.internal.send_message ", %{})]) == "messaging"

      assert phase.([call("im_api.internal.send_message", %{}), call("fs.read", %{})]) ==
               "execution"

      assert phase.([call("reply", %{"text" => "retired"})]) == "execution"
    end

    test "a settled end_turn gets its output item in Jason key order" do
      items = [%{"type" => "function_call", "call_id" => "e1", "name" => "end_turn"}]

      %{"record" => record} =
        Session.query(session(), :loop_record, {
          spec("final", [], %{
            "provider_meta" => %{"responses_items" => items},
            "terminal_call" => %{id: "e1"},
            "terminal_result" => %{"status" => "settled", "outcome" => "done"}
          }),
          facts()
        })

      assert record["aid"] == 2

      assert [_, %{"type" => "function_call_output", "call_id" => "e1", "output" => output}] =
               record["assistant"]["provider_meta"]["responses_items"]

      assert output == ~s({"outcome":"done","status":"settled"})
    end

    test "replaced calls adopt the canonical calls and settle the dropped one" do
      items = [
        %{"type" => "function_call", "call_id" => "keep", "name" => "old", "arguments" => "{}"},
        %{"type" => "function_call_output", "call_id" => "keep", "output" => "stale"},
        %{"type" => "function_call", "call_id" => "drop", "name" => "gone", "arguments" => "{}"}
      ]

      calls = [
        %{id: "keep", name: "call", args: %{"tool" => "t", "params" => %{"b" => 1, "a" => 2}}},
        %{id: "new", name: "call", args: %{}}
      ]

      %{"record" => record} =
        Session.query(session(), :loop_record, {
          spec("tools", calls, %{
            "replaced_calls" => true,
            "provider_meta" => %{"responses_items" => items}
          }),
          facts()
        })

      assistant = Enum.find(record["intent"], &(&1["type"] == "assistant"))

      assert [kept, drop, dropped, added] = assistant["provider_meta"]["responses_items"]

      assert kept["name"] == "call" and
               kept["arguments"] == ~s({"params":{"a":2,"b":1},"tool":"t"})

      assert drop["call_id"] == "drop"
      assert dropped["output"] == ~s({"reason":"repair_required","status":"not_settled"})
      assert added["call_id"] == "new"
    end

    test "assistant model prefers request facts over stripped provider trace_meta in final and tools modes" do
      request_model = "accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast"
      provider_model = "deepseek-v4p1-flash-1214-ultrafast"

      trace_meta = %{
        "model" => provider_model,
        "usage" => %{"input_tokens" => 60_000, "output_tokens" => 120}
      }

      req_facts =
        facts(%{
          "model" => request_model,
          "profile_id" => "prf_fw",
          "protocol" => "anthropic"
        })

      %{"record" => final_record} =
        Session.query(
          session(),
          :loop_record,
          {spec("final", [], %{"trace_meta" => trace_meta}), req_facts}
        )

      assert final_record["assistant"]["model"] == request_model
      assert final_record["assistant"]["profile_id"] == "prf_fw"
      assert final_record["assistant"]["protocol"] == "anthropic"
      assert final_record["assistant"]["input_tokens"] == 60_000

      calls = [call("call", %{"tool" => "fs.list", "params" => %{}})]

      %{"record" => tools_record} =
        Session.query(
          session(),
          :loop_record,
          {spec("tools", calls, %{"trace_meta" => trace_meta}), req_facts}
        )

      tools_assistant = Enum.find(tools_record["intent"], &(&1["type"] == "assistant"))
      assert tools_assistant["model"] == request_model
      assert tools_assistant["profile_id"] == "prf_fw"
      assert tools_assistant["protocol"] == "anthropic"
      assert tools_assistant["input_tokens"] == 60_000
    end

    test "assistant model skips blank request facts and omits model when both sources are blank" do
      for missing_fact <- [nil, "", "   \t\n"] do
        %{"record" => record} =
          Session.query(
            session(),
            :loop_record,
            {
              spec("final", [], %{"trace_meta" => %{"model" => "fallback-model"}}),
              facts(%{"model" => missing_fact})
            }
          )

        assert record["assistant"]["model"] == "fallback-model"
      end

      for {fact_model, trace_model} <- [
            {nil, nil},
            {"", ""},
            {"   ", "  \n "}
          ] do
        %{"record" => record} =
          Session.query(
            session(),
            :loop_record,
            {
              spec("final", [], %{"trace_meta" => %{"model" => trace_model}}),
              facts(%{"model" => fact_model})
            }
          )

        refute Map.has_key?(record["assistant"], "model")
      end
    end
  end

  describe "call envelope" do
    test "decodes one operation and keeps the reply intent" do
      args = %{"tool" => " fs.read ", "params" => %{"path" => "a"}, "reply_mode" => "final"}

      assert {:ok, "fs.read", %{"path" => "a"}, %{"reply_mode" => "final"}} =
               AgentLoop.call_envelope(args)
    end

    test "accepts one repeated params wrapper and rejects a nested envelope" do
      wrapped = %{"params" => %{"tool" => "fs.read", "params" => %{}}}
      assert {:ok, "fs.read", %{}, %{}} = AgentLoop.call_envelope(wrapped)

      assert {:error, _reason, "call"} =
               AgentLoop.call_envelope(%{"tool" => "call", "params" => %{}})

      assert {:error, _reason, "fs.read"} = AgentLoop.call_envelope(%{"tool" => "fs.read"})
      assert {:error, _reason, ""} = AgentLoop.call_envelope("not a map")
    end
  end

  describe "call_envelopes" do
    test "a call becomes its target; a direct tool and a call of wait_for become guidance" do
      send = %{
        "tool" => "im_api.internal.send_message",
        "params" => %{"connect_id" => "internal", "conversation_id" => "alice", "content" => []}
      }

      calls = [
        %{id: "c1", name: "call", args: send},
        %{id: "c2", name: "fs.read", args: %{}},
        %{id: "c3", name: "call", args: %{"tool" => "wait_for", "params" => %{}}}
      ]

      [target, direct, wait] = Session.query(session(), :call_envelopes, {calls, true})

      assert target[:name] == "im_api.internal.send_message" and target[:args] == send["params"]
      assert direct[:name] == "call" and direct[:guidance_error] =~ "call envelope"
      assert direct[:guidance_reason] == "envelope_misuse" and direct[:guidance_tool] == "fs.read"

      assert wait[:guidance_tool] == "wait_for" and
               wait[:guidance_error] =~ "call wait_for directly"
    end
  end

  describe "get_runtime_message calls" do
    # The runtime shows its own messages as `get_runtime_message` calls. A model
    # that imitates one gets guidance that names wait_for and end_turn. It ran
    # no tool, so the answer neither opens reply repair nor uses an attempt.
    test "a direct or enveloped call becomes guidance that points to wait_for" do
      direct = %{id: "r1", name: "get_runtime_message", args: %{"runtime_message_id" => "x"}}

      enveloped = %{
        id: "r2",
        name: "call",
        args: %{"tool" => "get_runtime_message", "params" => %{}}
      }

      # A non-LLM runtime refuses every `call` envelope before it reads the target.
      for {envelope, calls} <- [{true, [direct, enveloped]}, {false, [direct]}] do
        for guided <- Session.query(session(), :call_envelopes, {calls, envelope}) do
          assert guided[:guidance_tool] == "get_runtime_message"
          assert guided[:guidance_reason] == "envelope_misuse"
          assert guided[:guidance_error] =~ "is not a tool"
          assert guided[:guidance_error] =~ "wait_for"
        end
      end
    end

    defp runtime_message_guidance do
      %{
        id: "r1",
        name: "get_runtime_message",
        status: "guidance",
        diagnostic_visibility: "model_only",
        guidance_reason: "envelope_misuse"
      }
    end

    defp misuse(name) do
      %{
        id: "m1",
        name: name,
        status: "guidance",
        diagnostic_visibility: "model_only",
        guidance_reason: "envelope_misuse"
      }
    end

    test "its guidance neither opens repair nor uses a repair attempt" do
      clean = session()
      repair = session(%{visible_reply_repair: %{"status" => "required", "attempts" => 1}})
      sent = %{id: "s1", name: "im_api.internal.send_message", status: "completed"}

      assert Session.query(clean, :tool_batch_checkpoint, [runtime_message_guidance()]) == :none

      assert Session.query(clean, :tool_batch_checkpoint, [
               runtime_message_guidance(),
               misuse("fs.read")
             ]) ==
               {:required, 0}

      assert Session.query(repair, :tool_batch_checkpoint, [runtime_message_guidance()]) ==
               {:required, 1}

      assert Session.query(repair, :tool_batch_checkpoint, [runtime_message_guidance(), sent]) ==
               :completed

      # Other call-shape guidance keeps the repair contract.
      assert Session.query(clean, :tool_batch_checkpoint, [misuse("fs.read")]) == {:required, 0}
      assert Session.query(repair, :tool_batch_checkpoint, [misuse("fs.read")]) == {:exhausted, 2}
    end

    test "read-only help guidance neither opens repair nor uses a repair attempt" do
      clean = session()
      repair = session(%{visible_reply_repair: %{"status" => "required", "attempts" => 1}})
      sent = %{id: "s1", name: "im_api.internal.send_message", status: "completed"}

      help_not_callable = %{
        id: "h1",
        name: "help",
        status: "guidance",
        diagnostic_visibility: "model_only",
        guidance_reason: "not_callable"
      }

      help_invalid = %{
        id: "h2",
        name: "help",
        status: "guidance",
        diagnostic_visibility: "model_only",
        guidance_reason: "invalid_params"
      }

      assert Session.query(clean, :tool_batch_checkpoint, [help_not_callable]) == :none
      assert Session.query(clean, :tool_batch_checkpoint, [help_invalid]) == :none

      assert Session.query(clean, :tool_batch_checkpoint, [help_not_callable, misuse("fs.read")]) ==
               {:required, 0}

      assert Session.query(repair, :tool_batch_checkpoint, [help_not_callable]) == {:required, 1}

      assert Session.query(repair, :tool_batch_checkpoint, [help_not_callable, sent]) ==
               :completed
    end
  end

  describe "conversation header" do
    test "an internal origin that asks for it shows its conversation in each request" do
      shown = Map.put(@origin, "show_conversation", true)
      [message] = Session.export(session()).messages
      state = session(%{status: :idle, messages: [%{message | trusted_origin: shown}]})

      config = %{
        "role" => "router",
        "canonical_router" => true,
        "nonce" => 1,
        "protocol" => :neutral
      }

      {:ok, messages, _facts} = Session.query(state, :round_request, config)
      assert Enum.count(messages, &(&1[:content] == "[conversation alice] hi")) == 1

      {:ok, plain, _facts} = Session.query(session(%{status: :idle}), :round_request, config)
      assert Enum.any?(plain, &(&1[:content] == "hi"))
    end
  end

  describe "round_request" do
    test "the request and the facts the model response carries" do
      config = %{
        "role" => "router",
        "canonical_router" => true,
        "nonce" => 9,
        "protocol" => :neutral
      }

      {:ok, messages, facts} = Session.query(session(%{status: :idle}), :round_request, config)

      assert Enum.any?(messages, &(&1[:content] == "hi"))
      assert facts["id_snapshot"] == 2 and facts["source_ids"] == ["m1"] and facts["nonce"] == 9
      assert facts["vphase"] == :clean and facts["guard"] == :clean

      assert facts["trace"] == %{
               "request_summary_sequence" => 0,
               "request_compacted_through" => 0,
               "request_input_through" => 1
             }
    end
  end

  describe "stateless reply obligation queries" do
    test "source_entry derives an obligation entry for a person origin and nil otherwise" do
      empty = Session.open(%{})

      slack_origin = %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "source_message_id" => "im_provider:slack:sl_1:C1:T1:1",
        "provider_context" => %{
          "connect_id" => "sl_1",
          "channel_id" => "C1",
          "thread_ts" => "T1"
        }
      }

      entry =
        Session.query(empty, :source_entry, {slack_origin, "im_provider:slack:sl_1:C1:T1:1"})

      assert is_map(entry)
      assert entry["provider"] == "slack"
      assert entry["channel"] == "C1"
      assert entry["thread_ts"] == "T1"
      assert entry["source_message_ids"] == ["im_provider:slack:sl_1:C1:T1:1"]

      bot_origin = Map.put(slack_origin, "source_actor_type", "provider_system")
      assert Session.query(empty, :source_entry, {bot_origin, "src_bot"}) == nil
      assert Session.query(empty, :source_entry, {nil, "src_nil"}) == nil
      assert Session.query(empty, :source_entry, {slack_origin, ""}) == nil
    end

    test "egress_answers? matches same thread and rejects another thread" do
      empty = Session.open(%{})

      slack_origin = %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "source_message_id" => "src_x",
        "provider_context" => %{
          "connect_id" => "sl_1",
          "channel_id" => "C1",
          "thread_ts" => "T1"
        }
      }

      entry = Session.query(empty, :source_entry, {slack_origin, "src_x"})

      same_thread_event =
        Session.query(
          empty,
          :provider_egress_event,
          {"ses1_1", "im_api.slack.reply_message",
           %{"connect_id" => "sl_1", "channel" => "C1", "thread_ts" => "T1", "text" => "ok"}, nil,
           "c1"}
        )

      other_thread_event =
        Session.query(
          empty,
          :provider_egress_event,
          {"ses1_1", "im_api.slack.reply_message",
           %{"connect_id" => "sl_1", "channel" => "C1", "thread_ts" => "T2", "text" => "ok"}, nil,
           "c2"}
        )

      assert Session.query(empty, :egress_answers?, {entry, same_thread_event["egress"]}) == true

      assert Session.query(empty, :egress_answers?, {entry, other_thread_event["egress"]}) ==
               false

      assert Session.query(empty, :egress_answers?, {nil, same_thread_event["egress"]}) == false
    end
  end
end
