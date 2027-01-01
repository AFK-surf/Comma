defmodule SalixAgent.DynamicDefaultTaskModelTest do
  @moduledoc """
  Runtime dynamic resolution of `default_task_model` for Worker Sessions without
  an explicit `session_model`, covering both `LlmResolver.resolve_session/2` and
  `RoundConfig` (warm cache + cold snapshot), role isolation, priority rules,
  fail-closed product default errors, and atomic Session `model: nil` clearing.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{
    AccountPool,
    AgentModel,
    InternalSession,
    InternalSessionStore,
    LlmResolver,
    RoundConfig,
    TaskModel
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
    def complete(_messages, _tools), do: {:final, "ok"}

    @impl true
    def complete(_messages, _tools, _llm_opts), do: {:final, "ok"}

    @impl true
    def complete_stream(_messages, _tools, _on_delta), do: record([])

    @impl true
    def complete_stream(_messages, _tools, _on_delta, llm_opts), do: record(llm_opts)

    defp record(opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}),
        {:llm_called, Map.new(opts)}
      )

      {:assistant, "ok",
       [
         %{
           id: "end-#{SystemsRuntime.Proc.unique_integer([:positive])}",
           name: "end_turn",
           args: %{"outcome" => "done"}
         }
       ]}
    end
  end

  defmodule TestPorts do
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

    def default_task_model(scope) do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :default_task_model}, {:ok, nil}) do
        fun when is_function(fun, 1) -> fun.(scope)
        value -> value
      end
    end

    def govern_model(_scope, choice, _context), do: {:ok, choice}
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixAgent.TestSupport.reset_session_work!()

    settings = [
      {:salix_store, :s3_backend},
      {:salix_agent, :llm},
      {:salix_agent, :llm_resolver},
      {:salix_agent, :agent_management_ports}
    ]

    previous = for {app, key} <- settings, do: {app, key, SystemsRuntime.fetch_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    if SystemsRuntime.Proc.whereis(S3.Fake), do: S3.Fake.reset(), else: start_supervised!(S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :llm, CapturingLLM)
    SystemsRuntime.put_env(:salix_agent, :llm_resolver, Salix.Bindings.AgentLlmResolver)
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, TestPorts)
    SystemsRuntime.PersistentTerm.put({CapturingLLM, :owner}, SystemsRuntime.Proc.self())
    SystemsRuntime.PersistentTerm.put({TestPorts, :default_task_model}, {:ok, nil})

    SalixAgent.TestSupport.configure_platform_models!()

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant)
    task_agent_id = SalixAgent.TaskAgent.id(group_id)

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "name" => "Dynamic Model Group",
      "tenant_id" => tenant,
      "task_agent_id" => task_agent_id
    })

    {:ok, _} =
      AccountPool.create(tenant, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-dynamic-default-0123456789"
      })

    worker =
      SalixAgent.TestSupport.create_control_agent!(task_agent_id, %{
        tenant_id: tenant,
        group_id: group_id,
        role: "worker"
      })

    router_id = Ids.new_agent_id(group_id)

    router =
      SalixAgent.TestSupport.create_control_agent!(router_id, %{
        tenant_id: tenant,
        group_id: group_id,
        role: "router"
      })

    meeting_id = Ids.new_agent_id(group_id)

    meeting =
      SalixAgent.TestSupport.create_control_agent!(meeting_id, %{
        tenant_id: tenant,
        group_id: group_id,
        role: "meeting"
      })

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.PersistentTerm.erase({CapturingLLM, :owner})
      SystemsRuntime.PersistentTerm.erase({TestPorts, :default_task_model})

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
     worker: worker,
     worker_id: task_agent_id,
     router: router,
     router_id: router_id,
     meeting: meeting,
     meeting_id: meeting_id}
  end

  test "warm InternalSessionActor immediately switches models on TaskModel.put without restart, and @platform outranks legacy TaskAgent rec.model",
       %{tenant: tenant, group_id: group_id, worker_id: worker_id} do
    # Leave a stale legacy model on task_agent_id to verify default_task_model (including @platform) beats it.
    {:ok, current} = SalixStore.AgentPGStore.read_config(worker_id)

    {:ok, _} =
      SalixStore.AgentPGStore.put_config(
        worker_id,
        Map.put(current.record, "model", @luna),
        current.revision
      )

    assert {:ok, _} = TaskModel.put(tenant, group_id, @claude)

    session_id = Ids.new_session_id()

    # Round 1: dynamically resolves Claude (no session model stored on Session).
    assert {:ok, _} =
             SalixAgent.deliver(
               worker_id,
               %{content: "round 1", role: "user", session_id: session_id},
               source_message_id: "dyn-warm-1"
             )

    settle_receive({:llm_called, opts1})
    assert opt(opts1, "model") == "anthropic/claude-opus-5"
    await_session_idle!(worker_id, session_id)
    assert {:ok, rev1} = InternalSessionStore.read_revision(worker_id, session_id)
    assert InternalSession.get(rev1.state, :model) == nil

    # Round 2: switch Group default_task_model to Codex while actor/RoundConfigCache is warm.
    assert {:ok, _} = TaskModel.put(tenant, group_id, @codex)

    assert {:ok, _} =
             SalixAgent.deliver(
               worker_id,
               %{content: "round 2", role: "user", session_id: session_id},
               source_message_id: "dyn-warm-2"
             )

    settle_receive({:llm_called, opts2})
    assert opt(opts2, "model") == "openai/gpt-5.5"
    await_session_idle!(worker_id, session_id)

    # Round 3: switch Group default_task_model to @platform -> must beat legacy TaskAgent rec["model"] (@luna).
    assert {:ok, _} = TaskModel.put(tenant, group_id, @platform)

    assert {:ok, _} =
             SalixAgent.deliver(
               worker_id,
               %{content: "round 3", role: "user", session_id: session_id},
               source_message_id: "dyn-warm-3"
             )

    settle_receive({:llm_called, opts3})
    assert opt(opts3, "credential_scope") == "platform"
    assert opt(opts3, "model") == "gpt-test"
    await_session_idle!(worker_id, session_id)

    # Round 4: clear default_task_model -> falls back to product default when set, else TaskAgent rec["model"].
    assert {:ok, nil} = TaskModel.put(tenant, group_id, nil)
    SystemsRuntime.PersistentTerm.put({TestPorts, :default_task_model}, {:ok, @codex})

    assert {:ok, _} =
             SalixAgent.deliver(
               worker_id,
               %{content: "round 4", role: "user", session_id: session_id},
               source_message_id: "dyn-warm-4"
             )

    settle_receive({:llm_called, opts4})
    assert opt(opts4, "model") == "openai/gpt-5.5"
    await_session_idle!(worker_id, session_id)

    # Round 5: product default nil -> falls back to TaskAgent rec["model"] (@luna).
    SystemsRuntime.PersistentTerm.put({TestPorts, :default_task_model}, {:ok, nil})

    assert {:ok, _} =
             SalixAgent.deliver(
               worker_id,
               %{content: "round 5", role: "user", session_id: session_id},
               source_message_id: "dyn-warm-5"
             )

    settle_receive({:llm_called, opts5})
    assert opt(opts5, "model") == "openai/gpt-6-luna"
    await_session_idle!(worker_id, session_id)
  end

  test "LlmResolver.resolve_session/2 and RoundConfig agree, isolate router/meeting, honor custom Worker priority, and fail closed on product default error",
       %{
         tenant: tenant,
         group_id: group_id,
         worker_id: worker_id,
         router_id: router_id,
         meeting_id: meeting_id
       } do
    assert {:ok, _} = TaskModel.put(tenant, group_id, @claude)

    # Shared Worker snapshot defers default LLM resolution until materialize_round_snapshot/3
    # sees session_context[:model], avoiding both premature default failures and double lookup.
    assert {:ok, worker_snap} = RoundConfig.build_round_snapshot(worker_id)
    assert worker_snap.llm_opts == :deferred

    assert {:ok, %{llm_opts: mat_claude}} =
             RoundConfig.materialize_round_snapshot(worker_id, worker_snap, %{model: nil})

    assert opt(mat_claude, "catalog_model") == "claude-opus-5"

    assert {:ok, _} = TaskModel.put(tenant, group_id, @codex)

    # Warm materialize_round_snapshot MUST resolve live Codex even from the older snapshot.
    assert {:ok, %{llm_opts: mat_llm}} =
             RoundConfig.materialize_round_snapshot(worker_id, worker_snap, %{model: nil})

    assert opt(mat_llm, "catalog_model") == "gpt-5.5"

    # Direct LlmResolver.resolve_session/2 returns the exact same live Codex model.
    session_id = Ids.new_session_id()

    {:ok, _} =
      SalixAgent.TestSupport.SessionFixture.commit(worker_id, session_id, [
        %{"type" => "session_created", "session_id" => session_id}
      ])

    {:ok, rev} = InternalSessionStore.read_revision(worker_id, session_id)
    assert {:ok, res_llm} = LlmResolver.resolve_session(worker_id, rev.state)
    assert opt(res_llm, "catalog_model") == "gpt-5.5"
    assert mat_llm == res_llm

    # Explicit session model stays pinned even when default_task_model changes.
    assert {:ok, %{llm_opts: pinned_llm}} =
             RoundConfig.materialize_round_snapshot(worker_id, worker_snap, %{model: @luna})

    assert opt(pinned_llm, "catalog_model") == "gpt-6-luna"

    # Router and Meeting Agents are strictly isolated from default_task_model.
    router_sid = Ids.new_session_id()

    {:ok, _} =
      SalixAgent.TestSupport.SessionFixture.commit(router_id, router_sid, [
        %{"type" => "session_created", "session_id" => router_sid}
      ])

    {:ok, router_rev} = InternalSessionStore.read_revision(router_id, router_sid)
    assert {:ok, router_llm} = LlmResolver.resolve_session(router_id, router_rev.state)
    assert opt(router_llm, "credential_scope") == "platform"
    assert opt(router_llm, "model") == "gpt-test"

    assert {:ok, router_snap} = RoundConfig.build_round_snapshot(router_id)

    assert {:ok, %{llm_opts: router_mat}} =
             RoundConfig.materialize_round_snapshot(router_id, router_snap, %{model: nil})

    assert opt(router_mat, "credential_scope") == "platform"

    meeting_sid = Ids.new_session_id()

    {:ok, _} =
      SalixAgent.TestSupport.SessionFixture.commit(meeting_id, meeting_sid, [
        %{"type" => "session_created", "session_id" => meeting_sid}
      ])

    # Meeting Agent never reads default_task_model: when only router/worker platform tiers exist,
    # it stays on its own meeting tier (not Group's @codex default_task_model), and a Meeting
    # Agent with its own explicit model keeps its own model over Group default_task_model.
    {:ok, meeting_rev} = InternalSessionStore.read_revision(meeting_id, meeting_sid)

    assert {:error, {:llm_resolver, :platform_model_unconfigured}} =
             LlmResolver.resolve_session(meeting_id, meeting_rev.state)

    {:ok, meeting_rec} = SalixAgent.Control.get_record(meeting_id)

    assert {:error, :platform_model_unconfigured} =
             AgentModel.worker_session_choice(meeting_rec, :execution)

    custom_meeting_id = Ids.new_agent_id(group_id)

    custom_meeting =
      SalixAgent.TestSupport.create_control_agent!(custom_meeting_id, %{
        tenant_id: tenant,
        group_id: group_id,
        role: "meeting",
        model: @luna
      })

    assert {:ok, @luna, :pinned} = AgentModel.worker_session_choice(custom_meeting, :execution)

    # Non-default custom Worker with its own rec["model"] beats product default when Group default is nil.
    custom_worker_id = Ids.new_agent_id(group_id)

    custom_worker =
      SalixAgent.TestSupport.create_control_agent!(custom_worker_id, %{
        tenant_id: tenant,
        group_id: group_id,
        role: "worker",
        model: @luna
      })

    assert {:ok, nil} = TaskModel.put(tenant, group_id, nil)
    SystemsRuntime.PersistentTerm.put({TestPorts, :default_task_model}, {:ok, @codex})

    assert {:ok, @luna, :pinned} = AgentModel.worker_session_choice(custom_worker, :execution)

    # When Group default IS set, Group default beats custom Worker too.
    assert {:ok, _} = TaskModel.put(tenant, group_id, @claude)
    assert {:ok, @claude, :pinned} = AgentModel.worker_session_choice(custom_worker, :execution)

    # Fail-closed: when Group default is nil and Ports.default_task_model errors, execution fails closed!
    assert {:ok, nil} = TaskModel.put(tenant, group_id, nil)

    SystemsRuntime.PersistentTerm.put(
      {TestPorts, :default_task_model},
      {:error, :org_policy_unavailable}
    )

    assert {:error, {:llm_resolver, :org_policy_unavailable}} =
             LlmResolver.resolve_session(worker_id, rev.state)

    assert {:error, {:llm_resolver, :org_policy_unavailable}} =
             RoundConfig.materialize_round_snapshot(worker_id, worker_snap, %{model: nil})
  end

  test "explicit Session model succeeds on cold build and warm refresh even when Group default is broken or product default errors, while default Session fails closed",
       %{tenant: tenant, group_id: group_id, worker_id: worker_id} do
    # 1. Cold InternalSessionActor build with a broken/deprecated Group default_task_model:
    #    explicit Session model B (@codex) MUST still execute on B without being blocked.
    {:ok, _} =
      SalixStore.CasRecord.update(
        SalixStore.Keys.ctl_group(group_id),
        &Map.put(&1, "default_task_model", %{
          "kind" => "catalog",
          "model" => "retired-broken-model",
          "allow_paid" => true
        })
      )

    explicit_sid = Ids.new_session_id()

    assert {:ok, _} =
             SalixAgent.deliver(
               worker_id,
               %{content: "cold explicit", role: "user", session_id: explicit_sid, model: @codex},
               source_message_id: "explicit-cold-1"
             )

    settle_receive({:llm_called, cold_opts})
    assert opt(cold_opts, "model") == "openai/gpt-5.5"
    await_session_idle!(worker_id, explicit_sid)

    # 2. Warm InternalSessionActor refresh when Group default is cleared and product default errors:
    #    explicit Session model B STILL executes cleanly on B.
    assert {:ok, nil} = TaskModel.put(tenant, group_id, nil)

    SystemsRuntime.PersistentTerm.put(
      {TestPorts, :default_task_model},
      {:error, :org_policy_unavailable}
    )

    assert {:ok, _} =
             SalixAgent.deliver(
               worker_id,
               %{content: "warm explicit", role: "user", session_id: explicit_sid},
               source_message_id: "explicit-warm-2"
             )

    settle_receive({:llm_called, warm_opts})
    assert opt(warm_opts, "model") == "openai/gpt-5.5"
    await_session_idle!(worker_id, explicit_sid)

    # 3. Default Session (model: nil) under the same broken product default STILL fails closed
    #    and never dispatches to the LLM.
    default_sid = Ids.new_session_id()

    assert {:ok, _} =
             SalixAgent.deliver(
               worker_id,
               %{content: "default fails closed", role: "user", session_id: default_sid},
               source_message_id: "default-fail-closed-1"
             )

    SystemsClock.settle()
    settle_refute_receive({:llm_called, _}, 50)

    assert {:ok, snap} = RoundConfig.build_round_snapshot(worker_id)
    assert {:ok, refreshed} = RoundConfig.refresh_round_snapshot(worker_id, snap, %{})

    assert {:ok, %{llm_opts: explicit_mat}} =
             RoundConfig.materialize_round_snapshot(worker_id, refreshed, %{model: @codex})

    assert opt(explicit_mat, "catalog_model") == "gpt-5.5"

    assert {:error, {:llm_resolver, :org_policy_unavailable}} =
             RoundConfig.materialize_round_snapshot(worker_id, refreshed, %{model: nil})
  end

  test "VerifiedKernel conversation_input atomically clears state.model when clear_session_model is true and preserves it otherwise",
       %{worker_id: worker_id} do
    session_id = Ids.new_session_id()
    conv_id = "cnv_kernel_unfreeze_1"
    pid = "ptp_worker_1"

    {:ok, _} =
      SalixAgent.TestSupport.SessionFixture.commit(worker_id, session_id, [
        %{"type" => "session_created", "session_id" => session_id, "model" => @claude}
      ])

    {:ok, _pid} = SalixAgent.Fleet.ensure_started(worker_id, create: true)

    {:ok, rev0} = InternalSessionStore.read_revision(worker_id, session_id)
    assert InternalSession.get(rev0.state, :model) == @claude

    # Normal delivery without clear_session_model keeps state.model intact.
    normal_entry = %{
      source_message_id: "normal-msg-1",
      payload: %{session_id: session_id, role: "user", content: "ordinary message"},
      conversation_source: %{
        "conversation_id" => conv_id,
        "participant_id" => pid,
        "generation" => session_id,
        "start_seq" => 0,
        "seq" => 1
      }
    }

    assert {:ok, :committed, _} =
             SalixAgent.AgentActor.SessionDelivery.stage(worker_id, normal_entry)

    assert {:ok, rev1} = InternalSessionStore.read_revision(worker_id, session_id)
    assert InternalSession.get(rev1.state, :model) == @claude

    # Wake delivery with clear_session_model: true atomically clears model to nil in PG.
    unfreeze_entry = %{
      source_message_id: "loop-wake-1",
      clear_session_model: true,
      payload: %{session_id: session_id, role: "user", content: "loop wake"},
      conversation_source: %{
        "conversation_id" => conv_id,
        "participant_id" => pid,
        "generation" => session_id,
        "start_seq" => 0,
        "seq" => 2
      }
    }

    assert {:ok, :committed, _} =
             SalixAgent.AgentActor.SessionDelivery.stage(worker_id, unfreeze_entry)

    # Verify persisted control_payload["model"] in PostgreSQL is atomically nil.
    assert {:ok, reloaded} = InternalSessionStore.read_revision(worker_id, session_id)
    assert InternalSession.get(reloaded.state, :model) == nil

    # Verify valid_default? accepts routed platform worker defaults.
    routed = %{"kind" => "platform", "tier" => "worker", "model" => "claude-opus-5"}
    assert TaskModel.valid_default?(routed)
  end

  defp await_session_idle!(agent_id, session_id) do
    settle_until(fn ->
      case InternalSessionStore.read_revision(agent_id, session_id) do
        {:ok, rev} -> InternalSession.status(rev.state) == :idle
        _ -> false
      end
    end)
  end

  defp opt(opts, key) when is_map(opts), do: opts[key] || opts[String.to_atom(key)]
  defp opt(_opts, _key), do: nil
end
