defmodule SalixAgent.ProactiveSingleRoundTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.{InternalSession, ProactiveHandoffGuard}

  @session_id "ses1_0000000000000000933"

  defmodule FakeAdapter do
    @owner_key {__MODULE__, :owner}
    @mode_key {__MODULE__, :mode}

    def configure(owner, mode \\ :ok) do
      SystemsRuntime.PersistentTerm.put(@owner_key, owner)
      SystemsRuntime.PersistentTerm.put(@mode_key, mode)
    end

    def clear do
      SystemsRuntime.PersistentTerm.erase(@owner_key)
      SystemsRuntime.PersistentTerm.erase(@mode_key)
    end

    def authorize_notify(_ctx, _key, _generation), do: :ok

    def act(args, ctx) do
      if owner = SystemsRuntime.PersistentTerm.get(@owner_key) do
        SystemsRuntime.Proc.send(owner, {:fake_proactive_act, args, ctx})
      end

      case SystemsRuntime.PersistentTerm.get(@mode_key) do
        :ok -> {:ok, %{"state" => "active", "decision" => %{"decision" => "notify"}}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @keyed_handoff %{
    "provider" => "internal",
    "conversation_id" => "cnv_home_1",
    "source_actor_type" => "system",
    "source_message_id" => "handoff-1",
    "principal_ref" => %{"subject_id" => "usr_owner"},
    "proactive_handoff" => true,
    "proactive_handoff_key" => "[\"acc\",\"thread-1\"]",
    "proactive_handoff_generation" => 1
  }

  setup do
    previous = SystemsRuntime.get_env(:salix_agent, :proactive_adapter)
    FakeAdapter.configure(SystemsRuntime.Proc.self(), :ok)
    SystemsRuntime.put_env(:salix_agent, :proactive_adapter, FakeAdapter)

    on_exit(fn ->
      FakeAdapter.clear()

      if is_nil(previous),
        do: SystemsRuntime.delete_env(:salix_agent, :proactive_adapter),
        else: SystemsRuntime.put_env(:salix_agent, :proactive_adapter, previous)
    end)

    :ok
  end

  defp session(origin, later \\ []) do
    source_id = origin["source_message_id"] || "handoff-1"
    user = %{id: 1, role: "user", source_message_id: source_id, trusted_origin: origin}

    InternalSession.open(%{
      InternalSession.export(InternalSession.new("agent", @session_id))
      | messages: [user | later],
        next_message_id: 2 + length(later)
    })
  end

  defp end_turn(args), do: {:assistant, "", [%{id: "end", name: "end_turn", args: args}]}

  defp refused?(response, sess, role \\ "router") do
    {:assistant, _, [call]} = ProactiveHandoffGuard.guard(response, sess, role)
    call[:guidance_reason] == "unrecorded_proactive_handoff"
  end

  defp home_reply(conv_id \\ "cnv_home_1", extra_params \\ %{}) do
    params =
      Map.merge(
        %{
          "connect_id" => "internal",
          "conversation_id" => conv_id,
          "content" => [%{"type" => "text", "text" => "Heads up on PR #1."}]
        },
        extra_params
      )

    end_turn(%{
      "outcome" => "done",
      "reply" => %{"tool" => "im_api.internal.send_message", "params" => params}
    })
  end

  test "allows single-handoff done with carried Home send and refuses unsafe or ambiguous activations" do
    assert {:ok, %{key: "[\"acc\",\"thread-1\"]", generation: 1, conversation_id: "cnv_home_1"}} =
             ProactiveHandoffGuard.single_handoff_notify_target(session(@keyed_handoff), "router")

    refute refused?(home_reply(), session(@keyed_handoff))

    # Refuses bare done, no_reply, wrong conversation, non-internal connect, delivery_filter, or external tool.
    assert refused?(end_turn(%{"outcome" => "done"}), session(@keyed_handoff))
    assert refused?(end_turn(%{"outcome" => "done", "no_reply" => true}), session(@keyed_handoff))
    assert refused?(home_reply("cnv_other"), session(@keyed_handoff))

    assert refused?(
             home_reply("cnv_home_1", %{"connect_id" => "telegram"}),
             session(@keyed_handoff)
           )

    assert refused?(
             home_reply("cnv_home_1", %{"delivery_filter" => %{"x" => 1}}),
             session(@keyed_handoff)
           )

    telegram_reply =
      end_turn(%{
        "outcome" => "done",
        "reply" => %{
          "tool" => "im_api.telegram.send_message",
          "params" => %{"connect_id" => "tg1", "chat_id" => "1", "text" => "hi"}
        }
      })

    assert refused?(telegram_reply, session(@keyed_handoff))

    # Refuses multi-handoff, mixed human+proactive, and loop-wake activations.
    second_handoff = %{
      id: 2,
      role: "user",
      source_message_id: "handoff-2",
      trusted_origin:
        @keyed_handoff
        |> Map.put("source_message_id", "handoff-2")
        |> Map.put("proactive_handoff_key", "[\"acc\",\"thread-2\"]")
    }

    assert :none ==
             ProactiveHandoffGuard.single_handoff_notify_target(
               session(@keyed_handoff, [second_handoff]),
               "router"
             )

    assert refused?(home_reply(), session(@keyed_handoff, [second_handoff]))

    human_msg = %{
      id: 2,
      role: "user",
      source_message_id: "human-1",
      trusted_origin: %{
        "provider" => "internal",
        "conversation_id" => "cnv_home_1",
        "source_actor_type" => "user",
        "source_message_id" => "human-1",
        "principal_ref" => %{"subject_id" => "usr_owner"}
      }
    }

    assert :none ==
             ProactiveHandoffGuard.single_handoff_notify_target(
               session(@keyed_handoff, [human_msg]),
               "router"
             )

    assert refused?(home_reply(), session(@keyed_handoff, [human_msg]))

    loop_msg = %{
      id: 2,
      role: "user",
      source_message_id: "loop-1",
      trusted_origin: %{
        "provider" => "loop",
        "source_actor_type" => "system",
        "source_message_id" => "loop-1"
      }
    }

    assert :none ==
             ProactiveHandoffGuard.single_handoff_notify_target(
               session(@keyed_handoff, [loop_msg]),
               "router"
             )

    # A no_wake context note riding alongside a single handoff stays eligible,
    # even when it carries a non-nil passive trusted_origin.
    ctx_note = %{
      id: 2,
      role: "user",
      source_message_id: "proactive-code-ctx:m1",
      no_wake: true,
      trusted_origin: %{"provider" => "comma", "event_type" => "proactive_code_notified"}
    }

    assert {:ok, %{key: "[\"acc\",\"thread-1\"]", generation: 1, conversation_id: "cnv_home_1"}} =
             ProactiveHandoffGuard.single_handoff_notify_target(
               session(@keyed_handoff, [ctx_note]),
               "router"
             )

    refute refused?(home_reply(), session(@keyed_handoff, [ctx_note]))

    # A waking non-proactive system origin (e.g. schedule or worker) disqualifies
    # single-round implicit notify so Home replies cannot misattribute notify.
    schedule_msg = %{
      id: 2,
      role: "user",
      source_message_id: "sched-1",
      trusted_origin: %{
        "provider" => "schedule",
        "source_actor_type" => "system",
        "source_message_id" => "sched-1"
      }
    }

    assert :none ==
             ProactiveHandoffGuard.single_handoff_notify_target(
               session(@keyed_handoff, [schedule_msg]),
               "router"
             )

    assert refused?(home_reply(), session(@keyed_handoff, [schedule_msg]))

    # Prior-turn compaction strictly before the new handoff preserves single-round eligibility.
    handoff_12 = %{
      id: 12,
      role: "user",
      source_message_id: "handoff-12",
      trusted_origin: Map.put(@keyed_handoff, "source_message_id", "handoff-12")
    }

    compacted_prior =
      InternalSession.open(%{
        InternalSession.export(InternalSession.new("agent", @session_id))
        | messages: [handoff_12],
          last_ack_message_id: 10,
          compacted_through: 11,
          next_message_id: 13
      })

    assert {:ok, %{key: "[\"acc\",\"thread-1\"]", generation: 1, conversation_id: "cnv_home_1"}} =
             ProactiveHandoffGuard.single_handoff_notify_target(compacted_prior, "router")

    refute refused?(home_reply(), compacted_prior)

    # Without :proactive_adapter configured, falls back to explicit proactive.act refusal.
    SystemsRuntime.delete_env(:salix_agent, :proactive_adapter)

    assert :none ==
             ProactiveHandoffGuard.single_handoff_notify_target(session(@keyed_handoff), "router")

    assert refused?(home_reply(), session(@keyed_handoff))
  end

  test "commit_before_terminal_reply! commits notify with deterministic request_id and cancels send on closed budget or stale generation" do
    ctx = %{
      tool_call_id: "end_turn_call_42",
      terminal_decision_outcome: "done",
      terminal_reply_binding: %{"kind" => "internal_system", "outcome" => "done"},
      proactive_implicit_notify: %{
        key: "[\"acc\",\"thread-1\"]",
        generation: 3,
        conversation_id: "cnv_home_1"
      }
    }

    args = %{
      "connect_id" => "internal",
      "conversation_id" => "cnv_home_1",
      "content" => [%{"type" => "text", "text" => "Heads up"}]
    }

    assert :ok ==
             ProactiveHandoffGuard.commit_before_terminal_reply!(
               "im_api.internal.send_message",
               args,
               ctx
             )

    assert_received {:fake_proactive_act, act_args, _act_ctx}
    assert act_args["action"] == "notify"
    assert act_args["key"] == "[\"acc\",\"thread-1\"]"
    assert act_args["generation"] == 3
    assert String.starts_with?(act_args["request_id"], "proactive:")

    # Non-matching tool, conversation, or binding kind skips implicit notify.
    assert :ok ==
             ProactiveHandoffGuard.commit_before_terminal_reply!(
               "im_api.internal.send_message",
               Map.put(args, "conversation_id", "cnv_other"),
               ctx
             )

    refute_received {:fake_proactive_act, _, _}

    assert :ok ==
             ProactiveHandoffGuard.commit_before_terminal_reply!(
               "im_api.internal.send_message",
               args,
               Map.put(ctx, :terminal_reply_binding, %{"kind" => "ledger"})
             )

    refute_received {:fake_proactive_act, _, _}

    # Proactive disabled / unexpected notify error raises actionable guidance before any Home send executes.
    FakeAdapter.configure(
      SystemsRuntime.Proc.self(),
      {:error, :proactive_disabled}
    )

    err =
      assert_raise RuntimeError, fn ->
        ProactiveHandoffGuard.commit_before_terminal_reply!(
          "im_api.internal.send_message",
          args,
          ctx
        )
      end

    assert err.message =~ "nothing was sent"
    assert err.message =~ "proactive_disabled"
    assert err.message =~ "proactive.state"

    # Stale generation raises actionable guidance before any Home send executes.
    FakeAdapter.configure(SystemsRuntime.Proc.self(), {:error, :mail_source_changed})

    err =
      assert_raise RuntimeError, fn ->
        ProactiveHandoffGuard.commit_before_terminal_reply!(
          "im_api.internal.send_message",
          args,
          ctx
        )
      end

    assert err.message =~ "nothing was sent"
    assert err.message =~ "mail_source_changed"
  end
end
