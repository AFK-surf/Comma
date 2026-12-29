defmodule SalixAgent.PersonalIMSendTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.Principal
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
    def join_chat(_tenant_id, _group_id, _actor_principal, params) do
      put_state(Map.update(get_state(), :joined, [params], &[params | &1]))
      {:ok, %{"chat_id" => params["chat_id"]}}
    end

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
        "reply_to_message_id" => params["reply_to_message_id"],
        "reply_in_thread" => params["reply_in_thread"] == true,
        "text" => params["text"],
        "attribution_applied" => false,
        "attribution_text" => nil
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

  for provider <- ["feishu", "lark", "slack"] do
    test "#{provider}: sends directly with group-scoped idempotency_key and no confirmation card or content_sha256",
         %{
           group_id: group_id,
           session_id: session_id,
           ctx: ctx
         } do
      FakePort.put_state(%{
        prepare_result: %{"attribution_applied" => true}
      })

      target_id = if unquote(provider) == "slack", do: "C0TEAM1", else: "oc_peer_1"

      args = %{
        "provider" => unquote(provider),
        "target_type" => "chat_id",
        "target_id" => target_id,
        "text" => "Quick update"
      }

      content = PersonalIMSend.send_message(args, ctx)
      decoded = Jason.decode!(content)
      assert decoded["status"] == "sent"
      assert decoded["approval_mode"] == "direct"
      assert decoded["message_id"] == "om_allowlist_1"
      assert decoded["attribution_applied"] == true
      refute Map.has_key?(decoded, "content_sha256")
      assert [executed] = FakePort.get_state()[:executed]
      assert executed["approval_mode"] == "direct"
      assert executed["idempotency_key"] == "#{group_id}:#{session_id}:#{ctx.tool_call_id}"
    end
  end

  test "a message needs text or an image", %{ctx: ctx} do
    args = %{"provider" => "lark", "target_type" => "chat_id", "target_id" => "oc_1"}

    for text <- [%{}, %{"text" => "  "}] do
      assert {:tool_failure, _, "invalid_arguments", "user_reportable", _, []} =
               PersonalIMSend.send_message(Map.merge(args, text), ctx)
    end

    refute FakePort.get_state()[:executed]

    assert %{"status" => "sent"} =
             args
             |> Map.put("image_path", "/chart.png")
             |> PersonalIMSend.send_message(ctx)
             |> Jason.decode!()

    assert [%{"agent_id" => agent_id}] = FakePort.get_state()[:executed]
    assert agent_id == ctx.agent_id
  end

  test "join_chat runs only on the owner's own turn", %{ctx: ctx, home_conv_id: home_conv_id} do
    args = %{"provider" => "lark", "chat_id" => "oc_public"}

    for mode <- [:team, :personal] do
      FakePort.put_state(%{policy_mode: mode})
      stranger = direct_owner_origin("usr_other", home_conv_id)
      foreign = %{ctx | acting: {:person, stranger, nil}, trusted_origins: [stranger]}

      assert {:tool_failure, _, "not_sole_owner", "user_reportable", _, []} =
               PersonalIMSend.join_chat(args, foreign)

      refute FakePort.get_state()[:joined]

      assert %{"status" => "joined", "chat_id" => "oc_public"} =
               args |> PersonalIMSend.join_chat(ctx) |> Jason.decode!()

      assert [^args] = FakePort.get_state()[:joined]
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

  test "sole-owner Router allows owner schedule, loop, task_schedule, same-group agent_task, and mixed batches directly across Feishu, Lark, and Slack",
       %{
         group_id: group_id,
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
       |> Map.put(:source_message_ids, ["schedule:sched_1:1734160000"])},
      {:owner_loop,
       %{
         ctx
         | acting: {:person, loop_origin, nil},
           trusted_origins: [loop_origin]
       }
       |> Map.put(:source_message_ids, ["loop:loop_1:dedup_42"])},
      {:owner_task_schedule,
       %{
         ctx
         | acting: {:person, task_sched_origin, "msg_1"},
           trusted_origins: [task_sched_origin]
       }
       |> Map.put(:source_message_ids, ["msg_1"])},
      {:owner_schedule_plus_owner_agent_task,
       %{
         ctx
         | acting: :none,
           trusted_origins: [sched_origin, agent_task_origin]
       }
       |> Map.put(:source_message_ids, ["schedule:sched_1:1734160000", "msg_task_1"])},
      {:seq_234_owner_chat_plus_agent_task,
       %{
         ctx
         | acting: {:person, owner_origin, "msg_1"},
           trusted_origins: [owner_origin, agent_task_origin]
       }
       |> Map.put(:source_message_ids, ["msg_1", "msg_task_1"])},
      {:pure_same_group_agent_task_report,
       %{
         ctx
         | acting: {:source, system_task_origin, "msg_task_sys_1"},
           trusted_origins: [system_task_origin]
       }
       |> Map.put(:source_message_ids, ["msg_task_sys_1"])}
    ]

    for provider <- ["feishu", "lark", "slack"],
        {case_name, case_ctx} <- cases do
      target_id = if provider == "slack", do: "C0TEAM1", else: "oc_team_1"

      args = %{
        "provider" => provider,
        "target_type" => "chat_id",
        "target_id" => target_id,
        "text" => "Hello from #{case_name}"
      }

      send_ctx = Map.put(case_ctx, :tool_call_id, "tc_send_#{provider}_#{case_name}")

      sent_json = PersonalIMSend.send_message(args, send_ctx)
      sent = Jason.decode!(sent_json)
      assert sent["status"] == "sent", "expected direct send for #{provider}/#{case_name}"
      assert sent["approval_mode"] == "direct"
      assert [_ | _] = FakePort.get_state()[:executed]
    end
  end

  test "adversarial origins are strictly refused with zero sends, and OwnerOrigin G1 stays unchanged",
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
       %{group_id: group_id, ctx: ctx} do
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

      sent = PersonalIMSend.send_message(send_args, fired_ctx) |> Jason.decode!()
      assert sent["status"] == "sent"
      assert sent["approval_mode"] == "direct"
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

      # 2. Disabled capability -> OAuthCredentials.resolve_for_command refuses command injection
      assert {:error, cmd_msg} =
               SalixAgent.OAuthCredentials.resolve_for_command(env.ctx, agent_id, entries)

      assert cmd_msg =~ "organization policy disables personal IM capabilities"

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

    # Team Workspace with disabled: [] still blocks raw IM sends and IM-send-scoped command injection.
    :persistent_term.put({PolicyFakeCftBridge, :mode}, {:disabled, []})

    for {provider, host, write_path, send_scopes} <- [
          {"feishu", "open.feishu.cn", "/open-apis/im/v1/messages",
           ["im:message", "im:message.send_as_user"]},
          {"lark", "open.larksuite.com", "/open-apis/im/v1/messages",
           ["im:message", "im:message.send_as_user"]}
        ] do
      conn_send_id =
        "conn-send-pol-#{provider}-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      :ok =
        SalixStore.OAuth.put(conn_send_id, %{
          "connection_id" => conn_send_id,
          "tenant" => env.tenant_id,
          "provider" => provider,
          "status" => "active",
          "verification_method" => "device_directory_email",
          "access_token" => "u-send-#{provider}",
          "scopes" => send_scopes,
          "expires_at" => SystemsClock.system_time(:millisecond) + 3_600_000
        })

      CmdOAuthStore.put_state(%{
        context: %{tenant: env.tenant_id, group_id: env.group_id},
        bindings: [
          %{
            "binding_id" => "bind-send-#{provider}",
            "group_id" => env.group_id,
            "provider" => provider,
            "alias" => "#{provider}-member",
            "connection_id" => conn_send_id,
            "enabled" => true
          }
        ],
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

      assert_raise RuntimeError, ~r/use personal_im\.send_message instead/, fn ->
        HttpRequest.request(
          %{
            "method" => "POST",
            "url" => "https://#{host}#{write_path}",
            "credential_env" => entries
          },
          env.ctx
        )
      end

      assert {:error, msg} =
               SalixAgent.OAuthCredentials.resolve_for_command(env.ctx, env.ctx.agent_id, entries)

      assert msg =~ "IM send scopes cannot be injected into commands"

      :persistent_term.put({PolicyFakeCftBridge, :mode}, {:disabled, ["im_speak"]})

      assert_raise RuntimeError, ~r/organization policy disables im_speak/, fn ->
        HttpRequest.request(
          %{
            "method" => "POST",
            "url" => "https://#{host}#{write_path}",
            "credential_env" => entries
          },
          env.ctx
        )
      end

      :persistent_term.put({PolicyFakeCftBridge, :mode}, {:disabled, []})
    end

    # Slack Team Workspace enforcement: HTTP writes, files.slack.com POST, commands, and policy unavailability.
    slack_conn_id = "conn-send-pol-slack-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SalixStore.OAuth.put(slack_conn_id, %{
        "connection_id" => slack_conn_id,
        "tenant" => env.tenant_id,
        "provider" => "slack",
        "status" => "active",
        "access_token" => "xoxp-team-send",
        "slack_user_token" => "xoxp-team-send",
        "scopes" => ["channels:read", "chat:write"],
        "expires_at" => SystemsClock.system_time(:millisecond) + 3_600_000
      })

    CmdOAuthStore.put_state(%{
      context: %{tenant: env.tenant_id, group_id: env.group_id},
      bindings: [
        %{
          "binding_id" => "bind-send-slack",
          "group_id" => env.group_id,
          "provider" => "slack",
          "alias" => "slack",
          "connection_id" => slack_conn_id,
          "enabled" => true
        }
      ],
      public_base_url: "https://api.example.com"
    })

    slack_entries = [
      %{
        "env_var" => "SLACK_TOKEN",
        "provider" => "slack",
        "alias" => "slack",
        "value" => "access_token"
      }
    ]

    assert_raise RuntimeError, ~r/only read-only Slack Web API methods are allowed here/, fn ->
      HttpRequest.request(
        %{
          "method" => "POST",
          "url" => "https://slack.com/api/chat.postMessage",
          "credential_env" => slack_entries
        },
        env.ctx
      )
    end

    assert_raise RuntimeError, ~r/only read-only Slack Web API methods are allowed here/, fn ->
      HttpRequest.request(
        %{
          "method" => "POST",
          "url" => "https://files.slack.com/files-pri/T1/f.png",
          "credential_env" => slack_entries
        },
        env.ctx
      )
    end

    assert {:error, slack_cmd_msg} =
             SalixAgent.OAuthCredentials.resolve_for_command(
               env.ctx,
               env.ctx.agent_id,
               slack_entries
             )

    assert slack_cmd_msg =~ "write scopes cannot be injected into commands"

    :persistent_term.put({PolicyFakeCftBridge, :mode}, {:disabled, ["im_speak"]})

    assert_raise RuntimeError, ~r/organization policy disables im_speak/, fn ->
      HttpRequest.request(
        %{
          "method" => "POST",
          "url" => "https://slack.com/api/chat.postMessage",
          "credential_env" => slack_entries
        },
        env.ctx
      )
    end

    :persistent_term.put({PolicyFakeCftBridge, :mode}, :unavailable)

    assert_raise RuntimeError, ~r/unavailable.*fail-closed/, fn ->
      HttpRequest.request(
        %{
          "method" => "GET",
          "url" => "https://slack.com/api/conversations.history",
          "credential_env" => slack_entries
        },
        env.ctx
      )
    end

    assert {:error, slack_unavail_msg} =
             SalixAgent.OAuthCredentials.resolve_for_command(
               env.ctx,
               env.ctx.agent_id,
               slack_entries
             )

    assert slack_unavail_msg =~ "unavailable"
  end

  describe "Phase 3C: Slack xoxp- 2A host binding and personal IM send errors" do
    test "web.http_request blocks Slack non-official hosts and plain HTTP", env do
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

    test "P1-2: direct execution binary error returns personal_im_send_failed instead of invalid_arguments",
         env do
      FakePort.put_state(%{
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
      FakePort.put_state(%{policy_mode: :personal})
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
         %{group_id: group_id, owner_origin: owner_origin, ctx: ctx} do
      FakePort.put_state(%{policy_mode: :personal})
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
        %{
          "run_at" => "2026-12-28T10:10:00Z",
          "prompt" => "ping",
          "own_work" => true,
          "dedupe_key" => "checkback:wechat:1"
        },
        wechat_ctx
      )

      assert :persistent_term.get({CaptureSchedulesMod, :last_params})[:ifc_creator] ==
               owner_principal

      SalixAgent.Tools.Schedules.create_schedule(
        %{
          "run_at" => "2026-12-28T10:10:00Z",
          "prompt" => "ping",
          "own_work" => true,
          "dedupe_key" => "checkback:tg:1"
        },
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
