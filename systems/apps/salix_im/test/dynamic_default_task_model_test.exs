defmodule SalixIM.DynamicDefaultTaskModelTest do
  @moduledoc """
  Covers dynamic `default_task_model` across Task creation/switching,
  `session_model_explicit` marking, zero-migration in-place unfreeze of legacy
  frozen Loops/scheduled Tasks on wake, and `AgentModelLabel` /
  `TaskCardProjection` fallback alignment.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{AccountPool, InternalSession, InternalSessionStore, TaskModel}

  alias SalixIM.{
    AgentDeliveryPayload,
    AgentModelLabel,
    ConversationServer,
    ConversationSource,
    Conversations,
    TaskCardProjection,
    TaskConversationInput,
    TaskModelSelection,
    TaskRun
  }

  alias SalixStore.{Ids, S3}

  @claude %{"kind" => "catalog", "model" => "claude-opus-5", "allow_paid" => true}
  @codex %{"kind" => "catalog", "model" => "gpt-5.5", "allow_paid" => true}
  @luna %{"kind" => "catalog", "model" => "gpt-6-luna", "allow_paid" => true}
  @platform %{"kind" => "platform", "tier" => "worker"}

  defmodule CapturingLLM do
    @moduledoc false
    @behaviour SalixAgent.LLM

    @impl true
    def complete(_messages, _tools), do: {:final, "done"}

    @impl true
    def complete(_messages, _tools, _llm_opts), do: {:final, "done"}

    @impl true
    def complete_stream(_messages, _tools, _on_delta), do: record([])

    @impl true
    def complete_stream(_messages, _tools, _on_delta, llm_opts), do: record(llm_opts)

    defp record(opts) do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}, nil) do
        pid when is_pid(pid) ->
          SystemsRuntime.Proc.send(pid, {:llm_called, Map.new(opts)})

        _ ->
          :ok
      end

      {:assistant, "done",
       [
         %{
           id: "end-#{SystemsRuntime.Proc.unique_integer([:positive])}",
           name: "end_turn",
           args: %{"outcome" => "done"}
         }
       ]}
    end
  end

  defmodule StubTaskCreate do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskCreate

    @impl true
    def create_task_conversation(_group_id, _delegator, _target, _attrs), do: {:ok, %{}}

    @impl true
    def session_model(_scope, choice), do: {:ok, choice}

    @impl true
    def default_task_model(scope) do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :product_default}, {:ok, nil}) do
        fun when is_function(fun, 1) -> fun.(scope)
        val -> val
      end
    end

    @impl true
    def voice_cua_task_model(_scope) do
      {:ok, %{"kind" => "catalog", "model" => "gpt-6.1-terra", "reasoning_effort" => "low"}}
    end

    @impl true
    def platform_routing do
      SystemsRuntime.PersistentTerm.get({__MODULE__, :platform_routing}, nil)
    end

    @impl true
    def govern_platform_routing(_group, policy), do: policy

    @impl true
    def select_model(_context, _policy, _content) do
      if pid = SystemsRuntime.PersistentTerm.get({__MODULE__, :select_observer}, nil) do
        SystemsRuntime.Proc.send(pid, :select_model_called)
      end

      {:ok, %{"kind" => "catalog", "model" => "gpt-6-luna", "allow_paid" => true},
       %{"policy_mode" => "routes", "decision_source" => "routes"}}
    end
  end

  defmodule StubAgentPorts do
    @moduledoc false
    @behaviour SalixAgent.AgentManagement.Ports

    def project_id(_scope), do: {:error, :target_not_found}

    def internal_worker(_scope, model, create),
      do: SalixAgent.AgentManagement.Ports.default_internal_worker(model, create)

    def user_context(_scope), do: {:ok, SalixAgent.AgentManagement.Ports.no_user_context()}

    def session_model(scope, choice),
      do: SalixAgent.AgentManagement.Ports.default_session_model(scope, choice)

    def model_filter(_scope), do: SalixAgent.AgentManagement.Ports.no_model_filter()
    def task_worker(scope), do: SalixAgent.TaskAgent.ensure(scope)

    def default_task_model(scope), do: StubTaskCreate.default_task_model(scope)

    def govern_model(scope, choice, context) do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :govern_model}, nil) do
        fun when is_function(fun, 3) -> fun.(scope, choice, context)
        _ -> {:ok, choice}
      end
    end
  end

  defmodule StubStations do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskStations

    @impl true
    def invite(_invitation), do: {:ok, "ember:c-1"}
    @impl true
    def joined(_joined), do: :ok
    @impl true
    def sessions(_group_id, _conversation_id), do: {:ok, %{}}
    @impl true
    def moved(_move), do: :ok
    @impl true
    def task_status(_group_id, _conversation_id, _status), do: :ok

    def appended(_group_id, _message), do: :ok
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixAgent.TestSupport.reset_session_work!()

    settings = [
      {:salix_store, :s3_backend},
      {:salix_agent, :llm},
      {:salix_agent, :llm_resolver},
      {:salix_agent, :agent_management_ports},
      {:salix_im, :task_create_mod},
      {:salix_im, :task_stations_mod},
      {:salix_im, :agent_delivery_mod},
      {:salix_im, :session_activity_mod}
    ]

    previous = for {app, key} <- settings, do: {app, key, SystemsRuntime.fetch_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    if SystemsRuntime.Proc.whereis(S3.Fake), do: S3.Fake.reset(), else: start_supervised!(S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :llm, CapturingLLM)
    SystemsRuntime.put_env(:salix_agent, :llm_resolver, Salix.Bindings.AgentLlmResolver)
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, StubAgentPorts)
    SystemsRuntime.put_env(:salix_im, :task_create_mod, StubTaskCreate)
    SystemsRuntime.put_env(:salix_im, :task_stations_mod, StubStations)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.NoopAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :session_activity_mod, SalixIM.TestSupport.SessionActivity)

    SystemsRuntime.PersistentTerm.put({CapturingLLM, :owner}, SystemsRuntime.Proc.self())
    SystemsRuntime.PersistentTerm.put({StubTaskCreate, :product_default}, {:ok, nil})
    SystemsRuntime.PersistentTerm.erase({StubTaskCreate, :platform_routing})
    SystemsRuntime.PersistentTerm.erase({StubTaskCreate, :select_observer})
    SystemsRuntime.PersistentTerm.erase({StubAgentPorts, :govern_model})

    SalixAgent.TestSupport.configure_platform_models!()

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant)
    task_agent_id = SalixAgent.TaskAgent.id(group_id)
    router_id = Ids.new_agent_id(group_id)

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "name" => "Dynamic IM Group",
      "tenant_id" => tenant,
      "router_agent_id" => router_id,
      "task_agent_id" => task_agent_id
    })

    {:ok, _} =
      AccountPool.create(tenant, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-dynamic-im-0123456789abcdef"
      })

    router =
      SalixAgent.TestSupport.create_control_agent!(router_id, %{
        tenant_id: tenant,
        group_id: group_id,
        role: "router"
      })

    worker =
      SalixAgent.TestSupport.create_control_agent!(task_agent_id, %{
        tenant_id: tenant,
        group_id: group_id,
        role: "worker"
      })

    on_exit(fn ->
      SalixIM.TestSupport.Fleet.stop_all!()
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.PersistentTerm.erase({CapturingLLM, :owner})
      SystemsRuntime.PersistentTerm.erase({StubTaskCreate, :product_default})
      SystemsRuntime.PersistentTerm.erase({StubTaskCreate, :platform_routing})
      SystemsRuntime.PersistentTerm.erase({StubTaskCreate, :select_observer})
      SystemsRuntime.PersistentTerm.erase({StubAgentPorts, :govern_model})

      for {app, key, value} <- previous do
        case value do
          {:ok, val} -> SystemsRuntime.put_env(app, key, val)
          :error -> SystemsRuntime.delete_env(app, key)
        end
      end
    end)

    {:ok,
     tenant: tenant,
     group_id: group_id,
     router: router,
     router_id: router_id,
     worker: worker,
     worker_id: task_agent_id}
  end

  test "new Tasks without explicit model (ordinary, multi-session, Slack thread, TaskRun switch) leave session_model nil",
       %{tenant: tenant, group_id: group_id, router_id: router_id, worker_id: worker_id} do
    assert {:ok, _} = TaskModel.put(tenant, group_id, @claude)

    # 1. Ordinary Task
    ordinary_id = create_task!(group_id, router_id, worker_id, %{})
    ordinary_worker = primary_worker!(group_id, ordinary_id, worker_id)
    assert ordinary_worker["payload"]["session_model"] == nil
    refute Map.has_key?(ordinary_worker["payload"], "session_model_explicit")

    # 2. Multi-session Task (primary + secondary slots)
    multi_id =
      create_task!(group_id, router_id, worker_id, %{
        "sessions" => [
          %{"slot" => "lead", "label" => "Lead", "primary" => true},
          %{"slot" => "reviewer", "label" => "Reviewer", "primary" => false}
        ]
      })

    {:ok, %{"participants" => multi_parts}} =
      Conversations.list_group_conversation_participants(group_id, multi_id)

    worker_parts = Enum.filter(multi_parts, &(&1["role_label"] == "worker"))
    assert length(worker_parts) == 2

    for part <- worker_parts do
      assert part["payload"]["session_model"] == nil
      refute Map.has_key?(part["payload"], "session_model_explicit")
    end

    # 3. Slack bound thread Task (`ensure_with_id` without explicit model)
    slack_conv_id = Ids.new_conversation_id()

    assert {:ok, _} =
             TaskConversationInput.ensure_with_id(
               group_id,
               slack_conv_id,
               worker_id,
               %{
                 "title" => "Slack Thread Task",
                 "command" => "Follow up",
                 "created_at" => SystemsClock.system_time(:millisecond)
               }
             )

    slack_worker = primary_worker!(group_id, slack_conv_id, worker_id)
    assert slack_worker["payload"]["session_model"] == nil
    refute Map.has_key?(slack_worker["payload"], "session_model_explicit")

    # 4. TaskRun switch into Salix with model: nil
    explicit_id =
      create_task!(group_id, router_id, worker_id, %{"session_model" => @codex})

    explicit_worker = primary_worker!(group_id, explicit_id, worker_id)
    assert explicit_worker["payload"]["session_model"] == @codex
    assert explicit_worker["payload"]["session_model_explicit"] == true

    assert {:ok, _} =
             TaskRun.switch(
               group_id,
               explicit_id,
               %{"runs_on" => %{"kind" => "salix"}, "model" => nil},
               "usr_1"
             )

    switched_worker = primary_worker!(group_id, explicit_id, worker_id)
    assert switched_worker["payload"]["session_model"] == nil
    refute Map.has_key?(switched_worker["payload"], "session_model_explicit")

    # 5. AgentDeliveryPayload switching back to session_model: nil strips both keys
    {:ok, group} = SalixIM.GroupDirectory.get_group(group_id)
    {:ok, agent} = SalixIM.GroupDirectory.get_agent(worker_id)

    assert {:ok, cleared_payload} =
             AgentDeliveryPayload.materialize_participant_payload(
               group,
               agent,
               %{"conversation_id" => explicit_id},
               %{
                 "role_label" => "worker",
                 "payload" => %{
                   "session_id" => Ids.new_session_id(),
                   "session_model" => @codex,
                   "session_model_explicit" => true
                 }
               },
               preallocated: true,
               session_model: nil
             )

    refute Map.has_key?(cleared_payload, "session_model")
    refute Map.has_key?(cleared_payload, "session_model_explicit")
  end

  test "explicit overrides (user model, CUA, collaboration, route-table, TaskRun explicit) mark session_model_explicit without polluting ModelChoice",
       %{tenant: tenant, group_id: group_id, router_id: router_id, worker_id: worker_id} do
    assert {:ok, _} = TaskModel.put(tenant, group_id, @claude)

    # 1. Explicit model
    explicit_id = create_task!(group_id, router_id, worker_id, %{"session_model" => @codex})
    w1 = primary_worker!(group_id, explicit_id, worker_id)
    assert w1["payload"]["session_model"] == @codex
    assert w1["payload"]["session_model_explicit"] == true

    # 2. CUA task auto-injected model
    cua_id =
      create_task!(group_id, router_id, worker_id, %{
        "conversation_metadata" => %{"computer_use" => true}
      })

    w2 = primary_worker!(group_id, cua_id, worker_id)
    assert w2["payload"]["session_model"]["model"] == "gpt-6.1-terra"
    assert w2["payload"]["session_model_explicit"] == true

    # 3. Collaborative task locked model (opened by host user, never delegator)
    collab_id =
      create_task!(group_id, router_id, worker_id, %{
        "owner_user_id" => "usr_host",
        "session_model" => @platform,
        "conversation_metadata" => %{"collaboration" => %{"host_user_id" => "usr_host"}},
        "initial_message_attrs" => %{
          "kind" => "message",
          "actor_type" => "user",
          "user_id" => "usr_host",
          "content" => "Work on collaborative task",
          "metadata" => %{"message_type" => "task_command"}
        }
      })

    w3 = primary_worker!(group_id, collab_id, worker_id)
    assert w3["payload"]["session_model"] == @platform
    assert w3["payload"]["session_model_explicit"] == true

    # 4. Route-table selected model
    spec = %{
      "worker_agent_id" => worker_id,
      "conversation" => %{
        "conversation_id" => Ids.new_conversation_id(),
        "metadata" => %{},
        "participants" => [
          %{
            "actor_type" => "agent",
            "agent_id" => worker_id,
            "role_label" => "worker",
            "payload" => %{"session_id" => Ids.new_session_id()}
          }
        ]
      },
      "model_selection" => %{
        "context" => %{"tenant_id" => tenant, "group_id" => group_id},
        "policy" => %{"mode" => "routes"},
        "content" => "Classify me"
      }
    }

    assert {:ok, selected_spec} = TaskModelSelection.select(spec)
    [routed_worker] = selected_spec["conversation"]["participants"]
    assert routed_worker["payload"]["session_model"] == @luna
    assert routed_worker["payload"]["session_model_explicit"] == true

    # 5. TaskRun explicit switch
    assert {:ok, _} =
             TaskRun.switch(
               group_id,
               explicit_id,
               %{"runs_on" => %{"kind" => "salix"}, "model" => @luna},
               "usr_1"
             )

    w5 = primary_worker!(group_id, explicit_id, worker_id)
    assert w5["payload"]["session_model"] == @luna
    assert w5["payload"]["session_model_explicit"] == true
  end

  test "legacy frozen Loop unfreezes atomically on :task_loop_wake and executes that very turn on the latest default_task_model preserving session & context",
       %{tenant: tenant, group_id: group_id, router_id: router_id, worker_id: worker_id} do
    # Create a Task and manually simulate a legacy frozen Loop (unmarked session_model on participant + session).
    task_id = create_task!(group_id, router_id, worker_id, %{})
    worker = primary_worker!(group_id, task_id, worker_id)
    session_id = worker["payload"]["session_id"]

    # Freeze legacy unmarked session_model on participant via store + reload actor.
    freeze_legacy_participant!(group_id, task_id, worker["participant_id"], @claude)

    # Seed existing Session with prior history AND frozen legacy model = @claude,
    # with conversation_sources already at seq 1 so seq 2 (the wake) advances cleanly.
    {:ok, _} =
      SalixAgent.TestSupport.SessionFixture.commit(worker_id, session_id, [
        %{"type" => "session_created", "session_id" => session_id, "model" => @claude},
        %{
          "type" => "delivery",
          "from_queue" => true,
          "session_id" => session_id,
          "message_id" => 1,
          "source_message_id" => "initial-cmd",
          "content" => "earlier loop context"
        },
        %{
          "type" => "assistant",
          "session_id" => session_id,
          "message_id" => 2,
          "content" => "earlier loop reply"
        },
        %{"type" => "ack", "session_id" => session_id, "last_ack_message_id" => 2},
        %{
          "type" => "conversation_source_advance",
          "source" => %{
            "conversation_id" => task_id,
            "participant_id" => worker["participant_id"],
            "generation" => session_id,
            "start_seq" => 0,
            "seq" => 1
          }
        }
      ])

    assert {:ok, before_rev} = InternalSessionStore.read_revision(worker_id, session_id)
    assert InternalSession.get(before_rev.state, :model) == @claude

    # Switch workspace default_task_model to Codex and enable real AgentActor delivery
    # for full end-to-end wake -> InternalSessionActor -> CapturingLLM.
    assert {:ok, _} = TaskModel.put(tenant, group_id, @codex)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, Salix.Bindings.IMAgentDelivery)

    # Trigger :task_loop_wake!
    loop = %{
      "id" => "lop_legacy_unfreeze_1",
      "loop_id" => "lop_legacy_unfreeze_1",
      "agent_id" => worker_id,
      "session_id" => session_id,
      "name" => "legacy-watcher"
    }

    assert {:ok, :created} =
             ConversationServer.task_loop_wake(
               group_id,
               task_id,
               loop,
               %{content: "Periodic wake check"},
               "loop:lop_legacy_unfreeze_1:run-1"
             )

    # Verify the wake turn IMMEDIATELY executed on Codex (NOT legacy Claude)!
    settle_receive({:llm_called, opts})
    assert opt(opts, "model") == "openai/gpt-5.5"

    # Participant payload's legacy session_model was removed in place (same session_id!).
    after_worker = primary_worker!(group_id, task_id, worker_id)
    assert after_worker["payload"]["session_id"] == session_id
    assert after_worker["payload"]["session_model"] == nil

    # Session control_payload["model"] was cleared to nil atomically, preserving prior messages!
    assert {:ok, after_rev} = InternalSessionStore.read_revision(worker_id, session_id)
    assert InternalSession.get(after_rev.state, :model) == nil
    assert length(InternalSession.get(after_rev.state, :messages)) >= 3
  end

  test "legacy frozen scheduled Task unfreezes on :notify_task_schedule",
       %{tenant: tenant, group_id: group_id, router_id: router_id, worker_id: worker_id} do
    schedule_id = Ids.new_schedule_id()

    task_id =
      create_task!(group_id, router_id, worker_id, %{
        "schedule" => %{"schedule_id" => schedule_id, "command" => "Run scheduled check"}
      })

    worker = primary_worker!(group_id, task_id, worker_id)
    session_id = worker["payload"]["session_id"]

    freeze_legacy_participant!(group_id, task_id, worker["participant_id"], @claude)

    assert {:ok, _} = TaskModel.put(tenant, group_id, @codex)

    scheduled_for = SystemsClock.system_time(:millisecond) + 60_000

    assert {:ok, %{"task_schedule_status" => "fired"}} =
             ConversationServer.notify_task_schedule(
               group_id,
               task_id,
               schedule_id,
               scheduled_for
             )

    after_worker = primary_worker!(group_id, task_id, worker_id)
    assert after_worker["payload"]["session_id"] == session_id
    assert after_worker["payload"]["session_model"] == nil

    # ConversationSource.entry for the scheduled wake signals clear_session_model: true.
    {:ok, binding} =
      ConversationSource.binding(worker_id, %{
        group_id: group_id,
        conversation_id: task_id,
        participant_id: after_worker["participant_id"]
      })

    {:ok, messages} = Conversations.list_group_conversation_messages(group_id, task_id, limit: 10)
    wake_msg = List.last(messages)
    assert {:ok, entry} = ConversationSource.entry(binding, wake_msg)
    assert entry.clear_session_model == true
  end

  test "protected Loops (explicit, CUA, collaboration, routed, profile_id pin, station) are NEVER unfrozen on wake",
       %{tenant: tenant, group_id: group_id, router_id: router_id, worker_id: worker_id} do
    assert {:ok, _} = TaskModel.put(tenant, group_id, @codex)

    profile_pinned = Map.put(@claude, "profile_id", "prf_explicit_sub_1")

    cases = [
      {"explicit", %{"session_model" => @claude}, nil, true},
      {"cua", %{"conversation_metadata" => %{"computer_use" => true}}, @claude, false},
      {"collab",
       %{
         "owner_user_id" => "u1",
         "conversation_metadata" => %{"collaboration" => %{"host_user_id" => "u1"}},
         "initial_message_attrs" => %{
           "kind" => "message",
           "actor_type" => "user",
           "user_id" => "u1",
           "content" => "Protected collaborative loop",
           "metadata" => %{"message_type" => "task_command"}
         }
       }, @claude, false},
      {"routed",
       %{"conversation_metadata" => %{"task_model_selection" => %{"selected_model" => @claude}}},
       @claude, false},
      {"profile_pin", %{}, profile_pinned, false}
    ]

    for {label, create_extra, legacy_model, already_explicit?} <- cases do
      task_id = create_task!(group_id, router_id, worker_id, create_extra)
      worker = primary_worker!(group_id, task_id, worker_id)
      session_id = worker["payload"]["session_id"]

      expected_model =
        if already_explicit? do
          @claude
        else
          freeze_legacy_participant!(group_id, task_id, worker["participant_id"], legacy_model)
          legacy_model
        end

      loop = %{
        "id" => "lop_protected_" <> label,
        "loop_id" => "lop_protected_" <> label,
        "agent_id" => worker_id,
        "session_id" => session_id,
        "name" => "protected-" <> label
      }

      assert {:ok, :created} =
               ConversationServer.task_loop_wake(
                 group_id,
                 task_id,
                 loop,
                 %{content: "Protected wake " <> label},
                 "loop:protected:" <> label
               )

      after_worker = primary_worker!(group_id, task_id, worker_id)

      assert after_worker["payload"]["session_model"] == expected_model,
             "expected #{label} Loop to keep its session_model"

      {:ok, binding} =
        ConversationSource.binding(worker_id, %{
          group_id: group_id,
          conversation_id: task_id,
          participant_id: after_worker["participant_id"]
        })

      {:ok, messages} =
        Conversations.list_group_conversation_messages(group_id, task_id, limit: 10)

      wake_msg = List.last(messages)
      assert {:ok, entry} = ConversationSource.entry(binding, wake_msg)
      refute Map.get(entry, :clear_session_model, false)
    end

    # Station-backed Worker payload (`runs_on` / `device_id`) is also never unfrozen on wake.
    station_task_id = create_task!(group_id, router_id, worker_id, %{})
    station_worker = primary_worker!(group_id, station_task_id, worker_id)
    station_session_id = station_worker["payload"]["session_id"]

    freeze_legacy_participant!(
      group_id,
      station_task_id,
      station_worker["participant_id"],
      @claude,
      %{"runs_on" => %{"kind" => "station", "device_id" => "dev_station_1"}}
    )

    assert {:ok, :created} =
             ConversationServer.task_loop_wake(
               group_id,
               station_task_id,
               %{
                 "id" => "lop_protected_station",
                 "loop_id" => "lop_protected_station",
                 "agent_id" => worker_id,
                 "session_id" => station_session_id,
                 "name" => "protected-station"
               },
               %{content: "Protected station wake"},
               "loop:protected:station"
             )

    after_station = primary_worker!(group_id, station_task_id, worker_id)
    assert after_station["payload"]["session_model"] == @claude
  end

  test "AgentModelLabel and TaskCardProjection resolve dynamic default_task_model when session_model is nil",
       %{tenant: tenant, group_id: group_id, router_id: router_id, worker_id: worker_id} do
    # Give TaskAgent a stale legacy model to ensure Group default (including @platform) beats it.
    {:ok, current} = SalixStore.AgentPGStore.read_config(worker_id)

    {:ok, _} =
      SalixStore.AgentPGStore.put_config(
        worker_id,
        Map.put(current.record, "model", @luna),
        current.revision
      )

    task_id = create_task!(group_id, router_id, worker_id, %{})
    {:ok, conv} = Conversations.get_group_conversation_record(group_id, task_id)

    # 1. Group default = Claude -> initial card shows claude-opus-5.
    assert {:ok, _} = TaskModel.put(tenant, group_id, @claude)
    assert AgentModelLabel.resolve(worker_id, nil, conversation: conv) == "claude-opus-5"
    assert {:ok, card1} = TaskCardProjection.initial_payload(conv)
    assert card1["model_label"] == "claude-opus-5"

    # 2. Switch Group default to Codex -> SAME already-posted card refreshes -> advances to gpt-5.5.
    assert {:ok, _} = TaskModel.put(tenant, group_id, @codex)
    assert AgentModelLabel.resolve(worker_id, nil, conversation: conv) == "gpt-5.5"

    worker_part = primary_worker!(group_id, task_id, worker_id)

    assert {:ok, %{"seq" => next_seq}} =
             ConversationServer.append_group_conversation_message(group_id, task_id, %{
               "actor_type" => "agent",
               "agent_id" => worker_id,
               "content" => "Follow up after switching default"
             })

    rec = %{
      "agent_group_id" => group_id,
      "conversation_id" => task_id,
      "conversation_title" => conv["title"],
      "conversation_status" => "active",
      "message_seq" => next_seq,
      "source_actor_type" => "agent",
      "message_content" => "Follow up after switching default",
      "message_metadata" => %{}
    }

    card_on_disk =
      Map.put(card1, "primary_worker_participant_id", worker_part["participant_id"])

    assert {:ok, refreshed} = TaskCardProjection.refresh(card_on_disk, rec)
    advanced = TaskCardProjection.advance(refreshed, rec)
    assert advanced["model_label"] == "gpt-5.5"

    # 3. Switch Group default to @platform -> shows platform name ("Comma"), beating stale @luna.
    assert {:ok, _} = TaskModel.put(tenant, group_id, @platform)
    assert AgentModelLabel.resolve(worker_id, nil, conversation: conv) == "Comma"

    assert {:ok, refreshed_platform} = TaskCardProjection.refresh(advanced, rec)
    assert refreshed_platform["model_label"] == "Comma"

    # 4. Clear Group default, set product default -> shows product default.
    assert {:ok, nil} = TaskModel.put(tenant, group_id, nil)
    SystemsRuntime.PersistentTerm.put({StubTaskCreate, :product_default}, {:ok, @codex})
    assert AgentModelLabel.resolve(worker_id, nil, conversation: conv) == "gpt-5.5"

    # 5. Non-default custom Worker keeps its own model over product default when Group default is nil,
    #    and both AgentModelLabel & Router task.update(model: nil) share :selection + govern_model.
    custom_id = Ids.new_agent_id(group_id)

    SalixAgent.TestSupport.create_control_agent!(custom_id, %{
      tenant_id: tenant,
      group_id: group_id,
      role: "worker",
      model: @luna
    })

    custom_task_id = create_task!(group_id, router_id, custom_id, %{})
    {:ok, custom_conv} = Conversations.get_group_conversation_record(group_id, custom_task_id)

    assert AgentModelLabel.resolve(custom_id, nil, conversation: custom_conv) == "gpt-6-luna"

    assert {:ok, %{"model" => @luna, "updated" => true}} =
             SalixIM.Provider.call_api(router_id, "internal", "internal.task.update", %{
               "connect_id" => "internal",
               "params" => %{"conversation_id" => custom_task_id, "model" => nil},
               "tool_context" => %{}
             })

    # Custom Worker with explicit platform choice also beats org default (@codex).
    custom_platform_id = Ids.new_agent_id(group_id)

    SalixAgent.TestSupport.create_control_agent!(custom_platform_id, %{
      tenant_id: tenant,
      group_id: group_id,
      role: "worker",
      model: @platform
    })

    assert AgentModelLabel.resolve(custom_platform_id, nil, conversation: custom_conv) == "Comma"

    # Policy govern_model replacement applies consistently to BOTH AgentModelLabel and task.update.
    SystemsRuntime.PersistentTerm.put({StubAgentPorts, :govern_model}, fn _scope, choice, _ctx ->
      if choice == @luna, do: {:ok, @claude}, else: {:ok, choice}
    end)

    assert AgentModelLabel.resolve(custom_id, nil, conversation: custom_conv) == "claude-opus-5"

    assert {:ok, %{"model" => @claude, "updated" => true}} =
             SalixIM.Provider.call_api(router_id, "internal", "internal.task.update", %{
               "connect_id" => "internal",
               "params" => %{"conversation_id" => custom_task_id, "model" => nil},
               "tool_context" => %{}
             })
  end

  test "platform routing fails closed on product default error (ordinary Task and Slack thread) instead of pinning wrong routed model, and recovers cleanly",
       %{tenant: tenant, group_id: group_id, router_id: router_id, worker_id: worker_id} do
    routes = %{
      "mode" => "routes",
      "schema_version" => 2,
      "revision" => "r1",
      "entries" => [
        %{
          "key" => "general",
          "description" => "General tasks",
          "model" => %{"kind" => "catalog", "model" => "gpt-6-luna", "allow_paid" => true}
        }
      ]
    }

    SystemsRuntime.PersistentTerm.put({StubTaskCreate, :platform_routing}, routes)

    SystemsRuntime.PersistentTerm.put(
      {StubTaskCreate, :select_observer},
      SystemsRuntime.Proc.self()
    )

    # 1. Product default read error MUST fail closed (never swallow to nil / route & pin explicit).
    SystemsRuntime.PersistentTerm.put(
      {StubTaskCreate, :product_default},
      {:error, :org_policy_unavailable}
    )

    ord_id = Ids.new_conversation_id()

    assert {:error, :org_policy_unavailable} =
             TaskConversationInput.create_with_id(group_id, ord_id, router_id, worker_id, %{
               "title" => "Fail Closed Task",
               "content" => "Check status",
               "schedule" => %{"schedule_id" => nil, "command" => "Check status"},
               "initial_message_attrs" => %{
                 "actor_type" => "agent",
                 "agent_id" => router_id,
                 "role_label" => "delegator",
                 "content" => "Check status",
                 "metadata" => %{"message_type" => "task_command"}
               }
             })

    slack_id = Ids.new_conversation_id()

    assert {:error, :org_policy_unavailable} =
             TaskConversationInput.ensure_with_id(group_id, slack_id, worker_id, %{
               "title" => "Fail Closed Slack",
               "command" => "Check status",
               "created_at" => SystemsClock.system_time(:millisecond)
             })

    refute_received :select_model_called

    # Non-default custom Worker with its own model takes priority BEFORE product default (succeeds without routing).
    custom_id = Ids.new_agent_id(group_id)

    SalixAgent.TestSupport.create_control_agent!(custom_id, %{
      tenant_id: tenant,
      group_id: group_id,
      role: "worker",
      model: @claude
    })

    custom_task_id = create_task!(group_id, router_id, custom_id, %{})
    custom_worker = primary_worker!(group_id, custom_task_id, custom_id)
    assert custom_worker["payload"]["session_model"] == nil
    refute_received :select_model_called

    # 2. Once product default recovers to @codex, BOTH ordinary Task and Slack thread succeed
    #    without mis-routing or freezing session_model.
    SystemsRuntime.PersistentTerm.put({StubTaskCreate, :product_default}, {:ok, @codex})

    ok_ord_id = create_task!(group_id, router_id, worker_id, %{})
    ok_ord_worker = primary_worker!(group_id, ok_ord_id, worker_id)
    assert ok_ord_worker["payload"]["session_model"] == nil
    refute Map.has_key?(ok_ord_worker["payload"], "session_model_explicit")

    ok_slack_id = Ids.new_conversation_id()

    assert {:ok, _} =
             TaskConversationInput.ensure_with_id(group_id, ok_slack_id, worker_id, %{
               "title" => "Recovered Slack",
               "command" => "Check status",
               "created_at" => SystemsClock.system_time(:millisecond)
             })

    ok_slack_worker = primary_worker!(group_id, ok_slack_id, worker_id)
    assert ok_slack_worker["payload"]["session_model"] == nil
    refute Map.has_key?(ok_slack_worker["payload"], "session_model_explicit")
    refute_received :select_model_called
  end

  test "scheduled wake append failure after unfreeze preserves unfrozen ConversationActor memberships, retry succeeds, and restart agrees",
       %{tenant: tenant, group_id: group_id, router_id: router_id, worker_id: worker_id} do
    schedule_id = Ids.new_schedule_id()

    task_id =
      create_task!(group_id, router_id, worker_id, %{
        "content" => "Run resilient schedule",
        "schedule" => %{"schedule_id" => schedule_id, "command" => "Run resilient schedule"}
      })

    worker = primary_worker!(group_id, task_id, worker_id)
    worker_pid = worker["participant_id"]
    freeze_legacy_participant!(group_id, task_id, worker_pid, @claude)

    assert {:ok, _} = TaskModel.put(tenant, group_id, @codex)

    # Temporarily remove the Group record so append's admission check fails AFTER unfreeze commits.
    group_key = SalixStore.Keys.ctl_group(group_id)
    {:ok, saved_group} = SalixStore.CasRecord.get(group_key)
    :ok = S3.delete(group_key)

    scheduled_for = SystemsClock.system_time(:millisecond) + 60_000

    assert {:error, :group_not_found} =
             ConversationServer.notify_task_schedule(
               group_id,
               task_id,
               schedule_id,
               scheduled_for
             )

    # Immediately read ConversationSource snapshot WITHOUT restarting actor:
    # in-memory memberships MUST already reflect unfrozen session_model == nil!
    assert {:ok, _conv, snap_participant, _msgs} =
             ConversationServer.agent_source_snapshot(group_id, task_id, worker_pid)

    assert snap_participant["payload"]["session_model"] == nil

    # Restore Group record and retry with the exact same scheduled_for (same idempotency key).
    {:ok, _} = SalixStore.CasRecord.create(group_key, saved_group)

    assert {:ok, %{"task_schedule_status" => "fired"}} =
             ConversationServer.notify_task_schedule(
               group_id,
               task_id,
               schedule_id,
               scheduled_for
             )

    # Restart ConversationActor and verify replayed state still agrees.
    SalixIM.TestSupport.Fleet.stop_all!()

    assert {:ok, _conv, replayed_participant, _msgs} =
             ConversationServer.agent_source_snapshot(group_id, task_id, worker_pid)

    assert replayed_participant["payload"]["session_model"] == nil
  end

  test "historical task_model_selection for older Session S1 does not block unfreezing switched Session S2 while preserving routing metrics",
       %{tenant: tenant, group_id: group_id, router_id: router_id, worker_id: worker_id} do
    assert {:ok, _} = TaskModel.put(tenant, group_id, @codex)

    s1 = Ids.new_session_id()

    task_id =
      create_task!(group_id, router_id, worker_id, %{
        "conversation_metadata" => %{
          "task_model_selection" => %{
            "policy_mode" => "routes",
            "selected_model" => @luna,
            "session_id" => s1
          }
        }
      })

    # Switch to fresh Session S2 (e.g. TaskRun.switch -> new Session) and simulate legacy freeze on S2.
    assert {:ok, _} =
             TaskRun.switch(
               group_id,
               task_id,
               %{"runs_on" => %{"kind" => "salix"}, "model" => nil},
               "usr_1"
             )

    s2_worker = primary_worker!(group_id, task_id, worker_id)
    s2 = s2_worker["payload"]["session_id"]
    assert s2 != s1

    freeze_legacy_participant!(group_id, task_id, s2_worker["participant_id"], @claude)

    # Wake on S2: historical S1 evidence does NOT block unfreezing S2, and metadata stays intact!
    assert {:ok, :created} =
             ConversationServer.task_loop_wake(
               group_id,
               task_id,
               %{
                 "id" => "lop_s2_unfreeze",
                 "loop_id" => "lop_s2_unfreeze",
                 "agent_id" => worker_id,
                 "session_id" => s2,
                 "name" => "s2-watcher"
               },
               %{content: "Wake S2"},
               "loop:s2:unfreeze"
             )

    after_s2 = primary_worker!(group_id, task_id, worker_id)
    assert after_s2["payload"]["session_model"] == nil

    {:ok, conv_after} = Conversations.get_group_conversation_record(group_id, task_id)
    assert get_in(conv_after, ["metadata", "task_model_selection", "session_id"]) == s1

    # Contrast: when task_model_selection names the CURRENT session_id, protection holds.
    same_session_task = create_task!(group_id, router_id, worker_id, %{})
    same_worker = primary_worker!(group_id, same_session_task, worker_id)
    same_sid = same_worker["payload"]["session_id"]

    assert {:ok, _} =
             ConversationServer.update_group_conversation(group_id, same_session_task, %{
               "metadata" => %{
                 "task_model_selection" => %{
                   "policy_mode" => "routes",
                   "selected_model" => @claude,
                   "session_id" => same_sid
                 }
               }
             })

    freeze_legacy_participant!(
      group_id,
      same_session_task,
      same_worker["participant_id"],
      @claude
    )

    assert {:ok, :created} =
             ConversationServer.task_loop_wake(
               group_id,
               same_session_task,
               %{
                 "id" => "lop_same_routed",
                 "loop_id" => "lop_same_routed",
                 "agent_id" => worker_id,
                 "session_id" => same_sid,
                 "name" => "same-routed"
               },
               %{content: "Wake same routed"},
               "loop:same:routed"
             )

    assert primary_worker!(group_id, same_session_task, worker_id)["payload"]["session_model"] ==
             @claude
  end

  defp create_task!(group_id, router_id, worker_id, extra) do
    conversation_id = Ids.new_conversation_id()
    content = Map.get(extra, "content", "Run scheduled check")

    base = %{
      "title" => "Dynamic Task",
      "content" => content,
      "schedule" => %{"schedule_id" => nil, "command" => content},
      "initial_message_attrs" => %{
        "actor_type" => "agent",
        "agent_id" => router_id,
        "role_label" => "delegator",
        "content" => content,
        "metadata" => %{"message_type" => "task_command"}
      }
    }

    attrs =
      base
      |> Map.merge(extra)
      |> then(fn map ->
        if Map.get(map, "initial_message_attrs") == nil,
          do: Map.delete(map, "initial_message_attrs"),
          else: map
      end)

    assert {:ok, %{"conversation_id" => ^conversation_id}} =
             TaskConversationInput.create_with_id(
               group_id,
               conversation_id,
               router_id,
               worker_id,
               attrs
             )

    conversation_id
  end

  defp primary_worker!(group_id, conversation_id, worker_id) do
    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(group_id, conversation_id)

    Enum.find(
      participants,
      &(&1["agent_id"] == worker_id and SalixIM.TaskSessionSlots.primary_worker?(&1))
    )
  end

  defp freeze_legacy_participant!(
         group_id,
         conversation_id,
         participant_id,
         model,
         extra_payload \\ %{}
       ) do
    SalixIM.TestSupport.Fleet.stop_all!()

    scope = SalixIM.ConversationParticipantPGStore.new(group_id, conversation_id, participant_id)
    assert {:ok, current, revision} = SalixIM.ConversationParticipantPGStore.read(scope)

    legacy_payload =
      current["payload"]
      |> Map.merge(extra_payload)
      |> Map.put("session_model", model)
      |> Map.delete("session_model_explicit")

    updated = Map.put(current, "payload", legacy_payload)
    pending = SalixIM.ConversationParticipantPGStore.prepare(scope, revision, updated, :updated)
    assert {:ok, _} = SalixIM.ConversationParticipantPGStore.execute(pending)

    {:ok, reloaded} =
      Conversations.get_group_conversation_participant(group_id, conversation_id, participant_id)

    assert reloaded["payload"]["session_model"] == model
    refute Map.has_key?(reloaded["payload"], "session_model_explicit")
  end

  defp opt(opts, key) when is_map(opts), do: opts[key] || opts[String.to_atom(key)]
  defp opt(_opts, _key), do: nil
end
