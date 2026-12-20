defmodule SalixAgent.PersonalIMSendTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.{CapabilityRequests, Principal}
  alias SalixAgent.Tools.{HttpRequest, PersonalIMSend}
  alias SalixStore.Ids

  defmodule FakePort do
    @behaviour SalixAgent.PersonalIMSendPort

    def put_state(map), do: :persistent_term.put({__MODULE__, :state}, map)
    def get_state, do: :persistent_term.get({__MODULE__, :state}, %{})

    @impl true
    def prepare_send(_tenant_id, _group_id, actor_principal, params) do
      case get_state()[:prepare_result] do
        {:error, _} = err ->
          err

        override when is_map(override) ->
          {:ok, Map.merge(default_prepared(actor_principal, params), override)}

        _ ->
          {:ok, default_prepared(actor_principal, params)}
      end
    end

    @impl true
    def execute_send(_tenant_id, _group_id, _actor_principal, send_spec) do
      calls = get_state()[:executed] || []
      put_state(Map.put(get_state(), :executed, [send_spec | calls]))

      case get_state()[:execute_result] do
        {:error, _} = err -> err
        _ -> {:ok, %{"message_id" => "om_allowlist_1"}}
      end
    end

    @impl true
    def record_declined(_tenant_id, _group_id, _actor_principal, _send_spec), do: :ok

    @impl true
    def disclosed?(_tenant_id, _group_id), do: get_state()[:disclosed] != false

    @impl true
    def sole_owner_principal(_tenant_id, _group_id) do
      case Map.get(get_state(), :sole_owner_principal, {:ok, "comma_user|usr_lin"}) do
        :raise -> raise "simulated transient db failure"
        other -> other
      end
    end

    @impl true
    def owner_agent_task?(_tenant_id, _group_id, conversation_id, owner_principal) do
      allowed =
        Map.get(get_state(), :owner_agent_tasks, MapSet.new(["cnv1_task_sub", "cnv1_task_sys"]))

      owner_principal == "comma_user|usr_lin" and MapSet.member?(allowed, conversation_id)
    end

    @impl true
    def workspace_policy_mode(_tenant_id, _group_id),
      do: Map.get(get_state(), :policy_mode, :team)

    @impl true
    def personal_task_allowed?(_tenant_id, _group_id, conversation_id, owner_principal) do
      allowed =
        Map.get(
          get_state(),
          :personal_tasks_allowed,
          MapSet.new(["cnv1_task_sub", "cnv1_task_sys", "cnv1_task_wechat"])
        )

      owner_principal == "comma_user|usr_lin" and MapSet.member?(allowed, conversation_id)
    end

    @impl true
    def personal_provider_user_owner?(group_id, connect_id, subject_id, owner_user_id) do
      allowed =
        Map.get(
          get_state(),
          :verified_provider_owners,
          MapSet.new([
            {group_id, "imc1_wx", "wx_owner", "usr_lin"},
            {group_id, "imc1_tg", "tg_owner", "usr_lin"}
          ])
        )

      MapSet.member?(allowed, {group_id, connect_id, subject_id, owner_user_id})
    end

    defp default_prepared(actor_principal, params) do
      %{
        "provider" => params["provider"],
        "owner_principal" => actor_principal,
        "sender_open_id" => "ou_lin",
        "sender_name" => "Lin",
        "target_type" => params["target_type"],
        "target_id" => params["target_id"],
        "target_label" => "Verified Chat",
        "target_label_verified" => true,
        "reply_to_message_id" => params["reply_to_message_id"],
        "reply_in_thread" => params["reply_in_thread"] == true,
        "text" => params["text"],
        "content_sha256" =>
          :crypto.hash(:sha256, "#{params["provider"]}:#{params["target_id"]}:#{params["text"]}")
          |> Base.encode16(case: :lower),
        "attribution_applied" => false,
        "attribution_text" => nil,
        "allowlisted" => false
      }
    end
  end

  setup do
    prev_port = SystemsRuntime.get_env(:salix_agent, :personal_im_send_mod)
    prev_enabled = SystemsRuntime.get_env(:salix_agent, :personal_im_send_enabled)
    SystemsRuntime.put_env(:salix_agent, :personal_im_send_mod, FakePort)
    SystemsRuntime.put_env(:salix_agent, :personal_im_send_enabled, true)
    FakePort.put_state(%{})

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "role" => "router"
      })

    session_id = Ids.new_session_id()

    on_exit(fn ->
      :persistent_term.erase({FakePort, :state})

      if prev_port,
        do: SystemsRuntime.put_env(:salix_agent, :personal_im_send_mod, prev_port),
        else: SystemsRuntime.delete_env(:salix_agent, :personal_im_send_mod)

      if is_nil(prev_enabled),
        do: SystemsRuntime.delete_env(:salix_agent, :personal_im_send_enabled),
        else: SystemsRuntime.put_env(:salix_agent, :personal_im_send_enabled, prev_enabled)
    end)

    {:ok, group} = SalixAgent.GroupContext.get(group_id, tenant_id)
    home_conv_id = group["router_conversation_id"] || "cnv1_home"
    owner_origin = direct_owner_origin("usr_lin", home_conv_id)

    ctx = %{
      agent_id: router["agent_id"],
      session_id: session_id,
      role: "router",
      tool_call_id: "tc_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
      acting: {:person, owner_origin, nil},
      trusted_origins: [owner_origin]
    }

    %{
      tenant_id: tenant_id,
      group_id: group_id,
      home_conv_id: home_conv_id,
      router: router,
      session_id: session_id,
      owner_origin: owner_origin,
      ctx: ctx
    }
  end

  defp direct_owner_origin(uid, conv_id) do
    %{
      "provider" => "internal",
      "source_actor_type" => "user",
      "conversation_kind" => "user_chat",
      "conversation_id" => conv_id,
      "source_message_id" => "msg_1",
      "owner_comma_interaction_v1" => true,
      "principal_ref" => %{"namespace" => "comma_user", "subject_id" => uid}
    }
  end

  test "enabled by default and can be explicitly disabled via feature flag", %{ctx: ctx} do
    SystemsRuntime.delete_env(:salix_agent, :personal_im_send_enabled)
    assert PersonalIMSend.enabled?()

    SystemsRuntime.put_env(:salix_agent, :personal_im_send_enabled, false)
    refute PersonalIMSend.enabled?()

    assert {:tool_failure, _, "personal_im_send_disabled", "user_reportable", _, []} =
             PersonalIMSend.send_message(
               %{
                 "provider" => "feishu",
                 "target_type" => "chat_id",
                 "target_id" => "oc_1",
                 "text" => "hi"
               },
               ctx
             )
  end

  for provider <- ["feishu", "lark"] do
    test "#{provider}: default path creates personal_im_send confirmation card bound to content_sha256",
         %{tenant_id: tenant_id, group_id: group_id, ctx: ctx} do
      args = %{
        "provider" => unquote(provider),
        "target_type" => "chat_id",
        "target_id" => "oc_team_1",
        "text" => "Hello from owner"
      }

      {content, events} = PersonalIMSend.send_message(args, ctx)
      decoded = Jason.decode!(content)
      assert decoded["status"] == "running"
      assert is_binary(decoded["request_id"])
      assert is_binary(decoded["content_sha256"])

      assert Enum.any?(events, &(&1["type"] == "async_tool_call_started"))

      assert {:ok, req} = CapabilityRequests.get(group_id, decoded["request_id"], tenant_id)
      assert req["request_type"] == "personal_im_send"
      assert req["status"] == "pending"
      spec = req["request_payload"]["personal_im_send"]
      assert spec["provider"] == unquote(provider)
      assert spec["owner_principal"] == "comma_user|usr_lin"
      assert spec["content_sha256"] == decoded["content_sha256"]
      assert spec["target_label"] == "Verified Chat"
      assert spec["target_label_verified"] == true
    end

    test "#{provider}: allowlisted target sends immediately with group-scoped idempotency_key", %{
      group_id: group_id,
      session_id: session_id,
      ctx: ctx
    } do
      FakePort.put_state(%{
        prepare_result: %{"allowlisted" => true, "attribution_applied" => true}
      })

      args = %{
        "provider" => unquote(provider),
        "target_type" => "open_id",
        "target_id" => "ou_peer_1",
        "text" => "Quick update"
      }

      content = PersonalIMSend.send_message(args, ctx)
      decoded = Jason.decode!(content)
      assert decoded["status"] == "sent"
      assert decoded["approval_mode"] == "allowlist"
      assert decoded["message_id"] == "om_allowlist_1"
      assert decoded["attribution_applied"] == true
      assert [executed] = FakePort.get_state()[:executed]
      assert executed["approval_mode"] == "allowlist"
      assert executed["idempotency_key"] == "#{group_id}:#{session_id}:#{ctx.tool_call_id}"
    end
  end

  test "missing im_speak scope returns structured guidance to call oauth.request_authorization",
       %{
         ctx: ctx
       } do
    FakePort.put_state(%{
      prepare_result:
        {:error, {:missing_scope, "feishu", ["im:message", "im:message.send_as_user"]}}
    })

    assert {:tool_failure, _json, "missing_im_speak_scope", "user_reportable", msg, []} =
             PersonalIMSend.send_message(
               %{
                 "provider" => "feishu",
                 "target_type" => "chat_id",
                 "target_id" => "oc_1",
                 "text" => "hi"
               },
               ctx
             )

    assert msg =~ "oauth.request_authorization"
    assert msg =~ "im_speak"
  end

  test "sole-owner Router allows owner schedule, loop, task_schedule, same-group agent_task, and mixed batches across Feishu, Lark, and Slack (card for untrusted, direct send for allowlisted)",
       %{
         tenant_id: tenant_id,
         group_id: group_id,
         home_conv_id: home_conv_id,
         owner_origin: owner_origin,
         ctx: ctx
       } do
    owner_principal = Principal.encode!({:comma_user, "usr_lin"})
    sched_origin = Principal.schedule_origin("sched_1", owner_principal)
    loop_origin = Principal.loop_origin("loop_1", owner_principal)
    assert is_map(sched_origin)
    assert is_map(loop_origin)

    task_sched_origin = Map.put(owner_origin, "task_schedule", %{"id" => "ts_1"})

    agent_task_origin = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "source_actor_type" => "agent",
      "agent_group_id" => group_id,
      "conversation_id" => "cnv1_task_sub",
      "source_message_id" => "msg_task_1"
    }

    system_task_origin = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "source_actor_type" => "system",
      "agent_group_id" => group_id,
      "conversation_id" => "cnv1_task_sys",
      "source_message_id" => "msg_task_sys_1"
    }

    cases = [
      {:owner_schedule,
       %{
         ctx
         | acting: {:person, sched_origin, nil},
           trusted_origins: [sched_origin]
       }
       |> Map.put(:source_message_ids, ["schedule:sched_1:1734160000"]), false},
      {:owner_loop,
       %{
         ctx
         | acting: {:person, loop_origin, nil},
           trusted_origins: [loop_origin]
       }
       |> Map.put(:source_message_ids, ["loop:loop_1:dedup_42"]), false},
      {:owner_task_schedule,
       %{
         ctx
         | acting: {:person, task_sched_origin, "msg_1"},
           trusted_origins: [task_sched_origin]
       }
       |> Map.put(:source_message_ids, ["msg_1"]), true},
      {:owner_schedule_plus_owner_agent_task,
       %{
         ctx
         | acting: :none,
           trusted_origins: [sched_origin, agent_task_origin]
       }
       |> Map.put(:source_message_ids, ["schedule:sched_1:1734160000", "msg_task_1"]), false},
      {:seq_234_owner_chat_plus_agent_task,
       %{
         ctx
         | acting: {:person, owner_origin, "msg_1"},
           trusted_origins: [owner_origin, agent_task_origin]
       }
       |> Map.put(:source_message_ids, ["msg_1", "msg_task_1"]), true},
      {:pure_same_group_agent_task_report,
       %{
         ctx
         | acting: {:source, system_task_origin, "msg_task_sys_1"},
           trusted_origins: [system_task_origin]
       }
       |> Map.put(:source_message_ids, ["msg_task_sys_1"]), false}
    ]

    for provider <- ["feishu", "lark", "slack"],
        {case_name, case_ctx, expect_message_id?} <- cases do
      target_id = if provider == "slack", do: "C0TEAM1", else: "oc_team_1"

      args = %{
        "provider" => provider,
        "target_type" => "chat_id",
        "target_id" => target_id,
        "text" => "Hello from #{case_name}"
      }

      # 1. Untrusted target -> confirmation card in owner's Comma home chat (router_conv_id)
      FakePort.put_state(%{prepare_result: %{"allowlisted" => false}})
      card_ctx = Map.put(case_ctx, :tool_call_id, "tc_card_#{provider}_#{case_name}")

      {content, events} = PersonalIMSend.send_message(args, card_ctx)
      decoded = Jason.decode!(content)
      assert decoded["status"] == "running", "expected card for #{provider}/#{case_name}"
      assert Enum.any?(events, &(&1["type"] == "async_tool_call_started"))

      assert {:ok, req} = CapabilityRequests.get(group_id, decoded["request_id"], tenant_id)
      assert req["request_type"] == "personal_im_send"
      assert req["surface_ref"]["conversation_id"] == home_conv_id

      if expect_message_id? do
        assert req["surface_ref"]["message_id"] == "msg_1"
      else
        assert req["surface_ref"] == %{"conversation_id" => home_conv_id}
      end

      # 2. Allowlisted target -> unattended direct send with approval_mode: "allowlist"
      FakePort.put_state(%{prepare_result: %{"allowlisted" => true}})
      send_ctx = Map.put(case_ctx, :tool_call_id, "tc_send_#{provider}_#{case_name}")

      sent_json = PersonalIMSend.send_message(args, send_ctx)
      sent = Jason.decode!(sent_json)
      assert sent["status"] == "sent", "expected allowlist send for #{provider}/#{case_name}"
      assert sent["approval_mode"] == "allowlist"
      assert [_ | _] = FakePort.get_state()[:executed]
    end
  end

  test "adversarial origins are strictly refused with zero sends even when target is allowlisted, and OwnerOrigin G1 stays unchanged",
       %{group_id: group_id, home_conv_id: home_conv_id, owner_origin: owner_origin, ctx: ctx} do
    FakePort.put_state(%{prepare_result: %{"allowlisted" => true}})

    args = %{
      "provider" => "feishu",
      "target_type" => "chat_id",
      "target_id" => "oc_allowlisted",
      "text" => "unauthorized send attempt"
    }

    owner_principal = Principal.encode!({:comma_user, "usr_lin"})
    other_comma_principal = Principal.encode!({:comma_user, "usr_other"})
    other_provider_principal = Principal.encode!({:provider_user, "c1", "ou_other"})

    other_sched_origin = Principal.schedule_origin("sched_other", other_comma_principal)
    other_loop_origin = Principal.loop_origin("loop_other", other_comma_principal)
    provider_sched_origin = Principal.schedule_origin("sched_prov", other_provider_principal)
    station_origin = Principal.station_origin("dev_1", {:comma_user, "usr_lin"})
    owner_loop_origin = Principal.loop_origin("loop_1", owner_principal)

    assert is_map(other_sched_origin)
    assert is_map(other_loop_origin)
    assert is_map(provider_sched_origin)
    assert is_map(station_origin)
    assert is_map(owner_loop_origin)

    same_group_task_origin = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "source_actor_type" => "agent",
      "agent_group_id" => group_id,
      "conversation_id" => "cnv1_task_sub",
      "source_message_id" => "msg_task_same"
    }

    unverified_external_task_origin = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "source_actor_type" => "agent",
      "agent_group_id" => group_id,
      "conversation_id" => "cnv1_external_task",
      "source_message_id" => "msg_task_ext"
    }

    cross_group_task_origin = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "source_actor_type" => "agent",
      "agent_group_id" => "grp_other_999",
      "conversation_id" => "cnv1_task_sub",
      "source_message_id" => "msg_task_cross"
    }

    external_feishu_origin = %{
      "provider" => "feishu",
      "source_actor_type" => "provider_user",
      "source_message_id" => "msg_ext_feishu",
      "principal_ref" => %{"connect_id" => "c1", "subject_id" => "ou_other"}
    }

    external_slack_origin = %{
      "provider" => "slack",
      "source_actor_type" => "provider_user",
      "source_message_id" => "msg_ext_slack",
      "principal_ref" => %{"connect_id" => "c2", "subject_id" => "U0OTHER"}
    }

    colleague_task_req_origin = Map.delete(owner_origin, "owner_comma_interaction_v1")

    colleague_b_origin = %{
      owner_origin
      | "principal_ref" => %{"namespace" => "comma_user", "subject_id" => "usr_colleague_b"}
    }

    # 1. Mixed batches with external provider users
    for mixed_ctx <- [
          %{ctx | trusted_origins: [owner_origin, external_feishu_origin]},
          %{
            ctx
            | acting: {:source, same_group_task_origin, "msg_task_same"},
              trusted_origins: [same_group_task_origin, external_slack_origin]
          }
        ] do
      assert {:tool_failure, _, "direct_owner_required", _, _, []} =
               PersonalIMSend.send_message(args, mixed_ctx)
    end

    # 2. Colleague task request (missing owner_comma_interaction_v1)
    assert {:tool_failure, _, "direct_owner_required", _, _, []} =
             PersonalIMSend.send_message(
               args,
               %{
                 ctx
                 | acting: {:person, colleague_task_req_origin, nil},
                   trusted_origins: [colleague_task_req_origin]
               }
             )

    # 3. Colleague uid_B mismatching sole_owner_principal -> not_sole_owner
    assert {:tool_failure, _, "not_sole_owner", _, _, []} =
             PersonalIMSend.send_message(
               args,
               %{
                 ctx
                 | acting: {:person, colleague_b_origin, nil},
                   trusted_origins: [colleague_b_origin]
               }
             )

    # 4. Other users' schedules / loops
    for bad_sched <- [other_sched_origin, other_loop_origin, provider_sched_origin] do
      assert {:tool_failure, _, "direct_owner_required", _, _, []} =
               PersonalIMSend.send_message(
                 args,
                 %{ctx | acting: {:person, bad_sched, nil}, trusted_origins: [bad_sched]}
               )
    end

    # 5. Passive proactive_handoff: true (even on owner loop origin)
    handoff_loop_origin = Map.put(owner_loop_origin, "proactive_handoff", true)

    assert {:tool_failure, _, "direct_owner_required", _, _, []} =
             PersonalIMSend.send_message(
               args,
               %{
                 ctx
                 | acting: {:person, handoff_loop_origin, nil},
                   trusted_origins: [handoff_loop_origin]
               }
             )

    # 6. meeting_preparation / triage_investigation / group_triage
    for field <- ["meeting_preparation", "triage_investigation", "group_triage"] do
      blocked = Map.put(owner_origin, field, %{"id" => "blk_1"})

      assert {:tool_failure, _, "direct_owner_required", _, _, []} =
               PersonalIMSend.send_message(
                 args,
                 %{ctx | acting: {:person, blocked, nil}, trusted_origins: [blocked]}
               )
    end

    # 7. Cross-Group agent_task
    assert {:tool_failure, _, "direct_owner_required", _, _, []} =
             PersonalIMSend.send_message(
               args,
               %{
                 ctx
                 | acting: {:source, cross_group_task_origin, "msg_task_cross"},
                   trusted_origins: [cross_group_task_origin]
               }
             )

    # 8. Principal.station_origin (device_id / station:)
    assert {:tool_failure, _, "direct_owner_required", _, _, []} =
             PersonalIMSend.send_message(
               args,
               %{
                 ctx
                 | acting: {:person, station_origin, nil},
                   trusted_origins: [station_origin]
               }
             )

    # 9. :unnamed multi-person waiting, empty origins, creator-less schedules/loops, unattributed source_ids, and unverified same-group agent_task (P1-1 & P1-2)
    for bad_ctx <- [
          %{ctx | acting: :unnamed, trusted_origins: [owner_origin]},
          %{ctx | acting: :none, trusted_origins: []} |> Map.put(:source_message_ids, []),
          %{ctx | acting: :none, trusted_origins: []}
          |> Map.put(:source_message_ids, ["schedule:own_work_1"]),
          %{ctx | acting: :none, trusted_origins: []}
          |> Map.put(:source_message_ids, ["loop:own_loop_1"]),
          %{
            ctx
            | acting: {:source, same_group_task_origin, "msg_task_same"},
              trusted_origins: [same_group_task_origin]
          }
          |> Map.put(:source_message_ids, ["schedule:unattributed", "msg_task_same"]),
          ctx |> Map.put(:source_message_ids, ["msg_1", "msg_stripped_external"]),
          %{
            ctx
            | acting: {:source, unverified_external_task_origin, "msg_task_ext"},
              trusted_origins: [unverified_external_task_origin]
          }
          |> Map.put(:source_message_ids, ["msg_task_ext"]),
          %{
            ctx
            | acting: {:person, owner_origin, "msg_1"},
              trusted_origins: [owner_origin, unverified_external_task_origin]
          }
          |> Map.put(:source_message_ids, ["msg_1", "msg_task_ext"])
        ] do
      assert {:tool_failure, _, "direct_owner_required", _, _, []} =
               PersonalIMSend.send_message(args, bad_ctx)
    end

    # 10. Worker role or task_conversation_id set
    assert {:tool_failure, _, "worker_forbidden", _, _, []} =
             PersonalIMSend.send_message(args, Map.put(ctx, :role, "worker"))

    assert {:tool_failure, _, "worker_forbidden", _, _, []} =
             PersonalIMSend.send_message(args, Map.put(ctx, :task_conversation_id, "cnv1_task"))

    # Confirm zero sends occurred across all blocked attempts.
    assert is_nil(FakePort.get_state()[:executed])

    # StandingMemory G1 (OwnerOrigin) remains strictly direct-owner-only.
    owner_sched = Principal.schedule_origin("sched_g1", owner_principal)
    assert is_map(owner_sched)

    refute SalixAgent.OwnerOrigin.all_direct_owner_origins?(
             [owner_sched],
             "usr_lin",
             home_conv_id
           )

    refute SalixAgent.OwnerOrigin.all_direct_owner_origins?(
             [owner_loop_origin],
             "usr_lin",
             home_conv_id
           )

    refute SalixAgent.OwnerOrigin.all_direct_owner_origins?(
             [owner_origin, same_group_task_origin],
             "usr_lin",
             home_conv_id
           )
  end

  defmodule FakeSchedulesStore do
    def put_last(params), do: :persistent_term.put({__MODULE__, :last}, params)
    def last, do: :persistent_term.get({__MODULE__, :last}, nil)

    def create(id, params) do
      put_last(params)

      {:ok,
       %{"schedule_id" => id, "run_at" => params[:run_at], "ifc_creator" => params[:ifc_creator]}}
    end
  end

  test "P1-1: schedule.create seals owner ifc_creator only on verified sole-owner turns, never on proactive_handoff",
       %{tenant_id: tenant_id, group_id: group_id, home_conv_id: home_conv_id, ctx: ctx} do
    prev_sched_mod = SystemsRuntime.get_env(:salix_agent, :schedules_mod)
    SystemsRuntime.put_env(:salix_agent, :schedules_mod, FakeSchedulesStore)

    on_exit(fn ->
      :persistent_term.erase({FakeSchedulesStore, :last})

      if prev_sched_mod,
        do: SystemsRuntime.put_env(:salix_agent, :schedules_mod, prev_sched_mod),
        else: SystemsRuntime.delete_env(:salix_agent, :schedules_mod)
    end)

    FakePort.put_state(%{prepare_result: %{"allowlisted" => true}})

    send_args = %{
      "provider" => "feishu",
      "target_type" => "chat_id",
      "target_id" => "oc_allowlisted",
      "text" => "follow-up"
    }

    sched_args = %{
      "prompt" => "send follow-up",
      "run_at" => "2027-01-01T00:00:00Z"
    }

    # 1. proactive_handoff turn creates a creator-less schedule -> firing it cannot send even to allowlist
    handoff_origin = %{
      "provider" => "internal",
      "source_actor_type" => "system",
      "proactive_handoff" => true,
      "source_message_id" => "msg_handoff_1"
    }

    handoff_ctx =
      ctx
      |> Map.put(:acting, {:source, handoff_origin, "msg_handoff_1"})
      |> Map.put(:trusted_origins, [handoff_origin])
      |> Map.put(:source_message_ids, ["msg_handoff_1"])

    created_handoff =
      SalixAgent.Tools.Schedules.create_schedule(sched_args, handoff_ctx) |> Jason.decode!()

    assert is_nil(FakeSchedulesStore.last()[:ifc_creator])
    assert is_nil(created_handoff["ifc_creator"])

    fired_handoff_ctx =
      ctx
      |> Map.put(:acting, :none)
      |> Map.put(:trusted_origins, [])
      |> Map.put(:source_message_ids, ["schedule:#{created_handoff["schedule_id"]}:1"])

    assert {:tool_failure, _, "direct_owner_required", _, _, []} =
             PersonalIMSend.send_message(send_args, fired_handoff_ctx)

    assert is_nil(FakePort.get_state()[:executed])

    # 2. Verified owner agent_task report (and mixed owner schedule + owner agent_task with acting: :none)
    #    seals owner ifc_creator -> firing it allows card (untrusted) and direct send (allowlisted)
    owner_principal = Principal.encode!({:comma_user, "usr_lin"})
    owner_sched = Principal.schedule_origin("sched_parent", owner_principal)
    assert is_map(owner_sched)

    owner_task_origin = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "source_actor_type" => "agent",
      "agent_group_id" => group_id,
      "conversation_id" => "cnv1_task_sub",
      "source_message_id" => "msg_task_done"
    }

    for valid_ctx <- [
          ctx
          |> Map.put(:acting, {:source, owner_task_origin, "msg_task_done"})
          |> Map.put(:trusted_origins, [owner_task_origin])
          |> Map.put(:source_message_ids, ["msg_task_done"]),
          ctx
          |> Map.put(:acting, :none)
          |> Map.put(:trusted_origins, [owner_sched, owner_task_origin])
          |> Map.put(:source_message_ids, ["schedule:sched_parent:1", "msg_task_done"])
        ] do
      created =
        SalixAgent.Tools.Schedules.create_schedule(sched_args, valid_ctx) |> Jason.decode!()

      assert FakeSchedulesStore.last()[:ifc_creator] == owner_principal
      assert created["ifc_creator"] == owner_principal

      fired_origin = Principal.schedule_origin(created["schedule_id"], created["ifc_creator"])
      assert is_map(fired_origin)

      fired_ctx =
        ctx
        |> Map.put(:acting, {:person, fired_origin, nil})
        |> Map.put(:trusted_origins, [fired_origin])
        |> Map.put(:source_message_ids, ["schedule:#{created["schedule_id"]}:2"])

      FakePort.put_state(%{prepare_result: %{"allowlisted" => false}})
      {card_json, _events} = PersonalIMSend.send_message(send_args, fired_ctx)
      card = Jason.decode!(card_json)
      assert card["status"] == "running"

      assert {:ok, req} = CapabilityRequests.get(group_id, card["request_id"], tenant_id)
      assert req["surface_ref"] == %{"conversation_id" => home_conv_id}

      FakePort.put_state(%{prepare_result: %{"allowlisted" => true}})
      sent = PersonalIMSend.send_message(send_args, fired_ctx) |> Jason.decode!()
      assert sent["status"] == "sent"
      assert sent["approval_mode"] == "allowlist"
    end

    # 3. Decoupled from :personal_im_send_enabled: even when disabled, verified sole-owner turns still seal ifc_creator
    task_only_ctx =
      ctx
      |> Map.put(:acting, {:source, owner_task_origin, "msg_task_done"})
      |> Map.put(:trusted_origins, [owner_task_origin])
      |> Map.put(:source_message_ids, ["msg_task_done"])

    SystemsRuntime.put_env(:salix_agent, :personal_im_send_enabled, false)
    assert PersonalIMSend.verified_sole_owner_principal(task_only_ctx) == owner_principal

    created_disabled =
      SalixAgent.Tools.Schedules.create_schedule(sched_args, task_only_ctx) |> Jason.decode!()

    assert FakeSchedulesStore.last()[:ifc_creator] == owner_principal
    assert created_disabled["ifc_creator"] == owner_principal
    SystemsRuntime.put_env(:salix_agent, :personal_im_send_enabled, true)

    # 4. Adapter/DB exception in sole_owner_principal/2 fails closed to nil without crashing schedule.create
    FakePort.put_state(%{sole_owner_principal: :raise})
    assert is_nil(PersonalIMSend.verified_sole_owner_principal(task_only_ctx))

    created_on_error =
      SalixAgent.Tools.Schedules.create_schedule(sched_args, task_only_ctx) |> Jason.decode!()

    assert is_nil(FakeSchedulesStore.last()[:ifc_creator])
    assert is_nil(created_on_error["ifc_creator"])
  end

  test "CapabilityRequests.claim_personal_im_send is atomic and executing status is protected from cancel/reconcile",
       %{
         tenant_id: tenant_id,
         group_id: group_id,
         router: router,
         session_id: session_id,
         ctx: ctx
       } do
    args = %{
      "provider" => "lark",
      "target_type" => "chat_id",
      "target_id" => "oc_race",
      "text" => "Exactly once"
    }

    {content, _events} = PersonalIMSend.send_message(args, ctx)
    request_id = Jason.decode!(content)["request_id"]

    tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          CapabilityRequests.claim_personal_im_send(group_id, request_id, tenant_id)
        end)
      end

    results = Enum.map(tasks, &Task.await(&1, :infinity))
    wins = Enum.filter(results, &match?({:ok, %{"status" => "executing"}}, &1))
    conflicts = Enum.filter(results, &match?({:error, {:conflict, :not_pending}}, &1))

    assert length(wins) == 1
    assert length(conflicts) == 1

    # Cancel and reconcile must NOT overwrite an in-flight `"executing"` request!
    assert {:ok, %{"status" => "executing"}} =
             CapabilityRequests.cancel_capability_request(
               router["agent_id"],
               session_id,
               ctx.tool_call_id,
               "user cancelled"
             )

    assert {:ok, %{"status" => "executing"}} =
             CapabilityRequests.reconcile_capability_request(
               router["agent_id"],
               session_id,
               ctx.tool_call_id,
               %{"status" => "failed"}
             )

    # Finishing from executing transitions to completed.
    assert {:ok, %{"status" => "completed"}} =
             CapabilityRequests.finish_personal_im_send(
               group_id,
               request_id,
               %{"status" => "sent", "message_id" => "om_once"},
               CapabilityRequests.personal_im_send_completed_result(%{"status" => "sent"}),
               tenant_id
             )

    # Subsequent claim or decline fails with :not_pending.
    assert {:error, {:conflict, :not_pending}} =
             CapabilityRequests.claim_personal_im_send(group_id, request_id, tenant_id)

    assert {:error, {:conflict, :not_pending}} =
             CapabilityRequests.decline_personal_im_send(group_id, request_id, tenant_id)
  end

  test "web.http_request blocks feishu-member and lark-member POST to IM send/reply paths", %{
    ctx: ctx
  } do
    for {provider, host} <- [{"feishu", "open.feishu.cn"}, {"lark", "open.larksuite.com"}] do
      for path <- [
            "/open-apis/im/v1/messages",
            "/open-apis/im/v1/messages/om_123/reply",
            "/open-apis/im/v1/batch_messages",
            "/open-apis/im/v1/%6Dessages",
            "/open-apis/im/v1/messages/..%2fmessages",
            "/open-apis/im/v1/threads/omt_123/forward"
          ] do
        assert_raise RuntimeError, ~r/use personal_im\.send_message instead/, fn ->
          HttpRequest.request(
            %{
              "method" => "POST",
              "url" => "https://#{host}#{path}",
              "credential_env" => [
                %{
                  "env_var" => "TOKEN",
                  "provider" => provider,
                  "alias" => "#{provider}-member",
                  "value" => "access_token"
                }
              ]
            },
            ctx
          )
        end
      end
    end
  end

  test "executing personal_im_send lease survives until 120s then expires to failed unknown_delivery_outcome_do_not_retry",
       env do
    # Start manual clock 700s in the past so that once the 120s execution lease elapses
    # (550s + 120s = 670s), expires_at is also <= Postgres clock_timestamp() for PG.page_expired/0.
    SystemsClock.manual(epoch: DateTime.add(SystemsClock.utc_now(), -700, :second))
    on_exit(&SystemsClock.reset/0)

    {content, _} =
      PersonalIMSend.send_message(
        %{
          "provider" => "feishu",
          "target_type" => "chat_id",
          "target_id" => "oc_lease",
          "text" => "lease test"
        },
        env.ctx
      )

    req_id = Jason.decode!(content)["request_id"]

    # Advance near the end of the 600s pending TTL, then claim to extend the 120s execution lease.
    SystemsClock.advance(550_000)

    assert {:ok, claimed} =
             CapabilityRequests.claim_personal_im_send(env.group_id, req_id, env.tenant_id)

    assert claimed["status"] == "executing"

    # Past the original 600s pending TTL (550 + 100 = 650s) but inside the 120s execution lease -> :not_due.
    SystemsClock.advance(100_000)

    assert {:error, :not_due} =
             CapabilityRequests.expire_location(env.group_id, req_id, env.tenant_id)

    assert {:ok, still_exec} = CapabilityRequests.get(env.group_id, req_id, env.tenant_id)
    assert still_exec["status"] == "executing"

    # Advance past the 120s execution lease so PG.page_expired/1 picks it up and settles to failed.
    SystemsClock.advance(30_000)

    assert {:ok, %{items: due}} = SalixAgent.CapabilityRequestStore.PG.page_expired()
    assert Enum.any?(due, &(&1.record["request_id"] == req_id))

    # expire_location settles the record to "failed" and attempts result delivery
    # (no live router actor in this unit test, so delivery returns :retired_router_session).
    assert {:error, {:retired_router_session, _}} =
             CapabilityRequests.expire_location(env.group_id, req_id, env.tenant_id)

    assert {:ok, settled} = CapabilityRequests.get(env.group_id, req_id, env.tenant_id)
    assert settled["status"] == "failed"
    assert settled["response_payload"]["error"] == "unknown_delivery_outcome_do_not_retry"
  end

  defmodule CmdOAuthStore do
    @behaviour SalixAgent.OAuthStore

    def put_state(map), do: :persistent_term.put({__MODULE__, :state}, map)
    def get_state, do: :persistent_term.get({__MODULE__, :state}, %{})

    @impl true
    def agent_oauth_context(_agent_id), do: {:ok, get_state().context}

    @impl true
    def provider_app(_tenant, provider),
      do: {:ok, %{"client_id" => "cli_#{provider}", "client_secret" => "sec_#{provider}"}}

    @impl true
    def bindings_for_group(_group_id), do: {:ok, get_state().bindings}

    @impl true
    def public_base_url, do: Map.get(get_state(), :public_base_url, "https://api.example.com")

    @impl true
    def delete_binding(_tenant, _group_id, _binding_id), do: :ok
  end

  test "OAuthCredentials.resolve_for_command mints egress proxy token + API_BASE_URL for IM-send feishu/lark-member, fails closed without public_base_url, and preserves read-only/client_id behavior",
       env do
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_store = SystemsRuntime.get_env(:salix_agent, :oauth_store_mod)
    prev_secret = SystemsRuntime.get_env(:salix_store, :compute_workload_credential_secret)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()
    SystemsRuntime.put_env(:salix_agent, :oauth_store_mod, CmdOAuthStore)

    SystemsRuntime.put_env(
      :salix_store,
      :compute_workload_credential_secret,
      String.duplicate("k", 40)
    )

    on_exit(fn ->
      :persistent_term.erase({CmdOAuthStore, :state})

      for {app, key, prev} <- [
            {:salix_store, :s3_backend, prev_backend},
            {:salix_agent, :oauth_store_mod, prev_store},
            {:salix_store, :compute_workload_credential_secret, prev_secret}
          ] do
        if prev,
          do: SystemsRuntime.put_env(app, key, prev),
          else: SystemsRuntime.delete_env(app, key)
      end
    end)

    owner = Principal.encode!({:comma_user, "usr_lin"})
    agent_id = env.router["agent_id"]

    for provider <- ~w(feishu lark) do
      # Seed member connection WITH im:message.send_as_user scope.
      conn_send_id =
        "oac1_cmd_send_#{provider}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

      bind_id = "oab1_cmd_#{provider}_#{SystemsRuntime.Proc.unique_integer([:positive])}"
      raw_token = "u-secret-#{provider}"

      :ok =
        SalixStore.OAuth.put(conn_send_id, %{
          "connection_id" => conn_send_id,
          "tenant" => env.tenant_id,
          "provider" => provider,
          "status" => "active",
          "access_token" => raw_token,
          "scopes" => ["im:chat:readonly", "im:message", "im:message.send_as_user"],
          "expires_at" => SystemsClock.system_time(:millisecond) + 3_600_000
        })

      binding = %{
        "binding_id" => bind_id,
        "group_id" => env.group_id,
        "provider" => provider,
        "alias" => "#{provider}-member",
        "connection_id" => conn_send_id,
        "owner" => owner,
        "status" => "active",
        "enabled" => true
      }

      CmdOAuthStore.put_state(%{
        context: %{tenant: env.tenant_id, group_id: env.group_id},
        bindings: [binding],
        public_base_url: "https://api.example.com/"
      })

      entries = [
        %{
          "env_var" => "TOKEN",
          "provider" => provider,
          "alias" => "#{provider}-member",
          "value" => "access_token"
        }
      ]

      base_env_var = "#{String.upcase(provider)}_API_BASE_URL"
      expected_proxy_url = "https://api.example.com/v1/oauth/egress-proxy/#{provider}"

      assert {:ok, resolved, secrets} =
               SalixAgent.OAuthCredentials.resolve_for_command(env.ctx, agent_id, entries)

      proxy_token = resolved["TOKEN"]
      assert is_binary(proxy_token)
      assert String.starts_with?(proxy_token, "cpx1.")
      refute proxy_token =~ raw_token
      assert resolved[base_env_var] == expected_proxy_url
      assert secrets == [proxy_token]

      assert {:ok, claims} = SalixStore.OAuth.EgressProxyToken.verify(proxy_token)
      assert claims["tenant_id"] == env.tenant_id
      assert claims["group_id"] == env.group_id
      assert claims["provider"] == provider
      assert claims["alias"] == "#{provider}-member"
      assert claims["connection_id"] == conn_send_id
      assert claims["owner"] == owner

      # client_id still resolves directly without proxy wrapping.
      assert {:ok, %{"APP_ID" => app_id}, [app_id]} =
               SalixAgent.OAuthCredentials.resolve_for_command(env.ctx, agent_id, [
                 %{
                   "env_var" => "APP_ID",
                   "provider" => provider,
                   "alias" => "#{provider}-member",
                   "value" => "client_id"
                 }
               ])

      assert app_id == "cli_#{provider}"

      # Conflicting *_API_BASE_URL env_var fails closed instead of silently skipping injection.
      assert {:error, conflict_msg} =
               SalixAgent.OAuthCredentials.resolve_for_command(env.ctx, agent_id, [
                 %{
                   "env_var" => base_env_var,
                   "provider" => provider,
                   "alias" => "#{provider}-member",
                   "value" => "access_token"
                 }
               ])

      assert conflict_msg =~ "reserved for controlled oauth egress proxy base URL"

      # Personal custom alias (non-*-member) retains direct token behavior (zero regression).
      custom_alias = "#{provider}-lin"

      CmdOAuthStore.put_state(%{
        context: %{tenant: env.tenant_id, group_id: env.group_id},
        bindings: [Map.put(binding, "alias", custom_alias)],
        public_base_url: "https://api.example.com"
      })

      assert {:ok, custom_resolved, [^raw_token]} =
               SalixAgent.OAuthCredentials.resolve_for_command(env.ctx, agent_id, [
                 %{
                   "env_var" => "TOKEN",
                   "provider" => provider,
                   "alias" => custom_alias,
                   "value" => "access_token"
                 }
               ])

      assert custom_resolved["TOKEN"] == raw_token
      refute Map.has_key?(custom_resolved, base_env_var)

      # Missing public_base_url fails closed — never falls back to raw token.
      CmdOAuthStore.put_state(%{
        context: %{tenant: env.tenant_id, group_id: env.group_id},
        bindings: [binding],
        public_base_url: nil
      })

      assert {:error, msg} =
               SalixAgent.OAuthCredentials.resolve_for_command(env.ctx, agent_id, entries)

      assert msg =~ "public_base_url is not configured"

      # Replacing with read-only scopes allows resolve_for_command with direct token.
      conn_ro_id = "oac1_cmd_ro_#{provider}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

      :ok =
        SalixStore.OAuth.put(conn_ro_id, %{
          "connection_id" => conn_ro_id,
          "tenant" => env.tenant_id,
          "provider" => provider,
          "status" => "active",
          "access_token" => "u-ro-#{provider}",
          "scopes" => ["im:chat:readonly", "docx:document:readonly"],
          "expires_at" => SystemsClock.system_time(:millisecond) + 3_600_000
        })

      CmdOAuthStore.put_state(%{
        context: %{tenant: env.tenant_id, group_id: env.group_id},
        bindings: [Map.put(binding, "connection_id", conn_ro_id)],
        public_base_url: "https://api.example.com"
      })

      assert {:ok, %{"TOKEN" => token} = ro_resolved, [_]} =
               SalixAgent.OAuthCredentials.resolve_for_command(env.ctx, agent_id, entries)

      assert token == "u-ro-#{provider}"
      refute Map.has_key?(ro_resolved, base_env_var)
    end
  end

  test "rejects C0 control characters outside tab/LF/CR", %{ctx: ctx} do
    for bad_text <- ["a\u001Bb", "hello\u000Bworld", "zero\0byte"] do
      assert {:tool_failure, _, "invalid_arguments", "user_reportable", msg, []} =
               PersonalIMSend.send_message(
                 %{
                   "provider" => "feishu",
                   "target_type" => "chat_id",
                   "target_id" => "oc_chat_1",
                   "text" => bad_text
                 },
                 ctx
               )

      assert msg =~ "control characters"
    end
  end

  test "disclosed?/1 gates personal_im.send_message by role, task context, and adapter", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    router_ctx = %{role: "router", tenant_id: tenant_id, group_id: group_id}
    assert PersonalIMSend.disclosed?(router_ctx)

    # Worker or task conversation is never disclosed.
    refute PersonalIMSend.disclosed?(Map.put(router_ctx, :role, "worker"))
    refute PersonalIMSend.disclosed?(Map.put(router_ctx, :task_conversation_id, "cnv_task_1"))

    # Adapter returning false suppresses disclosure.
    FakePort.put_state(%{disclosed: false})
    refute PersonalIMSend.disclosed?(router_ctx)

    # Feature flag false suppresses disclosure.
    FakePort.put_state(%{disclosed: true})
    SystemsRuntime.put_env(:salix_agent, :personal_im_send_enabled, false)
    refute PersonalIMSend.disclosed?(router_ctx)
  end

  defmodule PolicyFakeWorkspaces do
    def get_by_group(gid) do
      if gid == :persistent_term.get({__MODULE__, :team_group_id}, nil),
        do: {:ok, %{"kind" => "team", "org_id" => "org-policy-1"}},
        else: {:error, :not_found}
    end
  end

  defmodule PolicyFakeCftBridge do
    def member_im_policy(_org_id) do
      case :persistent_term.get({__MODULE__, :mode}, :ok) do
        {:disabled, caps} ->
          {:ok,
           %{
             require_directory_email_match: false,
             personal_im_attribution_suffix: false,
             disabled_personal_im_capabilities: caps
           }}

        :unavailable ->
          {:error, :bft_subsystem_unavailable}
      end
    end
  end

  test "web.http_request and OAuthCredentials.resolve_for_command fail closed on org capability policy and unavailability",
       env do
    prev_store = SystemsRuntime.get_env(:salix_agent, :oauth_store_mod)
    prev_ws = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    prev_cft = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)

    SystemsRuntime.put_env(:salix_agent, :oauth_store_mod, CmdOAuthStore)
    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, PolicyFakeWorkspaces)
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, PolicyFakeCftBridge)
    :persistent_term.put({PolicyFakeWorkspaces, :team_group_id}, env.group_id)

    on_exit(fn ->
      :persistent_term.erase({PolicyFakeWorkspaces, :team_group_id})
      :persistent_term.erase({PolicyFakeCftBridge, :mode})

      for {app, key, prev} <- [
            {:salix_agent, :oauth_store_mod, prev_store},
            {:salix_agent, :workspaces_mod, prev_ws},
            {:comma_core, :cft_bridge_mod, prev_cft}
          ] do
        if is_nil(prev),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, prev)
      end
    end)

    for {provider, host} <- [{"feishu", "open.feishu.cn"}, {"lark", "open.larksuite.com"}] do
      conn_ro_id = "conn-ro-pol-#{provider}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      agent_id = env.ctx.agent_id

      :ok =
        SalixStore.OAuth.put(conn_ro_id, %{
          "connection_id" => conn_ro_id,
          "tenant" => env.tenant_id,
          "provider" => provider,
          "status" => "active",
          "verification_method" => "device_directory_email",
          "access_token" => "u-ro-#{provider}",
          "scopes" => ["docx:document:readonly"],
          "expires_at" => SystemsClock.system_time(:millisecond) + 3_600_000
        })

      binding = %{
        "binding_id" => "bind-pol-#{provider}",
        "group_id" => env.group_id,
        "provider" => provider,
        "alias" => "#{provider}-member",
        "connection_id" => conn_ro_id,
        "enabled" => true
      }

      CmdOAuthStore.put_state(%{
        context: %{tenant: env.tenant_id, group_id: env.group_id},
        bindings: [binding],
        public_base_url: "https://api.example.com"
      })

      entries = [
        %{
          "env_var" => "TOKEN",
          "provider" => provider,
          "alias" => "#{provider}-member",
          "value" => "access_token"
        }
      ]

      # 1. Disabled capability -> web.http_request rejects disabled capability AND unclassified path
      :persistent_term.put({PolicyFakeCftBridge, :mode}, {:disabled, ["docs_write"]})

      assert_raise RuntimeError, ~r/organization policy disables docs_write/, fn ->
        HttpRequest.request(
          %{
            "method" => "POST",
            "url" => "https://#{host}/open-apis/docx/v1/documents/d1/blocks",
            "credential_env" => entries
          },
          env.ctx
        )
      end

      assert_raise RuntimeError, ~r/unclassified .* refused fail-closed/, fn ->
        HttpRequest.request(
          %{
            "method" => "GET",
            "url" => "https://#{host}/open-apis/unknown/v1/resource",
            "credential_env" => entries
          },
          env.ctx
        )
      end

      # 2. Disabled capability -> OAuthCredentials.resolve_for_command forces egress proxy even without IM send scopes
      base_env_var = "#{String.upcase(provider)}_API_BASE_URL"

      assert {:ok, resolved, _secrets} =
               SalixAgent.OAuthCredentials.resolve_for_command(env.ctx, agent_id, entries)

      assert resolved[base_env_var] == "https://api.example.com/v1/oauth/egress-proxy/#{provider}"
      refute resolved["TOKEN"] == "u-ro-#{provider}"

      # 3. Org policy unavailable -> both web.http_request and resolve_for_command fail closed
      :persistent_term.put({PolicyFakeCftBridge, :mode}, :unavailable)

      assert_raise RuntimeError, ~r/unavailable.*fail-closed/, fn ->
        HttpRequest.request(
          %{
            "method" => "GET",
            "url" => "https://#{host}/open-apis/docx/v1/documents/d1",
            "credential_env" => entries
          },
          env.ctx
        )
      end

      assert {:error, err_msg} =
               SalixAgent.OAuthCredentials.resolve_for_command(env.ctx, agent_id, entries)

      assert err_msg =~ "unavailable"
    end
  end

  describe "Phase 3C: Slack xoxp- 2A host binding, GET/POST chat.* block, and command egress proxy" do
    test "web.http_request blocks Slack non-official hosts and GET/POST chat.* writes, while resolve_for_command mints cpx1 proxy token",
         env do
      prev_store = SystemsRuntime.get_env(:salix_agent, :oauth_store_mod)
      SystemsRuntime.put_env(:salix_agent, :oauth_store_mod, CmdOAuthStore)

      on_exit(fn ->
        if is_nil(prev_store),
          do: SystemsRuntime.delete_env(:salix_agent, :oauth_store_mod),
          else: SystemsRuntime.put_env(:salix_agent, :oauth_store_mod, prev_store)
      end)

      owner_principal = SalixAgent.OAuthCredentials.acting_for(env.ctx)
      group_id = env.group_id
      tenant_id = env.tenant_id
      agent_id = env.ctx.agent_id

      conn_id = "oac1_slack_3c_#{SystemsRuntime.Proc.unique_integer([:positive])}"

      :ok =
        SalixStore.OAuth.put(conn_id, %{
          "connection_id" => conn_id,
          "tenant" => tenant_id,
          "provider" => "slack",
          "owner" => owner_principal,
          "access_token" => "xoxp-raw-secret-token",
          "slack_user_token" => "xoxp-raw-secret-token",
          "scopes" => ["channels:read", "chat:write"],
          "status" => "active"
        })

      binding = %{
        "binding_id" => "bind-slack-3c",
        "group_id" => group_id,
        "provider" => "slack",
        "alias" => "slack",
        "owner" => owner_principal,
        "connection_id" => conn_id,
        "enabled" => true
      }

      CmdOAuthStore.put_state(%{
        context: %{tenant: tenant_id, group_id: group_id},
        bindings: [binding],
        public_base_url: "https://api.example.com"
      })

      entries = [
        %{
          "env_var" => "SLACK_TOKEN",
          "provider" => "slack",
          "alias" => "slack",
          "value" => "access_token"
        }
      ]

      # Non-official host rejected by Slack.credential_host_allowed?/1
      assert_raise RuntimeError, ~r/cannot be sent to host evil\.example\.com/, fn ->
        HttpRequest.request(
          %{
            "method" => "GET",
            "url" => "https://evil.example.com/api/auth.test",
            "credential_env" => entries
          },
          env.ctx
        )
      end

      # Plain HTTP rejected
      assert_raise RuntimeError, ~r/requires https/, fn ->
        HttpRequest.request(
          %{
            "method" => "GET",
            "url" => "http://slack.com/api/auth.test",
            "credential_env" => entries
          },
          env.ctx
        )
      end

      # GET and POST chat.postMessage, files.completeUploadExternal, and non-allowlisted Slack RPCs blocked fail-closed
      for {method, path} <- [
            {"GET", "/api/chat.postMessage"},
            {"POST", "/api/chat.postMessage"},
            {"POST", "/api/chat.getPermalink"},
            {"POST", "/api/files.completeUploadExternal"},
            {"POST", "/api/reactions.add"},
            {"POST", "/api/conversations.setTopic"},
            {"DELETE", "/api/conversations.list"}
          ] do
        assert_raise RuntimeError, ~r/use personal_im\.send_message/, fn ->
          HttpRequest.request(
            %{
              "method" => method,
              "url" => "https://slack.com#{path}",
              "credential_env" => entries
            },
            env.ctx
          )
        end
      end

      # files.slack.com blocks POST/PUT/DELETE (only GET/HEAD downloads permitted)
      assert_raise RuntimeError, ~r/files\.slack\.com only allows GET or HEAD/, fn ->
        HttpRequest.request(
          %{
            "method" => "POST",
            "url" => "https://files.slack.com/files-pri/T1-F1/report.pdf",
            "credential_env" => entries
          },
          env.ctx
        )
      end

      # Custom Slack alias with write scope (e.g., files:write) is ALSO routed through egress proxy
      custom_conn_id = "oac1_slack_custom_#{SystemsRuntime.Proc.unique_integer([:positive])}"

      :ok =
        SalixStore.OAuth.put(custom_conn_id, %{
          "connection_id" => custom_conn_id,
          "tenant" => tenant_id,
          "provider" => "slack",
          "owner" => owner_principal,
          "access_token" => "xoxp-custom-alias-secret",
          "slack_user_token" => "xoxp-custom-alias-secret",
          "scopes" => ["channels:read", "files:write"],
          "status" => "active"
        })

      custom_binding = %{
        "binding_id" => "bind-slack-custom",
        "group_id" => group_id,
        "provider" => "slack",
        "alias" => "slack-work",
        "owner" => owner_principal,
        "connection_id" => custom_conn_id,
        "enabled" => true
      }

      CmdOAuthStore.put_state(%{
        context: %{tenant: tenant_id, group_id: group_id},
        bindings: [binding, custom_binding],
        public_base_url: "https://api.example.com"
      })

      assert {:ok, custom_resolved, _custom_secrets} =
               SalixAgent.OAuthCredentials.resolve_for_command(env.ctx, agent_id, [
                 %{
                   "env_var" => "SLACK_WORK_TOKEN",
                   "provider" => "slack",
                   "alias" => "slack-work",
                   "value" => "access_token"
                 }
               ])

      assert String.starts_with?(custom_resolved["SLACK_WORK_TOKEN"], "cpx1.")
      refute custom_resolved["SLACK_WORK_TOKEN"] == "xoxp-custom-alias-secret"

      assert custom_resolved["SLACK_API_BASE_URL"] ==
               "https://api.example.com/v1/oauth/egress-proxy/slack/api"

      # resolve_for_command injects cpx1 proxy token + SLACK_API_BASE_URL instead of raw xoxp-
      assert {:ok, resolved, secrets} =
               SalixAgent.OAuthCredentials.resolve_for_command(env.ctx, agent_id, entries)

      assert resolved["SLACK_API_BASE_URL"] ==
               "https://api.example.com/v1/oauth/egress-proxy/slack/api"

      assert String.starts_with?(resolved["SLACK_TOKEN"], "cpx1.")
      refute resolved["SLACK_TOKEN"] == "xoxp-raw-secret-token"
      assert resolved["SLACK_TOKEN"] in secrets
      refute "xoxp-raw-secret-token" in secrets

      assert {:ok, claims} = SalixStore.OAuth.EgressProxyToken.verify(resolved["SLACK_TOKEN"])
      assert claims["provider"] == "slack"
      assert claims["alias"] == "slack"
      assert claims["owner"] == owner_principal
    end

    test "personal_im.send_message guides Slack missing chat:write without Feishu capabilities param",
         env do
      FakePort.put_state(%{prepare_result: {:error, {:missing_scope, "slack", ["chat:write"]}}})

      assert {:tool_failure, _json, "missing_im_speak_scope", "user_reportable", msg, []} =
               PersonalIMSend.send_message(
                 %{
                   "provider" => "slack",
                   "target_type" => "chat_id",
                   "target_id" => "C0TEST123",
                   "text" => "hello slack"
                 },
                 env.ctx
               )

      assert msg =~ ~s(provider: "slack")
      assert msg =~ ~s(alias: "slack")
      assert msg =~ ~s(scopes: ["chat:write"])
      refute msg =~ "capabilities:"
    end

    test "P1-2: allowlisted execution binary error returns personal_im_send_failed instead of invalid_arguments",
         env do
      FakePort.put_state(%{
        prepare_result: %{"allowlisted" => true},
        execute_result: {:error, "channel_not_found"}
      })

      assert {:tool_failure, _body, "personal_im_send_failed", "user_reportable",
              "channel_not_found", []} =
               PersonalIMSend.send_message(
                 %{
                   "provider" => "slack",
                   "target_type" => "chat_id",
                   "target_id" => "C0MISSING",
                   "text" => "hello"
                 },
                 env.ctx
               )
    end

    test "P1-3: IMRouter surfaces unknown_delivery_outcome_do_not_retry as structured tool_failure",
         env do
      defmodule UnknownOutcomeProvider do
        def provider_manual("slack"),
          do: {:ok, %{"apis" => [%{"name" => "slack.send_dm", "safety" => "write"}]}}

        def list_connects(_agent_id, _provider),
          do:
            {:ok, [%{"connect_id" => "cn_unk_1", "provider" => "slack", "status" => "connected"}]}

        def call_api(_agent_id, _connect_id, _api, _params, _opts) do
          {:error,
           "unknown_delivery_outcome_do_not_retry: Delivery outcome is unknown. Do NOT resend."}
        end

        def call_api(_agent_id, _connect_id, _api, _params) do
          {:error,
           "unknown_delivery_outcome_do_not_retry: Delivery outcome is unknown. Do NOT resend."}
        end
      end

      prev_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
      SystemsRuntime.put_env(:salix_agent, :im_provider_mod, UnknownOutcomeProvider)

      on_exit(fn ->
        if prev_provider,
          do: SystemsRuntime.put_env(:salix_agent, :im_provider_mod, prev_provider),
          else: SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
      end)

      assert {:tool_failure, _diag, "unknown_delivery_outcome_do_not_retry", "user_reportable",
              summary, []} =
               SalixAgent.Tools.ImRouter.call_dynamic_operation(
                 "im_api.slack.send_dm",
                 %{
                   "connect_id" => "cn_unk_1",
                   "user_id" => "U0ALICE",
                   "recipient" => "alice@acme.test",
                   "text" => "hello"
                 },
                 env.ctx
               )

      assert summary =~ "unknown_delivery_outcome_do_not_retry"
    end
  end

  describe "personal Workspace (:personal mode)" do
    test "disclosed?/1 admits owner Workers", %{tenant_id: tenant_id, group_id: group_id} do
      FakePort.put_state(%{policy_mode: :personal})
      router_ctx = %{role: "router", tenant_id: tenant_id, group_id: group_id}

      assert PersonalIMSend.disclosed?(router_ctx)
      assert PersonalIMSend.disclosed?(Map.put(router_ctx, :role, "worker"))

      assert PersonalIMSend.disclosed?(
               router_ctx
               |> Map.put(:role, "worker")
               |> Map.put(:task_conversation_id, "cnv1_task_wechat")
             )

      refute PersonalIMSend.disclosed?(
               router_ctx
               |> Map.put(:role, "worker")
               |> Map.put(:task_conversation_id, "cnv1_task_collab")
             )
    end

    test "send_message/2 sends directly across channels and Workers",
         %{group_id: group_id, owner_origin: owner_origin, ctx: ctx} do
      FakePort.put_state(%{policy_mode: :personal, prepare_result: %{"allowlisted" => false}})
      owner_principal = Principal.encode!({:comma_user, "usr_lin"})
      sched_origin = Principal.schedule_origin("sched_p1", owner_principal)
      loop_origin = Principal.loop_origin("loop_p1", owner_principal)
      station_origin = Principal.station_origin("dev_1", {:comma_user, "usr_lin"})

      wechat_origin = %{
        "provider" => "wechat",
        "source_actor_type" => "provider_user",
        "source_message_id" => "wx_msg_1",
        "provider_context" => %{"wechat_id" => "wx_owner"},
        "principal_ref" => %{"connect_id" => "imc1_wx", "subject_id" => "wx_owner"}
      }

      telegram_origin = %{
        "provider" => "telegram",
        "source_actor_type" => "provider_user",
        "source_message_id" => "tg_msg_1",
        "provider_context" => %{"chat_type" => "private"},
        "principal_ref" => %{"connect_id" => "imc1_tg", "subject_id" => "tg_owner"}
      }

      owner_wx_principal = Principal.encode!({:provider_user, "imc1_wx", "wx_owner"})

      station_wx_origin =
        Principal.station_origin("dev_wx", {:provider_user, "imc1_wx", "wx_owner"})

      # Verify owner_wx_principal is valid syntax for station origin helper.
      assert is_binary(owner_wx_principal)

      cases = [
        {:app, ctx},
        {:wechat,
         %{ctx | acting: {:person, wechat_origin, "wx_msg_1"}, trusted_origins: [wechat_origin]}},
        {:telegram,
         %{
           ctx
           | acting: {:person, telegram_origin, "tg_msg_1"},
             trusted_origins: [telegram_origin]
         }},
        {:schedule,
         %{ctx | acting: {:person, sched_origin, nil}, trusted_origins: [sched_origin]}},
        {:loop, %{ctx | acting: {:person, loop_origin, nil}, trusted_origins: [loop_origin]}},
        {:station,
         %{ctx | acting: {:person, station_origin, nil}, trusted_origins: [station_origin]}},
        {:station_owner_wx_task,
         %{
           ctx
           | role: "worker",
             acting: {:person, station_wx_origin, nil},
             trusted_origins: [station_wx_origin]
         }
         |> Map.put(:task_conversation_id, "cnv1_task_wechat")},
        {:wechat_worker,
         %{
           ctx
           | role: "worker",
             acting: {:person, wechat_origin, "wx_msg_1"},
             trusted_origins: [wechat_origin]
         }
         |> Map.put(:task_conversation_id, "cnv1_task_wechat")},
        {:owner_agent_task,
         %{
           ctx
           | acting:
               {:source,
                %{
                  "provider" => "internal",
                  "conversation_kind" => "agent_task",
                  "source_actor_type" => "agent",
                  "agent_group_id" => group_id,
                  "conversation_id" => "cnv1_task_sub",
                  "source_message_id" => "msg_t1"
                }, "msg_t1"},
             trusted_origins: [
               owner_origin,
               %{
                 "provider" => "internal",
                 "conversation_kind" => "agent_task",
                 "source_actor_type" => "agent",
                 "agent_group_id" => group_id,
                 "conversation_id" => "cnv1_task_sub",
                 "source_message_id" => "msg_t1"
               }
             ]
         }}
      ]

      for provider <- ["feishu", "lark", "slack"], {name, case_ctx} <- cases do
        target_id = if provider == "slack", do: "C0PERS1", else: "oc_pers_1"

        sent_json =
          PersonalIMSend.send_message(
            %{
              "provider" => provider,
              "target_type" => "chat_id",
              "target_id" => target_id,
              "text" => "Direct send #{name}"
            },
            Map.put(case_ctx, :tool_call_id, "tc_p_#{provider}_#{name}")
          )

        sent = Jason.decode!(sent_json)
        assert sent["status"] == "sent", "expected direct send for #{provider}/#{name}"
        assert sent["approval_mode"] == "direct"
      end

      executed = FakePort.get_state()[:executed]
      assert length(executed) == 27
      assert Enum.all?(executed, &(&1["approval_mode"] == "direct"))
    end

    test "send_message/2 still refuses foreign, proactive, and collab",
         %{tenant_id: tenant_id, group_id: group_id, owner_origin: owner_origin, ctx: ctx} do
      FakePort.put_state(%{policy_mode: :personal, prepare_result: %{"allowlisted" => true}})
      other_principal = Principal.encode!({:comma_user, "usr_other"})
      other_sched = Principal.schedule_origin("sched_other", other_principal)
      other_loop = Principal.loop_origin("loop_other", other_principal)
      other_station = Principal.station_origin("dev_other", {:comma_user, "usr_other"})
      no_creator_sched = %{"provider" => "schedule", "schedule_id" => "sched_no_creator"}
      no_creator_loop = %{"provider" => "loop", "loop_id" => "loop_no_creator"}
      email_origin = %{"provider" => "email", "source_actor_type" => "provider_system"}

      group_chat_top = %{
        "provider" => "telegram",
        "source_actor_type" => "provider_user",
        "chat_type" => "group",
        "principal_ref" => %{"connect_id" => "imc1_tg", "subject_id" => "tg_stranger"}
      }

      group_chat_pctx = %{
        "provider" => "telegram",
        "source_actor_type" => "provider_user",
        "provider_context" => %{"chat_type" => "supergroup"},
        "principal_ref" => %{"connect_id" => "imc1_tg", "subject_id" => "tg_stranger"}
      }

      channel_pctx = %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "provider_context" => %{"channel_type" => "channel"},
        "principal_ref" => %{"connect_id" => "imc1_sl", "subject_id" => "sl_stranger"}
      }

      stranger_tg_dm = %{
        "provider" => "telegram",
        "source_actor_type" => "provider_user",
        "provider_context" => %{"chat_type" => "private"},
        "principal_ref" => %{"connect_id" => "imc1_tg", "subject_id" => "tg_stranger"}
      }

      owner_tg_no_chat_type = %{
        "provider" => "telegram",
        "source_actor_type" => "provider_user",
        "principal_ref" => %{"connect_id" => "imc1_tg", "subject_id" => "tg_owner"}
      }

      owner_slack_no_channel_type = %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "principal_ref" => %{"connect_id" => "imc1_sl", "subject_id" => "sl_owner"}
      }

      owner_slack_mpim = %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "provider_context" => %{"channel_type" => "mpim"},
        "principal_ref" => %{"connect_id" => "imc1_sl", "subject_id" => "sl_owner"}
      }

      wx_owner_principal = Principal.encode!({:provider_user, "imc1_wx", "wx_owner"})
      wx_owner_sched = Principal.schedule_origin("sched_wx", wx_owner_principal)
      wx_owner_loop = Principal.loop_origin("loop_wx", wx_owner_principal)

      wx_owner_station =
        Principal.station_origin("dev_wx", {:provider_user, "imc1_wx", "wx_owner"})

      foreign_origin = %{
        owner_origin
        | "principal_ref" => %{"namespace" => "comma_user", "subject_id" => "usr_other"}
      }

      handoff_origin = Map.put(owner_origin, "proactive_handoff", true)
      triage_origin = Map.put(owner_origin, "triage_investigation", %{"id" => "tri_1"})
      meeting_origin = Map.put(owner_origin, "meeting_preparation", %{"id" => "mtg_1"})
      group_triage_origin = Map.put(owner_origin, "group_triage", %{"id" => "gt_1"})

      cross_group_task = %{
        "provider" => "internal",
        "conversation_kind" => "agent_task",
        "source_actor_type" => "agent",
        "agent_group_id" => "grp_other",
        "conversation_id" => "cnv1_task_sub",
        "source_message_id" => "msg_x"
      }

      disallowed_task_origin = %{
        "provider" => "internal",
        "conversation_kind" => "agent_task",
        "source_actor_type" => "agent",
        "agent_group_id" => group_id,
        "conversation_id" => "cnv1_task_collab",
        "source_message_id" => "msg_collab"
      }

      args = %{
        "provider" => "feishu",
        "target_type" => "chat_id",
        "target_id" => "oc_blocked",
        "text" => "Should not send"
      }

      empty_ctx = %{ctx | acting: :none, trusted_origins: []}

      for bad_ctx <- [
            %{ctx | acting: :unnamed, trusted_origins: [owner_origin]},
            empty_ctx,
            %{ctx | acting: {:person, foreign_origin, nil}, trusted_origins: [foreign_origin]},
            %{ctx | acting: {:person, other_sched, nil}, trusted_origins: [other_sched]},
            %{ctx | acting: {:person, other_loop, nil}, trusted_origins: [other_loop]},
            %{ctx | acting: {:person, other_station, nil}, trusted_origins: [other_station]},
            %{
              ctx
              | acting: {:source, no_creator_sched, nil},
                trusted_origins: [no_creator_sched]
            },
            %{ctx | acting: {:source, no_creator_loop, nil}, trusted_origins: [no_creator_loop]},
            %{ctx | acting: {:source, email_origin, nil}, trusted_origins: [email_origin]},
            %{ctx | acting: {:person, group_chat_top, nil}, trusted_origins: [group_chat_top]},
            %{ctx | acting: {:person, group_chat_pctx, nil}, trusted_origins: [group_chat_pctx]},
            %{ctx | acting: {:person, channel_pctx, nil}, trusted_origins: [channel_pctx]},
            %{ctx | acting: {:person, stranger_tg_dm, nil}, trusted_origins: [stranger_tg_dm]},
            %{
              ctx
              | acting: {:person, owner_tg_no_chat_type, nil},
                trusted_origins: [owner_tg_no_chat_type]
            },
            %{
              ctx
              | acting: {:person, owner_slack_no_channel_type, nil},
                trusted_origins: [owner_slack_no_channel_type]
            },
            %{
              ctx
              | acting: {:person, owner_slack_mpim, nil},
                trusted_origins: [owner_slack_mpim]
            },
            %{ctx | acting: {:person, wx_owner_sched, nil}, trusted_origins: [wx_owner_sched]},
            %{ctx | acting: {:person, wx_owner_loop, nil}, trusted_origins: [wx_owner_loop]},
            %{
              ctx
              | acting: {:person, wx_owner_station, nil},
                trusted_origins: [wx_owner_station]
            },
            %{ctx | acting: {:person, handoff_origin, nil}, trusted_origins: [handoff_origin]},
            %{ctx | acting: {:person, triage_origin, nil}, trusted_origins: [triage_origin]},
            %{ctx | acting: {:person, meeting_origin, nil}, trusted_origins: [meeting_origin]},
            %{
              ctx
              | acting: {:person, group_triage_origin, nil},
                trusted_origins: [group_triage_origin]
            },
            %{
              ctx
              | acting: {:source, cross_group_task, "msg_x"},
                trusted_origins: [cross_group_task]
            },
            %{
              ctx
              | acting: {:source, disallowed_task_origin, "msg_collab"},
                trusted_origins: [disallowed_task_origin]
            },
            Map.put(ctx, :role, "triage"),
            Map.put(ctx, :task_conversation_id, "cnv1_task_collab")
          ] do
        assert {:tool_failure, _, _code, _, _, []} = PersonalIMSend.send_message(args, bad_ctx)
      end

      assert {:tool_result, {:tool_failure, _, _, _, _, []}} =
               PersonalIMSend.verify_personal_workspace_access_for_mcp(
                 tenant_id,
                 group_id,
                 empty_ctx
               )

      group_chat_ctx = %{
        ctx
        | acting: {:person, group_chat_pctx, nil},
          trusted_origins: [group_chat_pctx]
      }

      assert {:tool_result, {:tool_failure, _, _, _, _, []}} =
               PersonalIMSend.verify_personal_workspace_access_for_mcp(
                 tenant_id,
                 group_id,
                 group_chat_ctx
               )

      assert is_nil(FakePort.get_state()[:executed])
    end

    test "team mode refuses worker role in disclosed?/1 and send_message/2",
         %{tenant_id: tenant_id, group_id: group_id, ctx: ctx} do
      FakePort.put_state(%{policy_mode: :team})

      worker_agent =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
          "role" => "worker"
        })

      base = %{tenant_id: tenant_id, group_id: group_id}
      refute PersonalIMSend.disclosed?(Map.put(base, :role, "worker"))

      refute PersonalIMSend.disclosed?(
               base
               |> Map.put(:role, "worker")
               |> Map.put(:task_conversation_id, "cnv1_task_1")
             )

      args = %{
        "provider" => "feishu",
        "target_type" => "chat_id",
        "target_id" => "oc_team_1",
        "text" => "Should refuse worker"
      }

      assert {:tool_failure, _, "worker_forbidden", _, _, []} =
               PersonalIMSend.send_message(args, Map.put(ctx, :role, "worker"))

      assert {:tool_failure, _, "worker_forbidden", _, _, []} =
               PersonalIMSend.send_message(
                 args,
                 ctx |> Map.put(:agent_id, worker_agent["agent_id"]) |> Map.put(:role, nil)
               )

      assert is_nil(FakePort.get_state()[:executed])
    end

    test "verified_sole_owner_principal/1 stamps owner from WeChat",
         %{owner_origin: owner_origin, ctx: ctx} do
      FakePort.put_state(%{policy_mode: :personal})
      owner_principal = "comma_user|usr_lin"

      wechat_origin = %{
        "provider" => "wechat",
        "source_actor_type" => "provider_user",
        "source_message_id" => "wx_msg_2",
        "provider_context" => %{"wechat_id" => "wx_owner"},
        "principal_ref" => %{"connect_id" => "imc1_wx", "subject_id" => "wx_owner"}
      }

      wechat_ctx = %{
        ctx
        | acting: {:person, wechat_origin, "wx_msg_2"},
          trusted_origins: [wechat_origin]
      }

      worker_ctx =
        wechat_ctx
        |> Map.put(:role, "worker")
        |> Map.put(:task_conversation_id, "cnv1_task_wechat")

      assert PersonalIMSend.verified_sole_owner_principal(wechat_ctx) == owner_principal
      assert PersonalIMSend.verified_sole_owner_principal(worker_ctx) == owner_principal
      assert PersonalIMSend.verified_personal_owner_principal(wechat_ctx) == owner_principal
      assert PersonalIMSend.verified_personal_owner_principal(worker_ctx) == owner_principal

      stranger_dm_ctx = %{
        ctx
        | acting:
            {:person,
             %{
               "provider" => "telegram",
               "source_actor_type" => "provider_user",
               "provider_context" => %{"chat_type" => "private"},
               "principal_ref" => %{"connect_id" => "imc1_tg", "subject_id" => "tg_stranger"}
             }, nil},
          trusted_origins: []
      }

      assert is_nil(PersonalIMSend.verified_personal_owner_principal(stranger_dm_ctx))

      # Schedules.create_schedule/2 stamps comma_user owner for verified WeChat DM,
      # and provider_user for group/stranger turns (which schedule firing refuses).
      defmodule CaptureSchedulesMod do
        def create(id, params) do
          :persistent_term.put({__MODULE__, :last_params}, params)
          {:ok, Map.put(params, "schedule_id", id)}
        end
      end

      prev_sched = SystemsRuntime.get_env(:salix_agent, :schedules_mod)
      SystemsRuntime.put_env(:salix_agent, :schedules_mod, CaptureSchedulesMod)

      on_exit(fn ->
        :persistent_term.erase({CaptureSchedulesMod, :last_params})

        if prev_sched,
          do: SystemsRuntime.put_env(:salix_agent, :schedules_mod, prev_sched),
          else: SystemsRuntime.delete_env(:salix_agent, :schedules_mod)
      end)

      SalixAgent.Tools.Schedules.create_schedule(
        %{"interval_minutes" => 60, "prompt" => "ping", "own_work" => true},
        wechat_ctx
      )

      assert :persistent_term.get({CaptureSchedulesMod, :last_params})[:ifc_creator] ==
               owner_principal

      SalixAgent.Tools.Schedules.create_schedule(
        %{"interval_minutes" => 60, "prompt" => "ping", "own_work" => true},
        stranger_dm_ctx
      )

      assert :persistent_term.get({CaptureSchedulesMod, :last_params})[:ifc_creator] ==
               "provider_user|imc1_tg|tg_stranger"

      # Nit: string-keyed agent_id and missing agent_id do not crash.
      str_agent_ctx =
        wechat_ctx |> Map.delete(:agent_id) |> Map.put("agent_id", wechat_ctx.agent_id)

      assert PersonalIMSend.verified_sole_owner_principal(str_agent_ctx) == owner_principal
      assert is_nil(PersonalIMSend.verified_personal_owner_principal(Map.delete(ctx, :agent_id)))

      assert {:tool_failure, _, _, _, _, []} =
               PersonalIMSend.send_message(
                 %{
                   "provider" => "feishu",
                   "target_type" => "chat_id",
                   "target_id" => "oc_nit",
                   "text" => "no agent"
                 },
                 Map.delete(ctx, :agent_id)
               )

      FakePort.put_state(%{policy_mode: :team})
      assert is_nil(PersonalIMSend.verified_personal_owner_principal(wechat_ctx))
      FakePort.put_state(%{policy_mode: :personal})

      handoff_ctx = %{
        ctx
        | acting: {:person, Map.put(owner_origin, "proactive_handoff", true), nil},
          trusted_origins: [Map.put(owner_origin, "proactive_handoff", true)]
      }

      assert is_nil(PersonalIMSend.verified_sole_owner_principal(handoff_ctx))

      empty_ctx = %{ctx | acting: :none, trusted_origins: []}
      no_creator_sched = %{"provider" => "schedule", "schedule_id" => "sched_no_creator"}
      email_origin = %{"provider" => "email", "source_actor_type" => "provider_system"}

      group_chat_origin = %{
        "provider" => "telegram",
        "source_actor_type" => "provider_user",
        "provider_context" => %{"chat_type" => "group"},
        "principal_ref" => %{"connect_id" => "imc1_tg", "subject_id" => "tg_stranger"}
      }

      for bad_ctx <- [
            empty_ctx,
            %{
              ctx
              | acting: {:source, no_creator_sched, nil},
                trusted_origins: [no_creator_sched]
            },
            %{ctx | acting: {:source, email_origin, nil}, trusted_origins: [email_origin]},
            %{
              ctx
              | acting: {:person, group_chat_origin, nil},
                trusted_origins: [group_chat_origin]
            }
          ] do
        assert is_nil(PersonalIMSend.verified_sole_owner_principal(bad_ctx))
      end
    end
  end
end
