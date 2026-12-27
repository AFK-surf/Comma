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

  test "a nested unnamed Task in a mixed CMFT batch is refused with top-level own_work guidance" do
    human = %{
      "provider" => "slack",
      "source_message_id" => "lin-msg-1",
      "source_actor_type" => "provider_user",
      "agent_group_id" => "group"
    }

    context = %{
      group_id: "group",
      source_message_ids: ["sched-fire-1", "lin-msg-1"],
      admitted_source_message_ids: ["sched-fire-1", "lin-msg-1"],
      requester_source_message_ids: ["lin-msg-1"],
      role: "router",
      trusted_origins: [human],
      acting: {:person, human, "lin-msg-1"},
      acting_bound: true
    }

    call = %{name: "im_api.internal.task.create", args: %{"content" => "brief"}}

    assert {:error, "acting_source_required" = reason} =
             ToolCallProvenance.select(call, context)

    guidance = ToolCallProvenance.acting_source_guidance(reason, call, context)
    assert guidance =~ "lin-msg-1"
    refute guidance =~ "sched-fire-1"
    assert guidance =~ "top level"
    assert guidance =~ "own_work: true"

    assert {:ok, _} =
             ToolCallProvenance.select(
               %{call | args: %{"content" => "brief", "source_message_id" => "lin-msg-1"}},
               context
             )
  end

  test "a nested unnamed Task in a two-person CMFT batch names only the signed person" do
    person = fn id ->
      %{
        "provider" => "slack",
        "source_message_id" => id,
        "source_actor_type" => "provider_user",
        "agent_group_id" => "group"
      }
    end

    signed = person.("signed-b-1")

    context = %{
      group_id: "group",
      role: "router",
      source_message_ids: ["unsigned-a-1", "signed-b-1"],
      admitted_source_message_ids: ["unsigned-a-1", "signed-b-1"],
      requester_source_message_ids: ["signed-b-1"],
      trusted_origins: [person.("unsigned-a-1"), signed],
      acting: {:person, signed, "signed-b-1"},
      acting_bound: true
    }

    call = %{name: "im_api.internal.task.create", args: %{"content" => "brief"}}

    assert {:error, "acting_source_required" = reason} =
             ToolCallProvenance.select(call, context)

    guidance = ToolCallProvenance.acting_source_guidance(reason, call, context)
    assert guidance =~ "signed-b-1"
    refute guidance =~ "unsigned-a-1"

    assert {:ok, _} =
             ToolCallProvenance.select(
               %{call | args: %{"content" => "brief", "source_message_id" => "signed-b-1"}},
               context
             )
  end

  test "a nested own_work Task under a person's call is sent to the top level" do
    human = %{
      "provider" => "slack",
      "source_message_id" => "lin-msg-1",
      "source_actor_type" => "provider_user",
      "agent_group_id" => "group"
    }

    context = %{
      group_id: "group",
      role: "router",
      source_message_ids: ["lin-msg-1"],
      admitted_source_message_ids: ["lin-msg-1"],
      requester_source_message_ids: ["lin-msg-1"],
      trusted_origins: [human],
      acting: {:person, human, "lin-msg-1"},
      acting_bound: true
    }

    call = %{
      name: "im_api.internal.task.create",
      args: %{"content" => "brief", "own_work" => true}
    }

    assert {:error, "acting_source_required" = reason} =
             ToolCallProvenance.select(call, context)

    guidance = ToolCallProvenance.acting_source_guidance(reason, call, context)
    assert guidance =~ "top level"
    assert guidance =~ "own_work: true"
  end

  test "CMFT :unnamed acting stays :unnamed in bind_fresh and returns CMFT-accurate guidance for non-task tools" do
    person = fn id, subj ->
      %{
        "provider" => "slack",
        "source_message_id" => id,
        "source_actor_type" => "provider_user",
        "agent_group_id" => "group",
        "principal_ref" => %{"connect_id" => "sl_1", "subject_id" => subj}
      }
    end

    context = %{
      group_id: "group",
      role: "router",
      source_message_ids: ["src_a", "src_b"],
      admitted_source_message_ids: ["src_a", "src_b"],
      requester_source_message_ids: ["src_a", "src_b"],
      trusted_origins: [person.("src_a", "U_A"), person.("src_b", "U_B")],
      acting: :unnamed
    }

    for tool <-
          ~w(oauth.list_credentials calendar.list_items device.list schedule.create loop.create) do
      call = %{name: tool, args: %{}}

      assert {:error, "acting_source_required" = reason} =
               ToolCallProvenance.select(call, context)

      guidance = ToolCallProvenance.acting_source_guidance(reason, call, context)
      assert guidance =~ "acting_source_required"
      refute guidance =~ "call envelope"
      refute guidance =~ "call {tool, params, source_message_id}"
    end
  end

  test "min_tier in trusted_origin does not split source_key coalescing" do
    base = %{
      "provider" => "internal",
      "agent_group_id" => "group",
      "conversation_kind" => "agent_task",
      "conversation_id" => "cnv1_preset_2h",
      "participant_id" => "prt1_worker",
      "source_actor_type" => "agent",
      "source_participant_id" => "prt1_router"
    }

    first = Map.merge(base, %{"source_message_id" => "src_1", "min_tier" => "high"})
    latest = Map.put(base, "source_message_id", "src_2")

    assert {:source, ^latest, "src_2"} = ToolCallProvenance.activation_acting([first, latest])
  end
end
