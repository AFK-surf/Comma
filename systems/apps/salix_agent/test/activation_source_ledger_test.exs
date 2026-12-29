defmodule SalixAgent.ActivationSourceLedgerTest do
  @moduledoc """
  The activation source ledger under full batch: each request of an entry
  gets its own outcome, and no ACK path or tool identity falls back to
  another person.
  """
  use SystemsClock.Case, async: true

  alias SalixAgent.{InternalSession, ProviderReplyObligation, ToolCallProvenance}
  alias SalixAgent.InternalSession.State

  defp origin(provider, source, context, actor \\ "provider_user") do
    %{
      "provider" => provider,
      "source_actor_type" => actor,
      "source_message_id" => source,
      "provider_context" => context
    }
  end

  defp delivery(id, source, origin) do
    %{
      "type" => "delivery",
      "from_queue" => true,
      "message_id" => id,
      "role" => "user",
      "source_message_id" => source,
      "content" => source,
      "trusted_origin" => origin
    }
  end

  defp round(id, call),
    do: %{
      "type" => "assistant",
      "message_id" => id,
      "content" => "",
      "tool_calls" => [%{"id" => call, "name" => "call", "args" => %{}}]
    }

  defp session(events, fields \\ %{}) do
    %State{agent_id: "agent", session_id: "session", next_message_id: 1}
    |> Map.merge(fields)
    |> InternalSession.open()
    |> InternalSession.apply_events(events)
  end

  defp waiting(session),
    do: session |> ProviderReplyObligation.pending() |> Enum.map(& &1["source_message_ids"])

  defp group(source, user),
    do:
      origin("feishu", source, %{
        "connect_id" => "c",
        "chat_id" => "oc_group",
        "chat_type" => "group",
        "message_id" => source,
        "user_id" => user
      })

  test "a silence that names one request of a shared entry declines only that request" do
    ledger =
      session([delivery(1, "a1", group("a1", "ua")), delivery(2, "b1", group("b1", "ub"))])

    assert waiting(ledger) == [["a1", "b1"]]
    [%{"key" => key}] = ProviderReplyObligation.pending(ledger)

    declined =
      InternalSession.apply_events(ledger, [
        %{
          "type" => "provider_reply_obligation_resolved",
          "obligation_key" => key,
          "outcome" => "declined",
          "source_message_ids" => ["a1"]
        }
      ])

    # B still waits, and B's own message speaks for the entry now.
    assert waiting(declined) == [["b1"]]
    [entry] = ProviderReplyObligation.pending(declined)
    assert entry["trusted_origin"]["source_message_id"] == "b1"
    assert Enum.all?(entry["targets"], &(&1["source"] == "b1"))
  end

  test "a reply whose round compaction removed keeps its entry open" do
    ledger = session([delivery(1, "a1", group("a1", "ua"))], %{compacted_through: 1})

    after_reply =
      InternalSession.apply_events(ledger, [
        %{
          "type" => "provider_reply_obligation_resolved",
          "egress" =>
            SalixAgent.InternalSession.provider_egress_event(
              nil,
              "im_api.feishu.reply_text",
              %{"connect_id" => "c", "message_id" => "a1"},
              nil,
              nil
            )["egress"],
          "tool_call_id" => "compacted-round-call",
          "outcome" => "answered"
        }
      ])

    assert waiting(after_reply) == [["a1"]]
  end

  test "a Task for one request moves the entry's origin to the request still open" do
    ledger =
      session([delivery(1, "a1", group("a1", "ua")), delivery(2, "b1", group("b1", "ub"))])

    handed =
      InternalSession.apply_events(ledger, [
        %{
          "type" => "provider_reply_obligation_resolved",
          "handed_off" => true,
          "source_message_id" => "b1",
          "outcome" => "handed_off"
        }
      ])

    [entry] = ProviderReplyObligation.pending(handed)
    assert entry["source_message_ids"] == ["a1"]
    assert entry["trusted_origin"]["source_message_id"] == "a1"
  end

  test "a top-level Slack post reaching several waiting messages of a channel answers none of them" do
    slack = fn source ->
      origin("slack", source, %{"connect_id" => "c", "channel_id" => "C1", "message_ts" => source})
    end

    ledger =
      session([
        delivery(1, "1.0", slack.("1.0")),
        delivery(2, "2.0", slack.("2.0")),
        round(3, "post")
      ])

    post = fn params ->
      InternalSession.apply_events(ledger, [
        %{
          "type" => "provider_reply_obligation_resolved",
          "egress" =>
            SalixAgent.InternalSession.provider_egress_event(
              nil,
              "im_api.slack.post_message",
              params,
              nil,
              nil
            )["egress"],
          "tool_call_id" => "post",
          "outcome" => "answered"
        }
      ])
    end

    assert post.(%{"connect_id" => "c", "channel" => "C1"}) |> waiting() |> Enum.sort() ==
             [["1.0"], ["2.0"]]

    # Another workspace's connection to a channel of the same id reaches nobody here.
    assert post.(%{"connect_id" => "other", "channel" => "C1", "thread_ts" => "1.0"})
           |> waiting()
           |> Enum.sort() == [["1.0"], ["2.0"]]

    assert post.(%{"connect_id" => "c", "channel" => "C1", "thread_ts" => "1.0"}) |> waiting() ==
             [["2.0"]]
  end

  test "input of a place after its stopped activation settled joins the entry opened during the notice" do
    telegram = fn source ->
      origin("telegram", source, %{"connect_id" => "c", "chat_id" => "42", "message_id" => source})
    end

    ledger =
      session([delivery(2, "x", telegram.("x"))], %{
        next_message_id: 2,
        runtime_failure_reply: %{"assistant_id" => 1, "notices" => []}
      })

    settled =
      InternalSession.apply_events(ledger, [
        %{"type" => "ack", "session_id" => "session", "last_ack_message_id" => 1},
        delivery(3, "y", telegram.("y"))
      ])

    assert InternalSession.get(settled, :runtime_failure_reply) == nil
    assert waiting(settled) == [["x", "y"]]
  end

  test "an external runtime's turn resolves the requests it took before its ACK" do
    telegram = fn source ->
      origin("telegram", source, %{"connect_id" => "c", "chat_id" => "42", "message_id" => source})
    end

    ledger = session([delivery(1, "x", telegram.("x")), delivery(2, "y", telegram.("y"))])
    events = InternalSession.query(ledger, :external_ack_events, 1)

    acked =
      InternalSession.apply_events(
        ledger,
        events ++ [%{"type" => "ack", "session_id" => "session", "last_ack_message_id" => 1}]
      )

    assert InternalSession.last_ack_message_id(acked) == 1
    assert waiting(acked) == [["y"]]
  end

  test "an exhausted visible-reply repair with a person waiting is a stopped activation" do
    ledger =
      session([
        delivery(1, "a1", group("a1", "ua")),
        %{
          "type" => "visible_reply_repair",
          "status" => "exhausted",
          "attempts" => 2,
          "diagnostic_hwm" => 1
        }
      ])

    assert InternalSession.query(ledger, :guard_disposition_pending?) == true
  end

  test "a runtime notice owed after an exhausted repair goes out before the session parks" do
    # A no_wake message and a completed background call were queued before
    # the repair ran out: materializing them must not park the person's notice.
    exhausted =
      session([
        delivery(1, "a1", group("a1", "ua")),
        %{
          "type" => "visible_reply_repair",
          "status" => "exhausted",
          "attempts" => 2,
          "diagnostic_hwm" => 1
        },
        %{
          "type" => "queue_append",
          "queue_id" => 1,
          "kind" => "user_message",
          "wake" => false,
          "dedupe_key" => "context",
          "created_at" => 1,
          "payload" => %{
            "source_message_id" => "c1",
            "role" => "user",
            "content" => "context",
            "no_wake" => true,
            "trusted_origin" => group("c1", "uc")
          }
        },
        %{
          "type" => "queue_append",
          "queue_id" => 2,
          "kind" => "runtime_message",
          "wake" => true,
          "dedupe_key" => "notify-call",
          "created_at" => 2,
          "payload" => %{
            "runtime_message_id" => "notify-call",
            "type" => "tool_call_completed",
            "tool_call_id" => "call",
            "summary" => "done"
          }
        }
      ])

    assert InternalSession.query(exhausted, :guard_disposition_pending?) == true

    {events, _hwm, outcome} =
      InternalSession.query(exhausted, :materialization_plan, {[], :until_wake})

    # The batch runs: its commit sends the notice instead of a model round.
    assert outcome == :run
    assert events != []
  end

  test "a runtime notice owed after an exhausted repair is stable work with nothing queued to wake" do
    # Only a no_wake message was queued before the repair ran out: nothing
    # wakes the session, yet the owed notice keeps it from parking.
    exhausted =
      session([
        delivery(1, "a1", group("a1", "ua")),
        %{
          "type" => "visible_reply_repair",
          "status" => "exhausted",
          "attempts" => 2,
          "diagnostic_hwm" => 1
        },
        %{
          "type" => "queue_append",
          "queue_id" => 1,
          "kind" => "user_message",
          "wake" => false,
          "dedupe_key" => "context",
          "created_at" => 1,
          "payload" => %{
            "source_message_id" => "c1",
            "role" => "user",
            "content" => "context",
            "no_wake" => true,
            "trusted_origin" => group("c1", "uc")
          }
        }
      ])

    assert InternalSession.query(exhausted, :guard_disposition_pending?) == true
    assert InternalSession.query(exhausted, :has_unprocessed_stable_work?) == true
    assert InternalSession.query(exhausted, :activation_next, nil) == :run
  end

  defmodule EgressSeam do
    @moduledoc false
    # The provider seam of `ImRouter.server_send/3`: it confirms an internal send.
    def call_api(_agent_id, "internal", "internal.send_message", _args),
      do: {:ok, %{"sent" => true, "inserted" => true, "message_id" => "msg-sent"}}
  end

  defp seam_send(ctx) do
    previous = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, EgressSeam)

    try do
      SalixAgent.Tools.ImRouter.server_send(
        Map.merge(%{agent_id: "agent", session_id: "session", acting: :none}, ctx),
        %{"conversation_id" => "conv-1", "content" => "answer"},
        %{}
      )
    after
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :im_provider_mod, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
    end
  end

  defp comma_person do
    origin("internal", "c1", %{}, "user")
    |> Map.merge(%{
      "conversation_kind" => "user_chat",
      "conversation_id" => "conv-1",
      "message_id" => "msg-1",
      "participant_id" => "part-1",
      "agent_group_id" => "group-1"
    })
  end

  test "a send nested in script.run records the outer call and its round" do
    # A `script.run` host call has a synthetic id the transcript never holds.
    {_content, [egress]} =
      seam_send(%{
        tool_call_id: "script-host:1",
        transcript_call_id: "script-call",
        assistant_message_id: 2
      })

    assert egress["tool_call_id"] == "script-call"
    assert egress["round"] == 2
  end

  test "a nested send leaves open the input that arrived after its round" do
    {_content, [egress]} =
      seam_send(%{
        tool_call_id: "script-host:1",
        transcript_call_id: "script-call",
        assistant_message_id: 2
      })

    ledger =
      session([
        delivery(1, "c1", comma_person()),
        round(2, "script-call"),
        delivery(3, "c2", Map.merge(comma_person(), %{"source_message_id" => "c2"}))
      ])

    assert waiting(InternalSession.apply_events(ledger, [egress])) == [["c2"]]
  end

  test "a nested send still closes its entry after compaction removed its round" do
    {_content, [egress]} =
      seam_send(%{
        tool_call_id: "script-host:1",
        transcript_call_id: "script-call",
        assistant_message_id: 2
      })

    compacted =
      session([
        delivery(1, "c1", comma_person()),
        round(2, "script-call"),
        %{"type" => "compaction", "summary" => "earlier", "compacted_through" => 2}
      ])

    assert waiting(compacted) == [["c1"]]
    assert waiting(InternalSession.apply_events(compacted, [egress])) == []
  end

  test "a visible-reply scope binds to the Comma person among other people" do
    comma =
      origin(
        "internal",
        "c1",
        %{},
        "user"
      )
      |> Map.merge(%{
        "conversation_kind" => "user_chat",
        "conversation_id" => "conv-1",
        "message_id" => "msg-1",
        "participant_id" => "part-1",
        "agent_group_id" => "group-1"
      })

    ledger = session([delivery(1, "c1", comma), delivery(2, "a1", group("a1", "ua"))])

    assert {:ok, %{"conversation_id" => "conv-1", "source_message_ids" => ["c1"]}} =
             InternalSession.query(ledger, :derive_visible_reply_scope, ["c1"])
  end

  test "a delivered runtime notice closes its entry even after compaction" do
    telegram =
      origin("telegram", "x", %{"connect_id" => "c", "chat_id" => "42", "message_id" => "x"})

    ledger = session([delivery(1, "x", telegram)], %{compacted_through: 1})
    [%{"key" => key}] = ProviderReplyObligation.pending(ledger)
    notice = "runtime-failure-reply:session:2:0"

    noticed =
      ledger
      |> InternalSession.export()
      |> Map.put(:runtime_failure_reply, %{
        "assistant_id" => 2,
        "notices" => [%{"key" => key, "tool_call_id" => notice}]
      })
      |> InternalSession.open()
      |> InternalSession.apply_events([
        %{
          "type" => "provider_reply_obligation_resolved",
          "egress" =>
            SalixAgent.InternalSession.provider_egress_event(
              nil,
              "im_api.telegram.send_message",
              %{"connect_id" => "c", "chat_id" => "42"},
              nil,
              nil
            )["egress"],
          "tool_call_id" => notice,
          "outcome" => "answered"
        }
      ])

    assert waiting(noticed) == []
  end

  test "another person's context-only history leaves the Comma person's scope" do
    comma =
      origin("internal", "c1", %{}, "user")
      |> Map.merge(%{
        "conversation_kind" => "user_chat",
        "conversation_id" => "conv-1",
        "message_id" => "msg-1",
        "participant_id" => "part-1",
        "agent_group_id" => "group-1"
      })

    history =
      "h1"
      |> delivery("h1", group("h1", "ub"))
      |> Map.put("message_id", 2)
      |> Map.put("no_wake", true)

    ledger = session([delivery(1, "c1", comma), history, delivery(3, "a1", group("a1", "ua"))])

    assert {:ok, %{"source_message_ids" => ["c1"]}} =
             InternalSession.query(ledger, :derive_visible_reply_scope, ["c1"])
  end

  test "a person-bound tool bound to nobody returns the guidance instead of crashing" do
    ctx = %{agent_id: "agent", acting: :unnamed}

    for call <- [
          fn -> SalixAgent.Tools.Calendar.issue_feed_link(%{}, ctx) end,
          fn -> SalixAgent.Tools.Calendar.create_event(%{"title" => "t"}, ctx) end
        ] do
      assert_raise RuntimeError, ~r/Several people wait/, call
    end
  end

  defmodule PromptingTelegram do
    def capabilities(_ctx), do: %{"question" => true, "permission" => true, "location" => true}
  end

  test "disclosure judges a call as the person it acts for, not the round's last person" do
    previous = SystemsRuntime.get_env(:salix_agent, :telegram_interaction_mod)
    SystemsRuntime.put_env(:salix_agent, :telegram_interaction_mod, PromptingTelegram)

    on_exit(fn ->
      if is_nil(previous),
        do: SystemsRuntime.delete_env(:salix_agent, :telegram_interaction_mod),
        else: SystemsRuntime.put_env(:salix_agent, :telegram_interaction_mod, previous)
    end)

    telegram =
      origin("telegram", "t1", %{"connect_id" => "c", "chat_id" => "42", "message_id" => "t1"})

    slack =
      origin("slack", "s1", %{"connect_id" => "c", "channel_id" => "C1", "message_ts" => "1.0"})

    # The round's last person is the Telegram one; the call names the Slack one.
    ctx = %{
      session_id: "session",
      llm_tool_envelope: false,
      tool_disclosure: %{"tools" => [%{"name" => "permission.request", "callable" => true}]},
      acting: :unnamed,
      trusted_origins: [slack, telegram],
      source_message_ids: ["s1", "t1"]
    }

    call = %{
      id: "ask",
      name: "permission.request",
      args: %{"capability" => "camera", "description" => "scan"},
      acting_source_message_id: "s1"
    }

    [prepared] = SalixAgent.Tools.prepare_for_dispatch([call], ctx)
    assert prepared[:guidance_reason] == "not_callable"

    [allowed] =
      SalixAgent.Tools.prepare_for_dispatch([%{call | acting_source_message_id: "t1"}], ctx)

    refute allowed[:guidance_reason]
  end

  describe "the person a call acts for" do
    defp people_context do
      a = group("a1", "ua")
      b = group("b1", "ub")

      bot =
        origin("feishu", "bot1", %{"connect_id" => "c", "chat_id" => "oc_bot"}, "provider_system")

      ledger = session([delivery(1, "a1", a), delivery(2, "b1", b)])

      %{
        acting: :unnamed,
        trusted_origins: [a, b, bot],
        source_message_ids: ["a1", "b1", "bot1"],
        pending_reply_targets: ProviderReplyObligation.pending(ledger)
      }
    end

    test "a Feishu reply that quotes one person's message acts for that person" do
      call = %{
        name: "im_api.feishu.reply_text",
        args: %{"connect_id" => "c", "message_id" => "a1", "text" => "hi"}
      }

      assert {:ok, ctx} = ToolCallProvenance.bind_person(call, people_context())

      assert {:person, %{"source_message_id" => "a1"} = a, "a1"} =
               SalixStore.ActingPerson.get(ctx)

      assert ctx.trusted_origins == [a]
    end

    test "a call bound to nobody carries no person, not the last one" do
      call = %{name: "web.search", args: %{"query" => "x"}}

      assert {:ok, ctx} = ToolCallProvenance.bind_person(call, people_context())
      assert SalixStore.ActingPerson.origin(ctx) == nil
      assert SalixStore.ActingPerson.unnamed?(ctx)
      assert Enum.map(ctx.trusted_origins, & &1["source_message_id"]) == ["bot1"]
      assert ctx.source_message_ids == ["bot1"]
      assert SalixAgent.PlatformCapabilities.capabilities(ctx) == %{}
    end

    test "the Router's own Task needs no person" do
      own_work_call = %{
        name: "im_api.internal.task.create",
        args: %{"own_work" => true, "title" => "t"}
      }

      assert {:ok, own_work_ctx} = ToolCallProvenance.bind_person(own_work_call, people_context())
      assert SalixStore.ActingPerson.get(own_work_ctx) == :none
      assert SalixAgent.Principal.creator(own_work_ctx) == nil

      assert {:error, "acting_source_required"} =
               ToolCallProvenance.bind_person(
                 %{name: "im_api.internal.task.create", args: %{"title" => "t"}},
                 people_context()
               )
    end

    test "the Router's own schedule needs no person and enforces own_work safety boundaries" do
      own_schedule = %{
        name: "schedule.create",
        args: %{
          "own_work" => true,
          "run_at" => "2026-12-28T10:10:00Z",
          "dedupe_key" => "checkback:C_1:T_1",
          "prompt" => "Re-check unanswered question"
        }
      }

      # Multi-person batch: own_work schedule clears people, binds :none, and drops reply_origin.
      multi_ctx = Map.put(people_context(), :reply_origin, %{"source_message_id" => "a1"})
      assert {:ok, own_ctx} = ToolCallProvenance.select(own_schedule, multi_ctx)
      assert SalixStore.ActingPerson.get(own_ctx) == :none
      assert SalixAgent.Principal.creator(own_ctx) == nil
      refute Map.has_key?(own_ctx, :reply_origin)

      # Single-person turn: own_work schedule also clears person identity instead of binding them.
      [person_a | _] = people_context().trusted_origins

      single_ctx = %{
        acting: {:person, person_a, "a1"},
        trusted_origins: [person_a],
        source_message_ids: ["a1"],
        reply_origin: person_a
      }

      assert {:ok, single_own_ctx} = ToolCallProvenance.select(own_schedule, single_ctx)
      assert SalixStore.ActingPerson.get(single_own_ctx) == :none
      assert SalixAgent.Principal.creator(single_own_ctx) == nil
      refute Map.has_key?(single_own_ctx, :reply_origin)

      # Conflict with explicit acting_source_message_id fails closed with actionable guidance.
      conflict_call = Map.put(own_schedule, :acting_source_message_id, "a1")

      assert {:error, "acting_source_conflict"} =
               ToolCallProvenance.select(conflict_call, people_context())

      conflict_guidance =
        ToolCallProvenance.acting_source_guidance(
          "acting_source_conflict",
          conflict_call,
          people_context()
        )

      assert conflict_guidance =~ "acting_source_conflict"
      refute conflict_guidance =~ "Several people wait"

      # Nested inside a person-bound script.run fails closed.
      {:ok, person_script} =
        ToolCallProvenance.bind_person(
          %{name: "script.run", args: %{}, acting_source_message_id: "a1"},
          people_context()
        )

      assert {:error, "acting_source_required"} =
               ToolCallProvenance.select(own_schedule, person_script)

      # Proactive handoff turn cannot bypass proactive.act via own_work schedule.
      proactive_ctx =
        Map.update!(people_context(), :trusted_origins, fn origins ->
          origins ++ [%{"proactive_handoff" => true, "source_actor_type" => "system"}]
        end)

      assert {:error, "proactive_handoff_not_delegation"} =
               ToolCallProvenance.select(own_schedule, proactive_ctx)
    end

    test "a tool that acts as a person returns the guidance when nobody is named" do
      for {name, args} <- [
            {"schedule.create", %{"prompt" => "p", "cron" => "0 9 * * *"}},
            {"loop.create", %{"name" => "l"}},
            {"oauth.list_credentials", %{}},
            {"device.list", %{}},
            {"calendar.create_event", %{"title" => "t"}},
            {"im_api.internal.apps.create", %{"name" => "app"}}
          ] do
        assert {:error, "acting_source_required"} =
                 ToolCallProvenance.bind_person(%{name: name, args: args}, people_context()),
               name
      end

      # Named, the same call runs as that person.
      assert {:ok, ctx} =
               ToolCallProvenance.bind_person(
                 %{name: "schedule.create", args: %{}, acting_source_message_id: "a1"},
                 people_context()
               )

      assert SalixStore.ActingPerson.source_message_id(ctx) == "a1"
    end

    test "a call nested in a bound call keeps its binding instead of inferring one" do
      # `script.run` bound to nobody: its host calls stay bound to nobody,
      # so a schedule it creates does not lose its person to a non-person source.
      {:ok, script} =
        ToolCallProvenance.bind_person(%{name: "script.run", args: %{}}, people_context())

      assert {:error, "acting_source_required"} =
               ToolCallProvenance.bind_person(%{name: "schedule.create", args: %{}}, script)

      # `script.run` named for A: a nested send to B's chat still acts for A.
      {:ok, script} =
        ToolCallProvenance.bind_person(
          %{name: "script.run", args: %{}, acting_source_message_id: "a1"},
          people_context()
        )

      send = %{
        name: "im_api.feishu.reply_text",
        args: %{"connect_id" => "c", "message_id" => "b1", "text" => "hi"}
      }

      assert {:ok, nested} = ToolCallProvenance.bind_person(send, script)
      assert SalixStore.ActingPerson.source_message_id(nested) == "a1"
    end

    test "acting_source rejections keep exact source_message_id matching and list valid candidates in guidance" do
      src1 = "groupconv:cnv1_task1:msg1_alpha:ptp1_r1"
      src2 = "groupconv:cnv1_task2:msg1_beta:ptp1_r2"

      o1 = %{
        "provider" => "internal",
        "conversation_kind" => "agent_task",
        "conversation_id" => "cnv1_task1",
        "agent_group_id" => "grp_1",
        "source_actor_type" => "user",
        "source_message_id" => src1
      }

      o2 = %{
        "provider" => "internal",
        "conversation_kind" => "agent_task",
        "conversation_id" => "cnv1_task2",
        "agent_group_id" => "grp_1",
        "source_actor_type" => "user",
        "source_message_id" => src2
      }

      ctx = %{
        acting: :unnamed,
        group_id: "grp_1",
        trusted_origins: [o1, o2],
        source_message_ids: [src1, src2]
      }

      # Bare message_id stays rejected so provenance matches the reply ledger and FollowupReplyGuard.
      bare_call = %{
        name: "im_api.internal.get_messages",
        args: %{},
        acting_source_message_id: "msg1_alpha"
      }

      assert {:error, "acting_source_unknown"} = ToolCallProvenance.bind_person(bare_call, ctx)

      assert {:error, "task_source_unknown"} =
               ToolCallProvenance.select(
                 %{
                   name: "im_api.internal.task.create",
                   args: %{"title" => "t", "source_message_id" => "msg1_beta"}
                 },
                 ctx
               )

      unknown_guidance =
        ToolCallProvenance.acting_source_guidance("acting_source_unknown", bare_call, ctx)

      assert unknown_guidance =~ "acting_source_unknown"
      assert unknown_guidance =~ "msg1_alpha"
      assert unknown_guidance =~ src1
      assert unknown_guidance =~ src2

      required_guidance =
        ToolCallProvenance.acting_source_guidance(
          "acting_source_required",
          %{name: "schedule.create", args: %{}},
          ctx
        )

      assert required_guidance =~ "acting_source_required"
      assert required_guidance =~ src1
      assert required_guidance =~ src2
      refute required_guidance =~ "own_work: true"

      task_required_guidance =
        ToolCallProvenance.acting_source_guidance(
          "acting_source_required",
          %{name: "im_api.internal.task.create", args: %{}},
          ctx
        )

      assert task_required_guidance =~ "acting_source_required"
      assert task_required_guidance =~ src1
      assert task_required_guidance =~ src2
      assert task_required_guidance =~ "own_work: true"

      # Do not suggest own_work when proactive_handoff would reject it.
      proactive_ctx =
        Map.update!(ctx, :trusted_origins, fn origins ->
          origins ++ [%{"proactive_handoff" => true, "source_actor_type" => "system"}]
        end)

      proactive_task_guidance =
        ToolCallProvenance.acting_source_guidance(
          "acting_source_required",
          %{name: "im_api.internal.task.create", args: %{}},
          proactive_ctx
        )

      refute proactive_task_guidance =~ "own_work: true"

      # When no person waits, unknown guidance does not claim several people wait.
      no_people_guidance =
        ToolCallProvenance.acting_source_guidance("acting_source_unknown", bare_call, %{
          trusted_origins: [],
          source_message_ids: []
        })

      assert no_people_guidance =~ "acting_source_unknown"
      refute no_people_guidance =~ "Several people wait"
    end
  end
end
