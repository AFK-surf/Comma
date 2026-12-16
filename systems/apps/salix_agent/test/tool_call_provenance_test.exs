defmodule SalixAgent.ToolCallProvenanceTest do
  use ExUnit.Case, async: true

  alias SalixAgent.ToolCallProvenance

  @task %{
    "provider" => "internal",
    "conversation_kind" => "agent_task",
    "agent_group_id" => "group",
    "conversation_id" => "task",
    "actor_type" => "agent",
    "actor_id" => "router",
    "quick_cua_direct" => true,
    "voice_cua_mode" => true
  }

  test "commands from one sender bind the latest admitted message without a person" do
    first = Map.merge(@task, %{"source_message_id" => "a", "voice_turn_seq" => 1})

    latest =
      Map.merge(@task, %{
        "source_message_id" => "b",
        "voice_turn_seq" => 2,
        "voice_active_app" => "Mail"
      })

    assert {:source, ^latest, "b"} = ToolCallProvenance.activation_acting([first, latest])
  end

  test "conversation deliveries bind the sender, not the receiving participant" do
    delivery =
      @task
      |> Map.drop(~w(actor_type actor_id quick_cua_direct voice_cua_mode))
      |> Map.merge(%{
        "source_actor_type" => "agent",
        "source_participant_id" => "sender",
        "participant_id" => "worker"
      })

    first = Map.put(delivery, "source_message_id", "a")
    latest = Map.put(delivery, "source_message_id", "b")
    other = Map.put(latest, "source_participant_id", "someone_else")

    assert {:source, ^latest, "b"} = ToolCallProvenance.activation_acting([first, latest])
    assert :none == ToolCallProvenance.activation_acting([first, other])
  end

  test "different scopes, senders or grants cannot share a source" do
    first = Map.put(@task, "source_message_id", "a")
    second = Map.put(@task, "source_message_id", "b")

    for {field, value} <- [
          {"provider", "voice"},
          {"agent_group_id", "other"},
          {"conversation_id", "other"},
          {"actor_id", "other"},
          {"quick_cua_direct", false},
          {"voice_cua_mode", false},
          {"quick_cua_closed", true},
          {"voice_device_access_denied", true},
          {"authority", %{"integrity" => "command"}}
        ] do
      assert :none == ToolCallProvenance.activation_acting([first, Map.put(second, field, value)])
    end

    for missing <- ~w(actor_id agent_group_id conversation_id) do
      origins = Enum.map([first, second], &Map.delete(&1, missing))
      assert :none == ToolCallProvenance.activation_acting(origins)
    end
  end
end
