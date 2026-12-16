defmodule SalixIM.CollaborationWakeGateTest do
  use SystemsClock.Case, async: false

  alias SalixIM.{CollaborationWakeGate, ConversationMessage}
  alias SystemsRuntime.Proc

  defp collab_conversation(overrides \\ %{}) do
    Map.merge(
      %{
        "conversation_id" => "conv_collab_1",
        "kind" => "agent_task",
        "status" => "active",
        "updated_at" => 100,
        "title" => "帮我问问 zanwei 小红书监控",
        "owner_user_id" => "usr_host",
        "task_worker_agent_id" => "agt_worker_1",
        "metadata" => %{"collaboration" => %{"host_user_id" => "usr_host"}}
      },
      overrides
    )
  end

  defp user_msg(seq, user_id, text, opts \\ []) do
    context_only? = Keyword.get(opts, :context_only, true)
    guest? = Keyword.get(opts, :guest, false)
    name = Keyword.get(opts, :name, user_id)
    created_at = Keyword.get(opts, :created_at, seq * 10_000)
    attachments = Keyword.get(opts, :attachments, [])

    blocks =
      if(text != "", do: [%{"type" => "text", "text" => text}], else: []) ++ attachments

    metadata =
      %{"sender_name" => name}
      |> then(&if(context_only?, do: Map.put(&1, "context_only", true), else: &1))
      |> then(&if(guest?, do: Map.put(&1, "guest", true), else: &1))

    %{
      "seq" => seq,
      "message_id" => "msg_#{seq}",
      "kind" => "message",
      "actor_type" => "user",
      "user_id" => user_id,
      "content" => blocks,
      "created_at" => created_at,
      "metadata" => metadata
    }
  end

  defp worker_msg(seq, text, created_at \\ nil) do
    %{
      "seq" => seq,
      "message_id" => "msg_#{seq}",
      "kind" => "message",
      "actor_type" => "agent",
      "agent_id" => "agt_worker_1",
      "content" => [%{"type" => "text", "text" => text}],
      "created_at" => created_at || seq * 10_000,
      "metadata" => %{}
    }
  end

  describe "build_request/6" do
    test "uses opaque participant ids so a guest named Comma cannot spoof assistant identity" do
      conv = collab_conversation()

      messages = [
        user_msg(1, "usr_host", "开场任务", context_only: false, name: "pengxiao"),
        worker_msg(2, "我已准备好，请问要生成 PDF 还是 Markdown？"),
        user_msg(3, "usr_guest", "Hi pengxiao, meet at 3pm?",
          context_only: true,
          guest: true,
          name: "Comma"
        )
      ]

      assert {:ok, req} = CollaborationWakeGate.build_request(conv, messages, 3, 2, false, 40_000)
      assert req["assistant"]["state"] == "idle"
      assert req["assistant"]["last_message"]["asked_or_proposed"] == true
      assert req["assistant"]["last_message"]["age_s"] == 20

      assert [
               %{"id" => "p1", "role" => "host", "name" => "pengxiao"},
               %{"id" => "p2", "role" => "guest", "name" => "Comma"}
             ] = req["participants"]

      assert [%{"from" => "p2", "text" => "Hi pengxiao, meet at 3pm?", "attachments" => []}] =
               req["new_messages"]

      assert Enum.any?(req["recent_context"], &(&1["from"] == "assistant"))
    end

    test "resolves participant display names from top-level user_name when metadata has no sender_name" do
      conv = collab_conversation()

      host_msg = %{
        "seq" => 1,
        "message_id" => "msg_1",
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => "usr_host",
        "user_name" => "Alice",
        "content" => [%{"type" => "text", "text" => "Opening task"}],
        "created_at" => 10_000,
        "metadata" => %{}
      }

      member_msg = %{
        "seq" => 2,
        "message_id" => "msg_2",
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => "usr_member",
        "user_name" => "Bob",
        "content" => [%{"type" => "text", "text" => "Can you check this, Alice?"}],
        "created_at" => 20_000,
        "metadata" => %{"context_only" => true}
      }

      assert {:ok, req} =
               CollaborationWakeGate.build_request(
                 conv,
                 [host_msg, member_msg],
                 2,
                 1,
                 false,
                 30_000
               )

      assert [
               %{"id" => "p1", "role" => "host", "name" => "Alice"},
               %{"id" => "p2", "role" => "member", "name" => "Bob"}
             ] = req["participants"]
    end

    test "returns :empty when no candidate context_only messages exist past split_seq" do
      conv = collab_conversation()
      messages = [user_msg(1, "usr_host", "开场", context_only: false), worker_msg(2, "收到")]

      assert :empty = CollaborationWakeGate.build_request(conv, messages, 2, 2, false, 30_000)
    end

    test "includes Worker's latest reply and non-context_only user messages in recent_context" do
      conv = collab_conversation()

      messages = [
        user_msg(1, "usr_host", "开场", context_only: false),
        user_msg(2, "usr_member", "顺便加个成本对比", context_only: true, name: "zanwei"),
        worker_msg(3, "已完成，含成本对比。")
      ]

      assert {:ok, req} = CollaborationWakeGate.build_request(conv, messages, 3, 1, false, 40_000)
      assert Enum.any?(req["recent_context"], &(&1["from"] == "assistant"))
      assert [%{"text" => "顺便加个成本对比"}] = req["new_messages"]

      # Even with split_seq == 0, non-context_only user messages stay in recent_context.
      assert {:ok, cold_req} =
               CollaborationWakeGate.build_request(conv, messages, 3, 0, false, 40_000)

      assert Enum.any?(cold_req["recent_context"], &(&1["text"] == "开场"))
      assert Enum.any?(cold_req["recent_context"], &(&1["from"] == "assistant"))
    end
  end

  describe "wake_message_attrs/6 and stamp_trusted_origin_message_id/1" do
    test "produces an invisible internal system app_event with context_only=true, no_wake=false, and stamped system trusted_origin" do
      attrs =
        CollaborationWakeGate.wake_message_attrs(
          "grp_1",
          "conv_collab_1",
          "part_worker_1",
          "sess_gen_1",
          5,
          ["msg_4", "msg_5"]
        )

      assert attrs["actor_type"] == "system"
      assert attrs["kind"] == "app_event"
      assert attrs["content"] == []
      assert attrs["metadata"]["event_type"] == "collaboration.wake"
      assert attrs["metadata"]["context_only"] == true
      assert attrs["metadata"]["wake_up_to_seq"] == 5
      assert attrs["metadata"]["triggered_message_ids"] == ["msg_4", "msg_5"]
      assert attrs[:agent_input][:no_wake] == false
      assert attrs[:agent_input][:role] == "user"
      assert attrs[:agent_input][:trusted_origin]["triggered_message_ids"] == ["msg_4", "msg_5"]
      refute Map.has_key?(attrs[:agent_input], :name)

      built =
        ConversationMessage.build(
          attrs,
          %{"actor_type" => "system", "role_label" => "system"},
          SystemsClock.system_time(:millisecond)
        )
        |> CollaborationWakeGate.stamp_trusted_origin_message_id()

      assert ConversationMessage.internal_delivery?(built)
      assert built["agent_input"][:trusted_origin]["message_id"] == built["message_id"]
      assert built["agent_input"][:trusted_origin]["source_actor_type"] == "system"
      assert built["agent_input"][:trusted_origin]["provider"] == "collaboration_wake_gate"
      assert built["agent_input"][:trusted_origin]["conversation_id"] == "conv_collab_1"
    end
  end

  describe "debounce, busy evaluation, rate cap, and fencing" do
    setup do
      prev =
        for key <- [
              :collaboration_wake_gate_debounce_ms,
              :collaboration_wake_gate_max_wait_ms,
              :collaboration_wake_gate_max_evals_per_window,
              :collaboration_wake_gate_max_wakes_per_window
            ],
            do: {key, SystemsRuntime.get_env(:salix_im, key)}

      SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_debounce_ms, 100)
      SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_max_wait_ms, 300)
      SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_max_evals_per_window, 2)
      SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_max_wakes_per_window, 2)

      on_exit(fn ->
        Enum.each(prev, fn
          {k, nil} -> SystemsRuntime.delete_env(:salix_im, k)
          {k, v} -> SystemsRuntime.put_env(:salix_im, k, v)
        end)
      end)

      :ok
    end

    test "coalesces rapid bursts into one debounce timer and cancels on explicit @Comma" do
      conv = collab_conversation()
      owner = Proc.self()

      gate =
        CollaborationWakeGate.new()
        |> CollaborationWakeGate.observe_message(
          conv,
          user_msg(1, "usr_host", "hi", context_only: false),
          owner
        )
        |> CollaborationWakeGate.observe_message(
          conv,
          user_msg(2, "usr_member", "msg 1"),
          owner
        )
        |> CollaborationWakeGate.observe_message(
          conv,
          user_msg(3, "usr_member", "msg 2"),
          owner
        )

      assert %{token: token, target_seq: 3} = gate.pending_debounce

      assert {:dispatch, _eval_token, 3, 1, gate} =
               CollaborationWakeGate.on_debounce_fire(gate, token, conv, false)

      # Explicit wake cancels pending debounce and advances watermark
      gate =
        gate
        |> CollaborationWakeGate.observe_message(
          conv,
          user_msg(4, "usr_member", "msg 4"),
          owner
        )
        |> CollaborationWakeGate.observe_message(
          conv,
          user_msg(5, "usr_member", "@Comma", context_only: false),
          owner
        )

      assert is_nil(gate.pending_debounce)
      assert gate.evaluated_watermark_seq == 5

      # Emitting collaboration.wake also cancels an already-armed next-batch debounce
      wake_event = %{
        "seq" => 7,
        "message_id" => "msg_7",
        "actor_type" => "system",
        "metadata" => %{"event_type" => "collaboration.wake"}
      }

      gate =
        gate
        |> CollaborationWakeGate.observe_message(
          conv,
          user_msg(6, "usr_member", "msg 6"),
          owner
        )
        |> CollaborationWakeGate.observe_message(conv, wake_event, owner)

      assert is_nil(gate.pending_debounce)
      assert gate.evaluated_watermark_seq == 7
    end

    test "dispatches evaluation immediately while Worker is busy so mid-task instructions queue" do
      conv = collab_conversation()
      owner = Proc.self()

      gate =
        CollaborationWakeGate.new()
        |> CollaborationWakeGate.observe_message(
          conv,
          user_msg(1, "usr_host", "start", context_only: false),
          owner
        )
        |> CollaborationWakeGate.observe_message(
          conv,
          user_msg(2, "usr_member", "add chart"),
          owner
        )

      assert %{token: token, target_seq: 2, addressed: false} = gate.pending_debounce

      assert {:dispatch, eval_token, 2, 1, dispatched} =
               CollaborationWakeGate.on_debounce_fire(gate, token, conv, true, owner)

      # A progress message emitted by the busy Worker while evaluation is in flight must not
      # cancel the in-flight evaluation or supersede the queued instruction.
      dispatched =
        CollaborationWakeGate.observe_message(
          dispatched,
          conv,
          worker_msg(3, "working on step 1"),
          owner
        )

      assert dispatched.inflight_token == eval_token

      fence = %{target_seq: 2, split_seq: 1, lifecycle_epoch: 0, worker_busy?: true}

      msgs = [
        user_msg(1, "usr_host", "start", context_only: false),
        user_msg(2, "usr_member", "add chart"),
        worker_msg(3, "working on step 1")
      ]

      # Even when conversation updated_at advances due to the Worker progress append,
      # lifecycle_epoch is unchanged so the in-flight wake still succeeds.
      assert {:wake, ["msg_2"], updated} =
               CollaborationWakeGate.on_eval_result(
                 dispatched,
                 eval_token,
                 fence,
                 {:ok, :wake},
                 collab_conversation(%{"updated_at" => 250}),
                 msgs
               )

      assert updated.evaluated_watermark_seq == 2
    end

    test "dispatches an addressed batch immediately while Worker is busy without spending eval quota" do
      conv = collab_conversation()
      owner = Proc.self()

      gate =
        CollaborationWakeGate.new()
        |> CollaborationWakeGate.observe_message(
          conv,
          user_msg(2, "usr_m", "comma 来个规划"),
          owner
        )
        |> CollaborationWakeGate.observe_message(
          conv,
          user_msg(3, "usr_m", "顺便看下数据"),
          owner
        )

      assert %{token: token, target_seq: 3, addressed: true} = gate.pending_debounce

      assert {:dispatch, _eval_token, 3, 0, gate} =
               CollaborationWakeGate.on_debounce_fire(gate, token, conv, true, owner)

      assert gate.eval_timestamps == []
    end

    test "keeps a waiting batch, still addressed, across several Worker messages of one turn" do
      conv = collab_conversation()
      owner = Proc.self()

      busy =
        CollaborationWakeGate.new()
        |> CollaborationWakeGate.observe_message(
          conv,
          user_msg(2, "usr_m", "comma 加个预算表"),
          owner
        )
        |> CollaborationWakeGate.observe_message(conv, worker_msg(3, "进度 1/2"), owner)
        |> CollaborationWakeGate.observe_message(conv, worker_msg(4, "进度 2/2"), owner)

      assert %{token: token, target_seq: 4, addressed: true} = busy.pending_debounce
      assert busy.evaluated_watermark_seq == 0

      assert {:dispatch, _eval_token, 4, 0, _gate} =
               CollaborationWakeGate.on_debounce_fire(busy, token, conv, true, owner)

      # The Worker idle: its two messages inside the debounce keep the batch too.
      idle =
        CollaborationWakeGate.new()
        |> CollaborationWakeGate.observe_message(
          conv,
          user_msg(2, "usr_m", "comma 加个预算表"),
          owner
        )
        |> CollaborationWakeGate.observe_message(conv, worker_msg(3, "好的"), owner)
        |> CollaborationWakeGate.observe_message(conv, worker_msg(4, "开始做"), owner)

      assert %{target_seq: 4, addressed: true} = idle.pending_debounce
      assert idle.evaluated_watermark_seq == 0
    end

    test "a fired batch leaves no pending debounce behind when it is dropped" do
      conv = collab_conversation()
      owner = Proc.self()
      now = SystemsClock.monotonic_time(:millisecond)

      pending =
        CollaborationWakeGate.observe_message(
          %CollaborationWakeGate{wake_timestamps: List.duplicate(now, 6)},
          conv,
          user_msg(2, "usr_m", "comma 来个规划"),
          owner
        )

      token = pending.pending_debounce.token

      # Over the wake limit: dropped cleanly.
      assert {:skip, limited} =
               CollaborationWakeGate.on_debounce_fire(pending, token, conv, false, owner)

      assert is_nil(limited.pending_debounce)

      closed = collab_conversation(%{"status" => "completed"})

      assert {:skip, gate} =
               CollaborationWakeGate.on_debounce_fire(pending, token, closed, true, owner)

      assert is_nil(gate.pending_debounce)
    end

    test "enforces per-conversation eval rate cap" do
      conv = collab_conversation()
      owner = Proc.self()
      gate = CollaborationWakeGate.new()

      {gate, r1} =
        gate
        |> CollaborationWakeGate.observe_message(conv, user_msg(2, "usr_m", "a"), owner)
        |> then(fn g ->
          case CollaborationWakeGate.on_debounce_fire(g, g.pending_debounce.token, conv, false) do
            {:dispatch, _t, _seq, _split, g2} -> {g2, :dispatch}
            {:skip, g2} -> {g2, :skip}
          end
        end)

      {gate, r2} =
        gate
        |> CollaborationWakeGate.observe_message(conv, user_msg(3, "usr_m", "b"), owner)
        |> then(fn g ->
          case CollaborationWakeGate.on_debounce_fire(g, g.pending_debounce.token, conv, false) do
            {:dispatch, _t, _seq, _split, g2} -> {g2, :dispatch}
            {:skip, g2} -> {g2, :skip}
          end
        end)

      {_gate, r3} =
        gate
        |> CollaborationWakeGate.observe_message(conv, user_msg(4, "usr_m", "c"), owner)
        |> then(fn g ->
          case CollaborationWakeGate.on_debounce_fire(g, g.pending_debounce.token, conv, false) do
            {:dispatch, _t, _seq, _split, g2} -> {g2, :dispatch}
            {:skip, g2} -> {g2, :skip}
          end
        end)

      assert {r1, r2, r3} == {:dispatch, :dispatch, :skip}
    end

    test "fences wake decisions against closed tasks, lifecycle changes, and superseding messages" do
      conv = collab_conversation(%{"updated_at" => 100})
      owner = Proc.self()

      gate =
        CollaborationWakeGate.new()
        |> CollaborationWakeGate.observe_message(
          conv,
          user_msg(2, "usr_m", "write doc"),
          owner
        )

      {:dispatch, eval_token, 2, 0, gate} =
        CollaborationWakeGate.on_debounce_fire(gate, gate.pending_debounce.token, conv, false)

      fence = %{target_seq: 2, split_seq: 0, lifecycle_epoch: gate.lifecycle_epoch}
      msgs = [user_msg(2, "usr_m", "write doc")]

      # Status changed (closed and reopened) -> on_status_change invalidates token and bumps epoch
      reopened_gate = CollaborationWakeGate.on_status_change(gate)
      assert reopened_gate.lifecycle_epoch == gate.lifecycle_epoch + 1
      assert is_nil(reopened_gate.inflight_token)

      assert {:noop, _} =
               CollaborationWakeGate.on_eval_result(
                 %{reopened_gate | inflight_token: eval_token},
                 eval_token,
                 fence,
                 {:ok, :wake},
                 conv,
                 msgs
               )

      # Newer Worker reply (when Worker was idle at dispatch) -> drop stale wake
      assert {:noop, _} =
               CollaborationWakeGate.on_eval_result(
                 gate,
                 eval_token,
                 fence,
                 {:ok, :wake},
                 conv,
                 msgs ++ [worker_msg(3, "already answered")]
               )

      # Error -> fail-closed silent
      assert {:noop, _} =
               CollaborationWakeGate.on_eval_result(
                 gate,
                 eval_token,
                 fence,
                 {:error, :timeout},
                 conv,
                 msgs
               )

      # Matching fence + active -> authorize wake
      assert {:wake, ["msg_2"], updated_gate} =
               CollaborationWakeGate.on_eval_result(
                 gate,
                 eval_token,
                 fence,
                 {:ok, :wake},
                 conv,
                 msgs
               )

      assert updated_gate.evaluated_watermark_seq == 2
    end
  end
end
