defmodule SalixVerifiedKernel.ScheduledPresentationTest do
  use ExUnit.Case, async: true
  alias SalixVerifiedKernel.Session

  defp scheduled(args) do
    Session.new("agent", "session")
    |> Session.export()
    |> Session.open()
    |> Session.query(:scheduled_presentation, args)
  end

  test "a scheduled Task failure call gets a provider-safe id that the runtime recognizes" do
    origin = %{
      "provider" => "internal",
      "conversation_id" => "cnv1_0000000000000000001",
      "conversation_kind" => "agent_task",
      "source_actor_type" => "system",
      "task_schedule" => %{
        "schedule_id" => "sch1_0000000000000000001",
        "scheduled_for" => 1_788_256_680_000
      }
    }

    assert {:ok, %{id: id} = call} = scheduled({:call, origin, nil, false})
    # OpenAI refuses a longer id and Anthropic refuses other characters.
    assert id =~ ~r/\A[A-Za-z0-9_-]{1,40}\z/
    assert scheduled({:call_id?, id})
    assert {:ok, ^call} = scheduled({:call, origin, nil, false})

    later = put_in(origin, ["task_schedule", "scheduled_for"], 1_788_256_740_000)
    assert {:ok, %{id: other}} = scheduled({:call, later, nil, false})
    assert other != id

    # Stored transcripts keep the id of the earlier format.
    assert scheduled(
             {:call_id?, "scheduled-task-safe-failure:sch1_0000000000000000001:1788256680000"}
           )

    refute scheduled({:call_id?, "call_0000000000000000001"})
  end
end
