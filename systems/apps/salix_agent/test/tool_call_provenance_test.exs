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

  test "batched home_widget_refresh schedules by the same person keep exact received origin and fail closed across boundaries" do
    alias SalixAgent.Principal

    user_a = Principal.encode!({:comma_user, "usr_lin"})
    user_b = Principal.encode!({:comma_user, "usr_chen"})

    widget_refresh = fn widget_id, creator, src_id ->
      Principal.schedule_origin("widget_refresh:" <> widget_id, creator)
      |> Map.merge(%{
        "home_widget_refresh" => true,
        "target_widget_id" => widget_id,
        "source_message_id" => src_id
      })
    end

    feishu_card = widget_refresh.("hwg_feishu", user_a, "widget_refresh:hwg_feishu:1")
    github_card = widget_refresh.("hwg_github", user_a, "widget_refresh:hwg_github:2")

    # Same person clicking multiple cards in rapid succession preserves person identity
    # and keeps an exact received origin (never synthesizes a new origin outside trusted_origins).
    assert {:person, ^github_card, "widget_refresh:hwg_github:2"} =
             ToolCallProvenance.activation_acting([feishu_card, github_card])

    # Different people triggering refreshes in the same batch stay fail-closed (:none).
    other_user_card = widget_refresh.("hwg_slack", user_b, "widget_refresh:hwg_slack:3")
    assert :none == ToolCallProvenance.activation_acting([feishu_card, other_user_card])

    # Non-widget schedule mixed with a widget refresh stays fail-closed (:none).
    regular_schedule =
      Principal.schedule_origin("sch_morning_digest", user_a)
      |> Map.put("source_message_id", "sched:1")

    assert :none == ToolCallProvenance.activation_acting([feishu_card, regular_schedule])

    # Two non-widget schedules stay fail-closed (:none).
    regular_schedule_2 =
      Principal.schedule_origin("sch_evening_digest", user_a)
      |> Map.put("source_message_id", "sched:2")

    assert :none == ToolCallProvenance.activation_acting([regular_schedule, regular_schedule_2])

    # Station-prefixed schedules stay fail-closed even if home_widget_refresh is set.
    station_a =
      Principal.schedule_origin("station:stn_1:job_a", user_a)
      |> Map.merge(%{
        "home_widget_refresh" => true,
        "target_widget_id" => "hwg_a",
        "source_message_id" => "stn:1"
      })

    station_b =
      Principal.schedule_origin("station:stn_1:job_b", user_a)
      |> Map.merge(%{
        "home_widget_refresh" => true,
        "target_widget_id" => "hwg_b",
        "source_message_id" => "stn:2"
      })

    assert :none == ToolCallProvenance.activation_acting([station_a, station_b])

    # Extra authority fields (e.g. grants/capabilities) are never ignored during coalescing.
    narrowed_authority =
      update_in(github_card, ["authority"], &Map.put(&1, "grants", ["read_only"]))

    assert :none == ToolCallProvenance.activation_acting([feishu_card, narrowed_authority])

    # Mismatched top-level scope/grant fields stay fail-closed.
    different_scope = Map.put(github_card, "grants", ["read_only"])
    assert :none == ToolCallProvenance.activation_acting([feishu_card, different_scope])

    # Missing target_widget_id or creator-less schedules stay fail-closed.
    missing_target = Map.delete(github_card, "target_widget_id")
    assert :none == ToolCallProvenance.activation_acting([feishu_card, missing_target])

    creatorless = %{
      "provider" => "schedule",
      "home_widget_refresh" => true,
      "target_widget_id" => "hwg_x",
      "source_message_id" => "widget_refresh:hwg_x:1"
    }

    assert :none == ToolCallProvenance.activation_acting([feishu_card, creatorless])
  end
end
