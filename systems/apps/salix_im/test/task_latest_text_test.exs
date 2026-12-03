defmodule SalixIM.TaskLatestTextTest do
  use ExUnit.Case, async: true

  alias SalixIM.TaskLatestText

  defp task(fields \\ %{}), do: Map.merge(%{"kind" => "agent_task"}, fields)

  defp agent_message(text, fields \\ %{}) do
    Map.merge(
      %{
        "message_id" => "msg-1",
        "kind" => "message",
        "actor_type" => "agent",
        "content" => [%{"type" => "text", "text" => text}]
      },
      fields
    )
  end

  test "an Agent Message gives the Task its text as the clients show it, without what they hide" do
    reply =
      "## Result\n\n**Team** is the [cheapest](https://example.com/plans): see `plan_price` and 2 * 3.\n" <>
        "```comma:state\n{\"hidden\": true}\n```\n[[comma-protocol]]\nmodel-only tail"

    assert %{"latest_agent_text" => "Result Team is the cheapest: see plan_price and 2 * 3."} =
             TaskLatestText.project(task(), agent_message(reply))

    # A private block the Agent left open hides the text after it.
    assert %{"latest_agent_text" => "Done."} =
             TaskLatestText.project(task(), agent_message("Done.\n```comma:state\n{\"hidden\":"))

    # The transcript shows what one Worker hands to another Worker, so a list does too.
    assert %{"latest_agent_text" => "@reviewer Take the yearly prices."} =
             TaskLatestText.project(
               task(%{"latest_agent_text" => "Team is the cheapest."}),
               agent_message("@reviewer Take the yearly prices.", %{
                 "metadata" => %{"peer_handoff" => true}
               })
             )
  end

  test "a Message that shows no Agent text keeps the text before it" do
    before = task(%{"latest_agent_text" => "Team is the cheapest."})

    for message <- [
          agent_message("[[comma-context]]\nhidden context"),
          agent_message("Fresh source evidence appears to resolve the waiting condition.", %{
            "metadata" => %{"message_type" => "task_mail_followup"}
          }),
          agent_message("", %{"content" => [%{"type" => "milestone", "title" => "Checked"}]}),
          agent_message("", %{"content" => [%{"type" => "file", "file_name" => "plans.csv"}]}),
          agent_message("And the yearly price?", %{"actor_type" => "user"}),
          agent_message("Loop wake", %{"actor_type" => "system"})
        ] do
      assert TaskLatestText.project(before, message) == before
    end
  end

  test "a Task from before Salix kept the text keeps its Task Feed reply when a new round starts" do
    old = task(%{"_task_feed_cluster" => %{"last_outcome" => %{"text" => "Done."}}})

    assert %{"latest_agent_text" => "Done."} = TaskLatestText.put(old)

    assert %{"latest_agent_text" => "Done."} =
             TaskLatestText.project(
               old,
               agent_message("And the yearly price?", %{"actor_type" => "user"})
             )

    assert %{"latest_agent_text" => "Yearly is cheaper."} =
             TaskLatestText.project(old, agent_message("Yearly is cheaper."))
  end
end
