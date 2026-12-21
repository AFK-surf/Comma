defmodule SalixAgent.VisibleReplyScopeTest do
  use SystemsClock.Case, async: true

  alias SalixAgent.InternalSession
  alias SalixAgent.InternalSession.State
  alias SalixAgent.TestSupport.SessionData
  alias SalixAgent.VisibleReplyScope

  @agent_id "agt1_0000000000000000001_0000000000000000002_0000000000000000003"
  @group_id "grp1_0000000000000000001_0000000000000000002"
  @conversation_id "cnv1_0000000000000000001"
  @participant_id "ptp1_0000000000000000001"
  @message_id "msg1_0000000000000000001"
  @source_id "groupconv:cnv1_0000000000000000001:msg1_0000000000000000001:ptp1_0000000000000000001"

  test "derives an exact scope only from trusted user_chat input" do
    assert {:ok, scope} =
             derive_scope(session([trusted_user_message()]), [@source_id])

    assert scope == %{
             "version" => 1,
             "provider" => "internal",
             "agent_group_id" => @group_id,
             "conversation_id" => @conversation_id,
             "conversation_kind" => "user_chat",
             "participant_id" => @participant_id,
             "source_actor_type" => "user",
             "source_message_ids" => [@source_id],
             "source_messages" => [
               %{"source_message_id" => @source_id, "message_id" => @message_id}
             ]
           }

    assert VisibleReplyScope.idempotency_key(@agent_id, scope) ==
             VisibleReplyScope.idempotency_key(@agent_id, scope)

    refute VisibleReplyScope.idempotency_key(@agent_id, scope) ==
             VisibleReplyScope.idempotency_key("another-agent", scope)
  end

  test "each activation identity gets its own append idempotency key" do
    {:ok, scope} = derive_scope(session([trusted_user_message()]), [@source_id])
    legacy_key = VisibleReplyScope.idempotency_key(@agent_id, scope)

    assert legacy_key ==
             "source-bound-visible-reply:Ky14Ou_B9eGm5yBv9mcDhUVd55YHh-4AmARmZEedN6c"

    assert legacy_key ==
             SalixStore.SourceBoundVisibleReplyIdentity.idempotency_key(@agent_id, scope)

    {:ok, first_activation} = SalixAgent.TestSupport.PresentationScope.with_identity(scope)

    {:ok, second_activation} =
      SalixAgent.TestSupport.PresentationScope.with_identity(
        Map.delete(scope, "response_identity")
      )

    first_key = VisibleReplyScope.idempotency_key(@agent_id, first_activation)
    second_key = VisibleReplyScope.idempotency_key(@agent_id, second_activation)

    assert first_key ==
             SalixStore.SourceBoundVisibleReplyIdentity.idempotency_key(
               @agent_id,
               first_activation
             )

    # A retry of the same activation replays the same key.
    assert first_key == VisibleReplyScope.idempotency_key(@agent_id, first_activation)

    # A fresh activation over the same ordered sources appends on its own key
    # instead of colliding with the earlier canonical message.
    refute first_key == second_key

    # Scopes without an identity keep the identity-free digest so durable
    # legacy intents keep replaying into their canonical append.
    refute first_key == legacy_key
    assert legacy_key == VisibleReplyScope.idempotency_key(@agent_id, scope)
  end

  test "fails closed for untrusted, agent-authored, mixed, stale, and mismatched input" do
    trusted = trusted_user_message()

    assert :none =
             derive_scope(
               session([put_in(trusted, [:trusted_origin, "source_actor_type"], "agent")]),
               [@source_id]
             )

    assert :none =
             derive_scope(
               session([Map.delete(trusted, :trusted_origin)]),
               [@source_id]
             )

    assert :none =
             derive_scope(
               session([
                 trusted,
                 %{id: 2, role: "runtime", content: "wakeable", no_wake: false}
               ]),
               [@source_id]
             )

    assert :none = derive_scope(session([trusted], 1), [@source_id])
    assert :none = derive_scope(session([trusted]), ["another-source"])
  end

  test "an explicit same-source internal send owns the visible reply" do
    explicit_send = %{
      id: 2,
      role: "assistant",
      tool_calls: [
        %{
          id: "send-1",
          name: "call",
          args: %{
            "tool" => "im_api.internal.send_message",
            "params" => %{"conversation_id" => @conversation_id, "content" => "explicit"}
          }
        }
      ]
    }

    assert :none =
             derive_scope(session([trusted_user_message(), explicit_send]), [
               @source_id
             ])
  end

  test "durable intent remains indexed until a matching terminal event" do
    session_id = "ses1_0000000000000000001"

    {:ok, scope} = derive_scope(session([trusted_user_message()]), [@source_id])
    {:ok, scope} = SalixAgent.TestSupport.PresentationScope.with_identity(scope)
    key = VisibleReplyScope.idempotency_key(@agent_id, scope)

    intent = %{
      "type" => "visible_reply_intent",
      "session_id" => session_id,
      "assistant_message_id" => 1,
      "content" => "Hello",
      "scope" => scope,
      "idempotency_key" => key,
      "created_at" => 100
    }

    assert :ok = State.validate_events([intent])

    pending =
      @agent_id
      |> InternalSession.new(session_id, %{})
      |> InternalSession.apply_events([intent])
      |> InternalSession.normalize()
      |> InternalSession.export()

    assert SessionData.query(pending, :pending_visible_reply?)

    assert pending.visible_reply_intent["scope"]["response_identity"] ==
             scope["response_identity"]

    assert "visible_reply_commit" in SessionData.query(pending, :work_reasons)

    unrelated =
      SessionData.apply_event(pending, %{
        "type" => "visible_reply_committed",
        "idempotency_key" => "another-key"
      })

    assert SessionData.query(unrelated, :pending_visible_reply?)

    committed =
      SessionData.apply_event(
        pending,
        %{
          "type" => "visible_reply_committed",
          "session_id" => session_id,
          "idempotency_key" => key,
          "created_at" => 101
        }
      )

    refute SessionData.query(committed, :pending_visible_reply?)
    refute "visible_reply_commit" in SessionData.query(committed, :work_reasons)
  end

  defp session(messages, last_ack \\ 0, visible_reply_egress_facts \\ %{}) do
    %{
      messages: messages,
      events: [],
      visible_reply_egress_facts: visible_reply_egress_facts,
      last_ack_message_id: last_ack,
      visible_reply_repair: nil
    }
  end

  defp trusted_user_message do
    %{
      id: 1,
      role: "user",
      content: "hello",
      source_message_id: @source_id,
      trusted_origin: %{
        "provider" => "internal",
        "agent_group_id" => @group_id,
        "conversation_id" => @conversation_id,
        "conversation_kind" => "user_chat",
        "message_id" => @message_id,
        "participant_id" => @participant_id,
        "source_actor_type" => "user"
      }
    }
  end

  defp trusted_user_message(id, source_message_id, message_id) do
    trusted_user_message()
    |> Map.merge(%{id: id, source_message_id: source_message_id})
    |> put_in([:trusted_origin, "message_id"], message_id)
  end

  defp derive_scope(session, ids),
    do: VisibleReplyScope.derive(InternalSession.open(session), ids)

  test "retains an equivalent scope when compacted_through exceeds last_ack while the user message is still live" do
    first = trusted_user_message(5, @source_id, @message_id)
    {:ok, derived} = derive_scope(session([first], 4), [@source_id])
    {:ok, installed} = SalixAgent.TestSupport.PresentationScope.with_identity(derived)

    handed_over_state =
      session([first], 4)
      |> Map.merge(%{
        compacted_through: 5,
        visible_reply_activation_scope: installed
      })

    handle = InternalSession.open(handed_over_state)

    assert [@source_id] == InternalSession.query(handle, :current_source_message_ids)
    assert {:ok, rederived} = VisibleReplyScope.derive(handle, [@source_id])
    assert rederived == derived

    assert {:ok, ^installed, :clean, :clean, false} =
             InternalSession.query(handle, :round_presentation)

    second_message_id = "msg1_0000000000000000002"
    second_source_id = "groupconv:#{@conversation_id}:#{second_message_id}:#{@participant_id}"
    second = trusted_user_message(6, second_source_id, second_message_id)

    with_followup =
      handed_over_state
      |> Map.put(:messages, [first, second])
      |> InternalSession.open()

    assert {:ok, merged} =
             VisibleReplyScope.derive(with_followup, [@source_id, second_source_id])

    assert merged["source_message_ids"] == [@source_id, second_source_id]

    assert merged["source_messages"] == [
             %{"source_message_id" => @source_id, "message_id" => @message_id},
             %{"source_message_id" => second_source_id, "message_id" => second_message_id}
           ]

    mismatched_first = trusted_user_message(5, @source_id, "msg1_different")

    tampered =
      handed_over_state
      |> Map.put(:messages, [mismatched_first])
      |> InternalSession.open()

    assert :none = VisibleReplyScope.derive(tampered, [@source_id])
  end

  test "activation_candidate excludes passive no_wake proactive context while staying fail-closed for active non-Home sources" do
    proactive_passive = %{
      id: 1,
      role: "user",
      name: "Comma",
      content: "proactive context",
      no_wake: true,
      source_message_id: "proactive-direct-ctx:msg1_2134874862894710784"
    }

    home_msg = trusted_user_message(2, @source_id, @message_id)

    # 1) Passive no_wake context + Home user_chat -> derives Home scope for streaming draft & activity
    with_passive = session([proactive_passive, home_msg], 0)

    assert {:ok, scope} =
             SalixVerifiedKernel.Session.Query.Reply.activation_candidate(with_passive)

    assert scope["source_message_ids"] == [@source_id]

    # 2) Passive no_wake context alone (no waking input) -> :none
    passive_only = session([proactive_passive], 0)

    assert :none = SalixVerifiedKernel.Session.Query.Reply.activation_candidate(passive_only)

    # 3) Passive context + active non-Home internal source (agent_task) + Home -> :none (fail-closed)
    task_msg = %{
      id: 3,
      role: "user",
      content: "task update",
      source_message_id: "groupconv:cnv1_other:msg1_task:ptp1_task",
      trusted_origin: %{
        "provider" => "internal",
        "agent_group_id" => @group_id,
        "conversation_id" => "cnv1_other",
        "conversation_kind" => "agent_task",
        "message_id" => "msg1_task",
        "participant_id" => "ptp1_task",
        "source_actor_type" => "agent"
      }
    }

    mixed_active = session([proactive_passive, home_msg, task_msg], 0)

    assert :none = SalixVerifiedKernel.Session.Query.Reply.activation_candidate(mixed_active)
  end
end
