defmodule CommaWeb.ChannelBridgeWorkspaceDecisionsTest do
  @moduledoc """
  Verifies `ChannelBridge` stateless per-frame `metadata["project_knowledge"]`
  injection from `SalixAgent.WorkspaceDecisionsContext`:
  - `dedupe_id` (`frame["id"]`) is invariant to `project_knowledge` presence/content
  - active decisions are attached on every frame (surviving station compaction)
  - empty or resolved decisions omit `metadata["project_knowledge"]`
  """
  use SystemsClock.Case, async: false

  alias Comma.Ports.CmftControl.Cache
  alias CommaWeb.ChannelBridge

  defmodule FakeCmftControl do
    def active_cmft_group_ids do
      cfg = SystemsRuntime.get_env(:comma_web, :cb_decisions_cfg)
      {:ok, MapSet.new([cfg.gid])}
    end

    def resolve_cmft_project(gid) do
      cfg = SystemsRuntime.get_env(:comma_web, :cb_decisions_cfg)

      {:ok,
       {:cmft,
        %{
          project_id: cfg.project_id,
          project_name: "Test Swarm",
          org_id: "org_cb_dec",
          salix_group_id: gid,
          salix_tenant_id: cfg.tid,
          execution_mode: "cmft",
          cmft_config: %{},
          mcp_revision: 1,
          cmft_workspace_device_id: "dev_cb_dec",
          cmft_workspace_mode: "full",
          router_agent_id: cfg.router_id
        }}}
    end

    def record_channel_thread(_key, _pid, _gid, _attrs), do: :ok
  end

  defmodule FakeAgentControl do
    def get_record(agent_id) do
      records = SystemsRuntime.get_env(:comma_web, :cb_decisions_agent_records, %{})

      case Map.fetch(records, agent_id) do
        {:ok, record} -> {:ok, record}
        :error -> {:error, :not_found}
      end
    end
  end

  defmodule FakeScope do
    @behaviour SalixAgent.Ports.WorkspaceKnowledgeScope

    @impl true
    def resolve_workspace_knowledge_scope(tid, gid, _aid) do
      cfg = SystemsRuntime.get_env(:comma_web, :cb_decisions_cfg)

      if SystemsRuntime.get_env(:salix_agent, :cb_decisions_scope, :ok) == :ok and
           (cfg && tid == cfg.tid) and gid == cfg.gid,
         do: {:ok, %{project_id: cfg.project_id, agent_id: "bft_agent_cb"}},
         else: :none
    end

    @impl true
    def resolve_workspace_knowledge_read_scope(tid, gid) do
      cfg = SystemsRuntime.get_env(:comma_web, :cb_decisions_cfg)

      if SystemsRuntime.get_env(:salix_agent, :cb_decisions_scope, :ok) == :ok and
           (cfg && tid == cfg.tid) and gid == cfg.gid,
         do: {:ok, %{project_id: cfg.project_id}},
         else: :none
    end
  end

  defmodule FakeStore do
    def list_active_context("prj_cb_dec_1", _opts),
      do: SystemsRuntime.get_env(:salix_agent, :cb_decisions_answer, {:ok, []})
  end

  defmodule CaptureWorkspace do
    def get_device(_tenant, group, _device_id) do
      {:ok,
       %{
         "status" => "connected",
         "connector_run_id" => "run-cb-dec",
         "group_id" => group,
         "meta" => %{
           "device_kind" => "stillfail",
           "capabilities" => %{"cmft_v2" => 1, "session_scoped_mcp" => 1}
         }
       }}
    end

    def request(_run_id, "cmft.dispatch", params, _opts) do
      if pid = SystemsRuntime.get_env(:comma_web, :cb_decisions_test_pid) do
        send(pid, {:dispatched_frame, params})
      end

      {:ok, %{"ok" => true, "chat_key" => "chat-" <> params["id"]}}
    end
  end

  defmodule FakeReflectionWakeGate do
    @behaviour SalixIM.Ports.ReflectionLoopWake

    @impl true
    def wake(_group, _cadence), do: {:deliver, "Scheduled reflection wake"}
  end

  @envs [
    {:comma_core, :cmft_control_target_mod},
    {:comma_core, :cmft_control_bft_repo},
    {:comma_web, :cmft_device_registry},
    {:comma_web, :cmft_connector},
    {:comma_web, :cmft_agent_control},
    {:comma_web, :cb_decisions_agent_records},
    {:comma_web, :cb_decisions_test_pid},
    {:comma_web, :cb_decisions_cfg},
    {:salix_agent, :workspace_knowledge_scope},
    {:salix_agent, :workspace_decisions_store},
    {:salix_agent, :cb_decisions_scope},
    {:salix_agent, :cb_decisions_answer},
    {:salix_agent, :group_context_mod},
    {:salix_im, :proactive_reflection_wake_gate}
  ]

  setup do
    saved = Map.new(@envs, fn {app, key} -> {{app, key}, SystemsRuntime.get_env(app, key)} end)

    tid = SalixStore.Ids.new_tenant_id()
    gid = SalixStore.Ids.new_group_id(tid)
    router_id = SalixStore.Ids.new_agent_id(gid)
    cfg = %{tid: tid, gid: gid, router_id: router_id, project_id: "prj_cb_dec_1"}

    SystemsRuntime.put_env(:comma_core, :cmft_control_target_mod, FakeCmftControl)
    SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, Comma.TaskSupervisor)
    SystemsRuntime.put_env(:comma_web, :cmft_device_registry, CaptureWorkspace)
    SystemsRuntime.put_env(:comma_web, :cmft_connector, CaptureWorkspace)
    SystemsRuntime.put_env(:comma_web, :cmft_agent_control, FakeAgentControl)
    SystemsRuntime.put_env(:comma_web, :cb_decisions_agent_records, %{})
    SystemsRuntime.put_env(:comma_web, :cb_decisions_test_pid, self())
    SystemsRuntime.put_env(:comma_web, :cb_decisions_cfg, cfg)
    SystemsRuntime.put_env(:salix_agent, :workspace_knowledge_scope, FakeScope)
    SystemsRuntime.put_env(:salix_agent, :workspace_decisions_store, FakeStore)
    SystemsRuntime.put_env(:salix_agent, :cb_decisions_scope, :ok)
    SystemsRuntime.put_env(:salix_agent, :cb_decisions_answer, {:ok, []})
    Cache.reset_all()

    on_exit(fn ->
      Cache.reset_all()

      Enum.each(saved, fn
        {{app, key}, nil} -> SystemsRuntime.delete_env(app, key)
        {{app, key}, value} -> SystemsRuntime.put_env(app, key, value)
      end)
    end)

    {:ok, cfg}
  end

  test "injects stateless project_knowledge per frame without altering dedupe_id and omits when empty",
       %{router_id: router_id} do
    entry = %{
      source_message_id: "src_1",
      payload: %{
        session_id: "ses1_cb_dec",
        kind: "user",
        text: "Draft weekly comparison",
        conversation_id: "conv_1"
      }
    }

    # 1. Confirmed empty workspace (raw rows == []) -> explicit cleared notice, record baseline dedupe_id.
    frame0 = dispatch_frame(router_id, entry)
    empty_signal = frame0["metadata"]["project_knowledge"]
    assert is_binary(empty_signal) and empty_signal != ""
    baseline_dedupe_id = frame0["id"]

    # 2. Active decision added -> injected into metadata["project_knowledge"], same dedupe_id.
    set_decisions([
      %{
        entry_id: "dec_1",
        kind: "decision",
        updated_at: 100,
        payload: %{
          "subject" => "Comparison format",
          "value" => "Always use markdown tables",
          "source_refs" => []
        }
      }
    ])

    frame1 = dispatch_frame(router_id, entry)
    assert frame1["id"] == baseline_dedupe_id

    assert frame1["metadata"]["project_knowledge"] =~
             "- Comparison format: Always use markdown tables"

    # 3. Subsequent frame with same active decision -> still attached (stateless, compaction-safe).
    frame2 = dispatch_frame(router_id, entry)
    assert frame2["id"] == baseline_dedupe_id
    assert frame2["metadata"]["project_knowledge"] == frame1["metadata"]["project_knowledge"]

    # 4. All decisions resolved (raw rows == []) -> explicit cleared signal again, still same dedupe_id.
    set_decisions([])
    frame3 = dispatch_frame(router_id, entry)
    assert frame3["id"] == baseline_dedupe_id
    assert frame3["metadata"]["project_knowledge"] == empty_signal
    refute frame3["metadata"]["project_knowledge"] =~ "Comparison format"
  end

  test "ordinary worker receives project_knowledge; restricted/inspector workers, out-of-scope, and store errors omit it",
       %{gid: gid, router_id: router_id} do
    set_decisions([
      %{
        entry_id: "dec_1",
        kind: "decision",
        updated_at: 100,
        payload: %{
          "subject" => "Comparison format",
          "value" => "Always use markdown tables",
          "source_refs" => []
        }
      }
    ])

    ordinary_worker = SalixStore.Ids.new_agent_id(gid)
    cross_swarm_worker = SalixStore.Ids.new_agent_id(gid)
    inspector_worker = SalixStore.Ids.new_agent_id(gid)

    SystemsRuntime.put_env(:comma_web, :cb_decisions_agent_records, %{
      ordinary_worker => %{
        "role" => "worker",
        "group_id" => gid,
        "name" => "Ordinary Worker",
        "purpose" => nil
      },
      cross_swarm_worker => %{
        "role" => "worker",
        "group_id" => gid,
        "name" => "Cross Swarm Worker",
        "purpose" => "cross_swarm_ask_worker"
      },
      inspector_worker => %{
        "role" => "worker",
        "group_id" => gid,
        "name" => "Inspector Worker",
        "purpose" => nil,
        "inspector_policy" => %{"mode" => "read_only"}
      }
    })

    entry = %{
      source_message_id: "src_worker_1",
      payload: %{
        session_id: "ses1_cb_worker",
        kind: "user",
        text: "Check comparison",
        conversation_id: "conv_w1"
      }
    }

    # 1. Ordinary standard worker gets project_knowledge.
    ordinary_frame = dispatch_frame(ordinary_worker, entry)

    assert ordinary_frame["metadata"]["project_knowledge"] =~
             "- Comparison format: Always use markdown tables"

    # 2. Restricted worker (cross_swarm_ask_worker) and inspector worker omit project_knowledge.
    restricted_frame = dispatch_frame(cross_swarm_worker, entry)
    refute Map.has_key?(restricted_frame["metadata"], "project_knowledge")

    inspector_frame = dispatch_frame(inspector_worker, entry)
    refute Map.has_key?(inspector_frame["metadata"], "project_knowledge")

    # 3. Non-standard / :none scope omits project_knowledge.
    SystemsRuntime.put_env(:salix_agent, :cb_decisions_scope, :none)
    none_scope_frame = dispatch_frame(router_id, entry)
    refute Map.has_key?(none_scope_frame["metadata"], "project_knowledge")

    # 4. Store unavailable fails open and omits project_knowledge.
    SystemsRuntime.put_env(:salix_agent, :cb_decisions_scope, :ok)
    SystemsRuntime.put_env(:salix_agent, :cb_decisions_answer, {:error, :unavailable})
    unavailable_frame = dispatch_frame(router_id, entry)
    refute Map.has_key?(unavailable_frame["metadata"], "project_knowledge")
  end

  test "preset reflection delivery_record -> materialize_agent -> ChannelBridge sets Worker metadata.min_tier=high; ordinary, invalid, and Router omit it",
       %{gid: gid, router_id: router_id} do
    worker_id = SalixStore.Ids.new_agent_id(gid)

    SystemsRuntime.put_env(
      :comma_web,
      :cb_decisions_agent_records,
      Map.merge(SystemsRuntime.get_env(:comma_web, :cb_decisions_agent_records, %{}), %{
        worker_id => %{
          "role" => "worker",
          "group_id" => gid,
          "name" => "Reflection Worker",
          "purpose" => nil
        }
      })
    )

    now = SystemsClock.system_time(:millisecond)

    for {label, reflection_meta} <- [
          {"2h", %{"preset" => true, "cadence" => "2h"}},
          {"daily", %{"preset" => true, "cadence" => "daily"}},
          {"preset_only", %{"preset" => true}}
        ] do
      conv_id = SalixStore.Ids.new_conversation_id()
      sess_id = SalixStore.Ids.new_session_id()
      msg_id = SalixStore.Ids.new_message_id()

      conversation = %{
        "agent_group_id" => gid,
        "conversation_id" => conv_id,
        "kind" => "agent_task",
        "title" => "Preset reflection (#{label})",
        "status" => "active",
        "metadata" => %{"proactive_reflection" => reflection_meta}
      }

      message = %{
        "message_id" => msg_id,
        "seq" => 1,
        "participant_id" => SalixStore.Ids.new_participant_id(),
        "actor_type" => "agent",
        "content" => [%{"type" => "text", "text" => "Run reflection"}],
        "created_at" => now
      }

      participant = %{
        "participant_id" => SalixStore.Ids.new_participant_id(),
        "actor_type" => "agent",
        "agent_id" => worker_id,
        "role_label" => "worker",
        "payload" => %{"session_id" => sess_id}
      }

      rec =
        SalixIM.ConversationMessage.delivery_record(conversation, message, participant, now)
        |> Map.put("participant_agent_id", worker_id)

      {:ok, _agent_id, payload, _opts} =
        SalixIM.ConversationDelivery.materialize_agent(rec)

      assert payload.trusted_origin["min_tier"] == "high"

      entry = %{
        source_message_id: "src_preset_#{label}",
        payload:
          payload
          |> Map.put(:session_id, sess_id)
          |> Map.put(:conversation_id, conv_id)
      }

      frame = dispatch_frame(worker_id, entry)
      assert frame["metadata"]["min_tier"] == "high"
      refute Map.has_key?(frame["metadata"]["trusted_origin"], "min_tier")
    end

    # Non-preset / ordinary Task through delivery_record omits min_tier.
    ord_conv_id = SalixStore.Ids.new_conversation_id()
    ord_sess_id = SalixStore.Ids.new_session_id()

    ord_rec =
      SalixIM.ConversationMessage.delivery_record(
        %{
          "agent_group_id" => gid,
          "conversation_id" => ord_conv_id,
          "kind" => "agent_task",
          "title" => "Ordinary task",
          "status" => "active",
          "metadata" => %{"proactive_reflection" => %{"preset" => false, "cadence" => "2h"}}
        },
        %{
          "message_id" => SalixStore.Ids.new_message_id(),
          "seq" => 1,
          "participant_id" => SalixStore.Ids.new_participant_id(),
          "actor_type" => "agent",
          "content" => [%{"type" => "text", "text" => "Do work"}],
          "created_at" => now
        },
        %{
          "participant_id" => SalixStore.Ids.new_participant_id(),
          "actor_type" => "agent",
          "agent_id" => worker_id,
          "role_label" => "worker",
          "payload" => %{"session_id" => ord_sess_id}
        },
        now
      )
      |> Map.put("participant_agent_id", worker_id)

    {:ok, _agent_id, ordinary_payload, _opts} =
      SalixIM.ConversationDelivery.materialize_agent(ord_rec)

    refute Map.has_key?(ordinary_payload.trusted_origin, "min_tier")

    ordinary_frame =
      dispatch_frame(worker_id, %{
        source_message_id: "src_ordinary",
        payload:
          ordinary_payload
          |> Map.put(:session_id, ord_sess_id)
          |> Map.put(:conversation_id, ord_conv_id)
      })

    refute Map.has_key?(ordinary_frame["metadata"], "min_tier")
    refute Map.has_key?(ordinary_frame["metadata"]["trusted_origin"], "min_tier")

    # Invalid min_tier values on Worker frames are dropped and stripped from trusted_origin.
    for {bad_tier, idx} <- Enum.with_index(["ultra", 123]) do
      bad_frame =
        dispatch_frame(worker_id, %{
          source_message_id: "src_worker_bad_tier_#{idx}",
          payload: %{
            session_id: "ses1_worker_bad_tier_#{idx}",
            kind: "user",
            text: "Worker ping",
            conversation_id: "cnv1_worker_bad_tier",
            trusted_origin: %{"provider" => "internal", "min_tier" => bad_tier}
          }
        })

      refute Map.has_key?(bad_frame["metadata"], "min_tier")
      refute Map.has_key?(bad_frame["metadata"]["trusted_origin"], "min_tier")
    end

    # Router frames never carry metadata.min_tier and still strip trusted_origin.min_tier.
    router_frame =
      dispatch_frame(router_id, %{
        source_message_id: "src_router_tier",
        payload: %{
          session_id: "ses1_router_tier",
          kind: "user",
          text: "Router ping",
          conversation_id: "cnv1_router",
          trusted_origin: %{"provider" => "internal", "min_tier" => "high"}
        }
      })

    refute Map.has_key?(router_frame["metadata"], "min_tier")
    refute Map.has_key?(router_frame["metadata"]["trusted_origin"], "min_tier")
  end

  test "ConversationActor task_loop_wake forwards min_tier=high only for preset reflection tasks",
       %{tid: tid, gid: gid, router_id: router_id} do
    SalixStore.RepoTestSetup.ensure!()
    start_supervised!(SalixStore.S3.Fake)
    SalixAgent.TestSupport.configure_control_fixtures!()
    old_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    on_exit(fn ->
      SalixIM.TestSupport.Fleet.stop_all!()
      SystemsRuntime.put_env(:salix_store, :s3_backend, old_s3)
    end)

    worker_id = SalixStore.Ids.new_agent_id(gid)

    SalixAgent.TestSupport.create_control_group!(gid, %{"name" => "Scheduled MinTier"})

    SalixAgent.TestSupport.create_control_agent!(router_id, %{
      "tenant_id" => tid,
      "group_id" => gid,
      "name" => "Router",
      "role" => "router"
    })

    SalixAgent.TestSupport.create_control_agent!(worker_id, %{
      "tenant_id" => tid,
      "group_id" => gid,
      "name" => "Scheduled Worker",
      "role" => "worker"
    })

    {:ok, _group} =
      SalixStore.CasRecord.update(SalixStore.Keys.ctl_group(gid), fn group ->
        Map.put(group, "router_agent_id", router_id)
      end)

    SystemsRuntime.put_env(:salix_im, :proactive_reflection_wake_gate, FakeReflectionWakeGate)

    SystemsRuntime.put_env(
      :comma_web,
      :cb_decisions_agent_records,
      Map.merge(SystemsRuntime.get_env(:comma_web, :cb_decisions_agent_records, %{}), %{
        worker_id => %{
          "role" => "worker",
          "group_id" => gid,
          "name" => "Scheduled Worker",
          "purpose" => nil
        }
      })
    )

    create_task_and_wake = fn title, metadata, loop_id, source_id ->
      SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

      {:ok, task_conv} =
        SalixIM.ConversationInput.create_group_conversation(gid, %{
          "kind" => "agent_task",
          "title" => title,
          "metadata" => metadata,
          "participants" => [
            %{
              "actor_type" => "agent",
              "agent_id" => router_id,
              "role_label" => "delegator",
              "state" => "active",
              "notification_filter" => %{"messages" => "all", "statuses" => "none"}
            },
            %{
              "actor_type" => "agent",
              "agent_id" => worker_id,
              "role_label" => "worker",
              "state" => "active",
              "notification_filter" => %{"messages" => "all", "statuses" => "none"}
            }
          ]
        })

      task_id = task_conv["conversation_id"]

      {:ok, %{"participants" => participants}} =
        SalixIM.Conversations.list_group_conversation_participants(gid, task_id, limit: 10)

      worker_session_id =
        participants
        |> Enum.find(&(&1["agent_id"] == worker_id))
        |> get_in(["payload", "session_id"])

      # Reload ConversationActor from persisted store so init/1 hydrates preset_reflection?.
      SalixIM.TestSupport.Fleet.stop_all!()

      assert {:ok, :created} =
               SalixIM.ConversationServer.task_loop_wake(
                 gid,
                 task_id,
                 %{
                   "id" => loop_id,
                   "loop_id" => loop_id,
                   "agent_id" => worker_id,
                   "session_id" => worker_session_id
                 },
                 %{content: "Scheduled wake"},
                 source_id
               )

      {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(gid, task_id)
      wake_msg = List.last(messages)
      agent_input = wake_msg["agent_input"]
      assert is_map(agent_input)

      origin = agent_input["trusted_origin"] || agent_input[:trusted_origin]
      content = agent_input["content"] || agent_input[:content]

      SalixIM.TestSupport.Fleet.stop_all!()

      frame =
        dispatch_frame(
          worker_id,
          %{
            source_message_id: source_id,
            payload: %{
              session_id: worker_session_id,
              conversation_id: task_id,
              kind: "user",
              text: content,
              trusted_origin: origin
            }
          },
          dispatch_budget_ms: 20_000
        )

      {origin, frame}
    end

    {preset_origin, preset_frame} =
      create_task_and_wake.(
        "Preset 2h Reflection",
        %{"proactive_reflection" => %{"preset" => true, "cadence" => "2h"}},
        "lop_preset_min_tier",
        "loop:lop_preset_min_tier:run-1"
      )

    assert preset_origin["min_tier"] == "high"
    assert preset_frame["metadata"]["min_tier"] == "high"
    refute Map.has_key?(preset_frame["metadata"]["trusted_origin"], "min_tier")

    {ordinary_origin, ordinary_frame} =
      create_task_and_wake.(
        "Ordinary Loop Task",
        %{},
        "lop_ordinary_min_tier",
        "loop:lop_ordinary_min_tier:run-1"
      )

    refute Map.has_key?(ordinary_origin, "min_tier")
    refute Map.has_key?(ordinary_frame["metadata"], "min_tier")
    refute Map.has_key?(ordinary_frame["metadata"]["trusted_origin"], "min_tier")
  end

  defp dispatch_frame(router_id, entry, extra_opts \\ []) do
    opts =
      Keyword.merge(
        [online_station_ids: [], queue_on_transient: false],
        extra_opts
      )

    assert {:cmft_forward, fun} =
             ChannelBridge.maybe_dispatch_staged_delivery(router_id, entry, opts)

    assert {:ok, _ack} = fun.()
    source_id = entry.source_message_id

    assert_received {:dispatched_frame,
                     %{"metadata" => %{"source_message_id" => ^source_id}} = frame}

    frame
  end

  defp set_decisions(rows),
    do: SystemsRuntime.put_env(:salix_agent, :cb_decisions_answer, {:ok, rows})
end
