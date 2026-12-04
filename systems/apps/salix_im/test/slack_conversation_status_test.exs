defmodule SalixIM.SlackConversationStatusTest do
  # A Worker's status in a Slack Task thread uses the same fixed phrases as the
  # Router's thread status: no tool name, wait reason or error text reaches Slack.
  use ExUnit.Case, async: true

  alias SalixIM.SlackConversationStatus

  defp worker(name), do: %{"agent_name" => name, "agent_id" => "agt_" <> name}

  test "Worker activity reads as fixed phrases, never raw activity text" do
    status =
      SlackConversationStatus.render([
        {worker("Ada"), "active",
         %{"state" => "active", "status" => "is waiting: async tool call still running: ssh.exec"}},
        {worker("Cy"), "active", %{"state" => "active", "status" => "is composing a message..."}},
        {worker("Di"), "error", %{"state" => "error", "status" => "error: runtime failed"}}
      ])

    assert status ==
             "Ada is still working on it... | Cy is writing a reply... | Di ran into a problem"

    refute status =~ "ssh.exec"
    refute status =~ "runtime failed"
  end
end
