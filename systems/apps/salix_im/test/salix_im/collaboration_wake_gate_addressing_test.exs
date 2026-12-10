defmodule SalixIM.CollaborationWakeGateAddressingTest do
  use SystemsClock.Case, async: false

  alias SalixIM.CollaborationWakeGate

  @conversation %{
    "status" => "active",
    "title" => "协作写一个 3D 版的画布",
    "task_worker_agent_id" => "agt_worker_1"
  }

  defp line(seq, text) do
    %{
      "kind" => "message",
      "seq" => seq,
      "message_id" => "msg_#{seq}",
      "actor_type" => "user",
      "user_id" => "usr_1",
      "content" => text,
      "metadata" => %{"context_only" => true}
    }
  end

  test "addressed_by_name?/1: a line that calls Comma by name, not one that only mentions it" do
    for text <- [
          "comma 来个规划",
          "Comma，帮我写个文档",
          "comma来个规划",
          "  Comma: draft the plan",
          "Comma:来个规划",
          "hey comma, summarize this",
          "嘿 Comma 在吗",
          "Comma",
          "draft it, Comma!",
          "来个规划吧，comma",
          "> 上周结论\ncomma 来个规划"
        ] do
      assert CollaborationWakeGate.addressed_by_name?(text), text
    end

    for text <- [
          "这个 comma 的 bug 修了吗",
          "我们用的是 Comma。",
          "来个规划吧 comma",
          "commas everywhere",
          "comma.surf 打不开了",
          "comma-cli 装好了吗",
          "comma/cue",
          "comma://task/123",
          "comma:task/123",
          "# Comma 周报\n1. 本周进展",
          "- Comma: 100 users",
          "\"Comma\" 这个名字挺好",
          "（Comma）是我们产品",
          "https://github.com/AFK-surf/Comma",
          "＠Comma create a daily loop",
          "Summary done.\n\n＠Comma",
          "Comma, @Alice 你来",
          "contact admin＠comma",
          "Worker 看下"
        ] do
      refute CollaborationWakeGate.addressed_by_name?(text), text
    end

    assert CollaborationWakeGate.addressed_by_name?(%{"content" => "comma 来个规划"})
    refute CollaborationWakeGate.addressed_by_name?(nil)
  end

  test "build_request/6 reads the whole line, past the classifier's 400-character cut" do
    long = String.duplicate("方案细节。", 120) <> "\n，comma"

    assert {:ok, request} =
             CollaborationWakeGate.build_request(@conversation, [line(3, long)], 3, 0, false, 0)

    assert request["addressed_by_name"] == true

    assert {:ok, chatter} =
             CollaborationWakeGate.build_request(
               @conversation,
               [line(3, "我们用的是 Comma。")],
               3,
               0,
               false,
               0
             )

    assert chatter["addressed_by_name"] == false
  end

  test "build_request/7 keeps a batch addressed when its named line is cut from new_messages" do
    messages =
      [line(2, "comma 来个规划")] ++ Enum.map(3..11, &line(&1, "补充细节 #{&1}"))

    assert {:ok, request} =
             CollaborationWakeGate.build_request(@conversation, messages, 11, 0, false, 0)

    assert length(request["new_messages"]) == 8
    refute Enum.any?(request["new_messages"], &(&1["text"] == "comma 来个规划"))
    assert request["addressed_by_name"] == true

    # The gate fired it as addressed, though the named line is past the read window.
    follow_ups = Enum.map(3..11, &line(&1, "补充细节 #{&1}"))

    assert {:ok, %{"addressed_by_name" => true}} =
             CollaborationWakeGate.build_request(@conversation, follow_ups, 11, 0, false, 0, true)

    assert {:ok, %{"addressed_by_name" => false}} =
             CollaborationWakeGate.build_request(@conversation, follow_ups, 11, 0, false, 0)
  end

  test "an addressed batch dispatches even when the window's evaluations are spent, and spends none" do
    now = SystemsClock.monotonic_time(:millisecond)
    spent = List.duplicate(now, 12)

    gate = %CollaborationWakeGate{
      pending_debounce: %{
        token: 1,
        target_seq: 3,
        first_at: now,
        timer_ref: nil,
        addressed: true
      },
      eval_timestamps: spent,
      next_token: 2
    }

    assert {:dispatch, 2, 3, 0, gate} =
             CollaborationWakeGate.on_debounce_fire(gate, 1, @conversation, false)

    assert length(gate.eval_timestamps) == 12

    chatter = %CollaborationWakeGate{
      pending_debounce: %{
        token: 1,
        target_seq: 3,
        first_at: now,
        timer_ref: nil,
        addressed: false
      },
      eval_timestamps: spent,
      next_token: 2
    }

    assert {:skip, _gate} =
             CollaborationWakeGate.on_debounce_fire(chatter, 1, @conversation, false)
  end
end
