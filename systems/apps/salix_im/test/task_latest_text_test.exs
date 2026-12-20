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

  test "latest_message tracks human speaker and flips back on Agent reply without regressing seq or latest_agent_text" do
    base = task(%{"latest_agent_text" => "Initial agent reply."})

    user_msg =
      agent_message("Can we check the Q4 numbers?", %{
        "actor_type" => "user",
        "seq" => 5,
        "user_id" => "usr_lin",
        "user_name" => "Lin"
      })

    after_user = TaskLatestText.project(base, user_msg)
    assert after_user["latest_agent_text"] == "Initial agent reply."

    assert after_user["latest_message"] == %{
             "actor_type" => "user",
             "seq" => 5,
             "text" => "Can we check the Q4 numbers?",
             "user_id" => "usr_lin",
             "user_name" => "Lin"
           }

    # Lower-seq replay must not overwrite newer latest_message.
    stale_agent = agent_message("Old agent note", %{"seq" => 4})
    after_stale = TaskLatestText.project(after_user, stale_agent)
    assert after_stale["latest_message"] == after_user["latest_message"]

    # Non-text agent milestone must not clear human latest_message.
    milestone =
      agent_message("", %{
        "seq" => 6,
        "content" => [%{"type" => "milestone", "title" => "Running"}]
      })

    after_milestone = TaskLatestText.project(after_user, milestone)
    assert after_milestone["latest_message"] == after_user["latest_message"]

    # Subsequent visible Agent reply flips actor_type back to "agent" and updates latest_agent_text.
    agent_reply = agent_message("Q4 revenue grew 18%.", %{"seq" => 7})
    after_agent = TaskLatestText.project(after_user, agent_reply)
    assert after_agent["latest_agent_text"] == "Q4 revenue grew 18%."
    assert after_agent["latest_message"] == %{"actor_type" => "agent", "seq" => 7}

    # Out-of-order lower-seq user message must not overwrite newer agent reply.
    stale_user =
      agent_message("Stale user message", %{
        "actor_type" => "user",
        "seq" => 6,
        "user_id" => "usr_lin",
        "user_name" => "Lin"
      })

    assert TaskLatestText.project(after_agent, stale_user)["latest_message"] == %{
             "actor_type" => "agent",
             "seq" => 7
           }

    # Hidden and private user messages must not overwrite latest_message.
    hidden_user =
      agent_message("Hidden user prompt", %{
        "actor_type" => "user",
        "visibility" => "hidden",
        "seq" => 8,
        "user_id" => "usr_lin",
        "user_name" => "Lin"
      })

    assert TaskLatestText.project(after_agent, hidden_user)["latest_message"] == %{
             "actor_type" => "agent",
             "seq" => 7
           }

    private_user =
      agent_message("Private user note", %{
        "actor_type" => "user",
        "visibility" => "private",
        "seq" => 8,
        "user_id" => "usr_lin",
        "user_name" => "Lin"
      })

    assert TaskLatestText.project(after_agent, private_user)["latest_message"] == %{
             "actor_type" => "agent",
             "seq" => 7
           }

    # Guest collaborator without top-level user_name falls back to metadata.author_name.
    guest_user =
      agent_message("Looks good from my side.", %{
        "actor_type" => "user",
        "seq" => 9,
        "metadata" => %{"author_name" => "Alex (Guest)"}
      })

    assert TaskLatestText.project(after_agent, guest_user)["latest_message"] == %{
             "actor_type" => "user",
             "seq" => 9,
             "text" => "Looks good from my side.",
             "user_name" => "Alex (Guest)"
           }
  end
end
