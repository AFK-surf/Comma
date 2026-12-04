defmodule SalixIM.TaskCardRollupTest do
  @moduledoc """
  The bounded rows of a thread rollup Task card (`SalixIM.TaskCardProjection`):
  which Tasks share a thread, how rows advance, and what the card shows.
  """
  use SystemsClock.Case, async: true

  alias SalixIM.TaskCardProjection, as: Projection

  defp source(fields), do: %{"source_refs" => %{"task_reply_source" => fields}}

  test "a Task's reply thread comes only from its server-written reply source" do
    slack = %{"provider" => "slack", "connect_id" => "con1", "channel" => "C1"}

    assert Projection.reply_thread(source(Map.put(slack, "thread_ts", "1.000"))) ==
             {"slack", "con1", "C1", "1.000"}

    # Two messages of one Feishu thread are one thread; without a thread the
    # source message is the thread.
    feishu = %{"provider" => "feishu", "connect_id" => "con2", "chat_id" => "oc_1"}

    assert Projection.reply_thread(
             source(Map.merge(feishu, %{"message_id" => "om_a", "thread_id" => "omt_1"}))
           ) ==
             Projection.reply_thread(
               source(Map.merge(feishu, %{"message_id" => "om_b", "thread_id" => "omt_1"}))
             )

    assert Projection.reply_thread(source(Map.put(feishu, "message_id", "om_a"))) ==
             {"feishu", "con2", "oc_1", "om_a"}

    assert Projection.reply_thread(source(slack)) == nil
    assert Projection.reply_thread(source(Map.put(slack, "provider", "telegram"))) == nil
    assert Projection.reply_thread(%{"source_refs" => %{}}) == nil
  end

  test "rows advance in place, stay bounded, and render at most twelve Tasks" do
    anchor = %{
      "title" => "Anchor",
      "lifecycle" => "active",
      "output" => "",
      "recent_messages" => []
    }

    row = fn id, lifecycle ->
      %{
        "conversation_title" => "Anchor",
        "message_metadata" => %{
          "task_card_rollup_row" => %{
            "conversation_id" => id,
            "title" => "Task #{id}",
            "lifecycle" => lifecycle,
            "summary" => ""
          }
        }
      }
    end

    payload =
      Enum.reduce(1..40, anchor, fn id, payload ->
        Projection.advance(payload, row.("c#{id}", "active"))
      end)

    # The anchor keeps 32 member rows; a row update replaces its own row.
    assert length(payload["rollup_rows"]) == 32
    payload = Projection.advance(payload, row.("c2", "completed"))
    assert length(payload["rollup_rows"]) == 32
    assert Enum.at(payload["rollup_rows"], 1)["lifecycle"] == "completed"
    refute Enum.any?(payload["rollup_rows"], &(&1["conversation_id"] == "c33"))

    rollup = Projection.rollup(payload, "anchor")
    assert rollup["title"] == "33 parallel tasks (1/33 done)"
    assert rollup["status"] == "in_progress"
    assert length(rollup["rows"]) == 12
    assert rollup["hidden"] == 21

    lines = rollup |> Projection.rollup_lines() |> String.split("\n")
    assert length(lines) == 13
    assert hd(lines) == "- **Work in progress** · Anchor"
    assert Enum.at(lines, 2) == "- **Completed** · Task c2"
    assert List.last(lines) == "- +21 more"
  end

  test "a row shows a pull request link, else one bounded line of the latest output" do
    with_pr = %{
      "title" => "Fix",
      "lifecycle" => "ready_for_review",
      "recent_messages" => [
        %{
          "seq" => 4,
          "role" => "Worker",
          "text" => "Done.\nOpened https://github.com/o/r/pull/12."
        }
      ]
    }

    assert Projection.rollup_row(with_pr, "c1")["summary"] == "https://github.com/o/r/pull/12"

    long = String.duplicate("word ", 60)

    summary =
      Projection.rollup_row(
        %{"title" => "Fix", "lifecycle" => "active", "output" => "\n" <> long <> "\nnext line"},
        "c1"
      )["summary"]

    assert String.length(summary) == 140
    assert String.ends_with?(summary, "…")
    refute summary =~ "\n"

    finished = %{"rollup_rows" => [%{"lifecycle" => "failed", "title" => "B", "summary" => ""}]}
    assert Projection.rollup(Map.merge(with_pr, finished), "c1")["status"] == "error"
  end
end
