defmodule SalixWeb.CmftTaskWorkerWatchE2ETest do
  @moduledoc """
  End-to-end verification of CMFT external worker liveness recheck, same-version
  reminder escalation, atomic ConversationActor `watch_guard`, reconcile retry
  resilience, restart grace preservation, race-safe ETS lazy eviction, and
  eligibility boundaries.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixWeb", "Elixir.SalixEnv"]

  alias SalixAgent.{
    ActivitySurface,
    AgentActor,
    ExternalTurnSources,
    InternalSessionStore
  }

  alias SalixAgent.AgentActor.{SessionCommand, SessionDelivery}

  alias SalixIM.{
    ConversationActor,
    Conversations,
    ConversationServer,
    ConversationSource,
    ConversationSourceIdentity,
    TaskConversationInput,
    TaskWorkerWatch
  }

  alias SalixStore.{Ids, Keys, Repo, S3}

  defmodule CmftMachine do
    @on_key {__MODULE__, :on}
    @count_key {__MODULE__, :count}
    @gate_key {__MODULE__, :gate}

    def maybe_dispatch_staged_delivery(_agent_id, entry, _opts) do
      if on?() do
        src = entry[:source_message_id] || entry["source_message_id"]

        {:cmft_forward,
         fn ->
           bump_count()
           maybe_wait_gate(src)
           {:ok, %{"ok" => true}}
         end}
      else
        :passthrough
      end
    end

    def runs_on_cmft?(_agent_id, _session_id), do: on?()
    def cmft_group?(_group_id), do: on?()
    def on?, do: SystemsRuntime.PersistentTerm.get(@on_key, false)
    def turn(on), do: SystemsRuntime.PersistentTerm.put(@on_key, on)
    def reset_count, do: SystemsRuntime.PersistentTerm.put(@count_key, 0)
    def count, do: SystemsRuntime.PersistentTerm.get(@count_key, 0)
    def set_gate(src, test_pid), do: SystemsRuntime.PersistentTerm.put(@gate_key, {src, test_pid})
    def clear_gate, do: SystemsRuntime.PersistentTerm.erase(@gate_key)

    defp bump_count,
      do: SystemsRuntime.PersistentTerm.put(@count_key, count() + 1)

    defp maybe_wait_gate(src) do
      case SystemsRuntime.PersistentTerm.get(@gate_key, nil) do
        {^src, test_pid} ->
          send(test_pid, {:cmft_gate_entered, src, self()})

          receive do
            {:cmft_gate_release, ^src} -> :ok
          end

        _ ->
          :ok
      end
    end
  end

  defmodule FaultyAgentDelivery do
    @behaviour SalixIM.Ports.AgentDelivery
    @key {__MODULE__, :faults}
    @notify_key {__MODULE__, :notifies}

    def set_faults(n), do: SystemsRuntime.PersistentTerm.put(@key, %{left: n, calls: 0})
    def calls, do: SystemsRuntime.PersistentTerm.get(@key, %{left: 0, calls: 0}).calls

    def notify_count(agent_id),
      do: SystemsRuntime.PersistentTerm.get(@notify_key, %{}) |> Map.get(agent_id, 0)

    def clear do
      SystemsRuntime.PersistentTerm.erase(@key)
      SystemsRuntime.PersistentTerm.erase(@notify_key)
    end

    @impl true
    def prepare_conversation_input(a),
      do: Salix.Bindings.IMAgentDelivery.prepare_conversation_input(a)

    @impl true
    def notify_conversation(agent_id, _s) do
      counts = SystemsRuntime.PersistentTerm.get(@notify_key, %{})
      SystemsRuntime.PersistentTerm.put(@notify_key, Map.update(counts, agent_id, 1, &(&1 + 1)))
      :ok
    end

    @impl true
    def conversation_progress(a, s, p),
      do: Salix.Bindings.IMAgentDelivery.conversation_progress(a, s, p)

    @impl true
    def get_session(a, s, o), do: Salix.Bindings.IMAgentDelivery.get_session(a, s, o)
    @impl true
    def get_session_messages(a, s), do: Salix.Bindings.IMAgentDelivery.get_session_messages(a, s)
    @impl true
    def consult_memory(a, s, q, r, o),
      do: Salix.Bindings.IMAgentDelivery.consult_memory(a, s, q, r, o)

    @impl true
    def external_shell_input_committed?(agent_id, session_id, source_id) do
      st = SystemsRuntime.PersistentTerm.get(@key, %{left: 0, calls: 0})
      SystemsRuntime.PersistentTerm.put(@key, %{left: max(st.left - 1, 0), calls: st.calls + 1})

      if st.left > 0 do
        {:error, %DBConnection.ConnectionError{message: "injected transient pg outage"}}
      else
        Salix.Bindings.IMAgentDelivery.external_shell_input_committed?(
          agent_id,
          session_id,
          source_id
        )
      end
    end
  end

  defmodule LegacyAgentDelivery do
    @behaviour SalixIM.Ports.AgentDelivery
    @impl true
    def prepare_conversation_input(a),
      do: Salix.Bindings.IMAgentDelivery.prepare_conversation_input(a)

    @impl true
    def notify_conversation(_a, _s), do: :ok
    @impl true
    def conversation_progress(a, s, p),
      do: Salix.Bindings.IMAgentDelivery.conversation_progress(a, s, p)

    @impl true
    def get_session(a, s, o), do: Salix.Bindings.IMAgentDelivery.get_session(a, s, o)
    @impl true
    def get_session_messages(a, s), do: Salix.Bindings.IMAgentDelivery.get_session_messages(a, s)
    @impl true
    def consult_memory(a, s, q, r, o),
      do: Salix.Bindings.IMAgentDelivery.consult_memory(a, s, q, r, o)
  end

  defmodule CustomSessionActivity do
    @behaviour SalixIM.Ports.SessionActivity
    @key {__MODULE__, :cfg}

    def set(cfg), do: SystemsRuntime.PersistentTerm.put(@key, cfg)
    def get_cfg, do: SystemsRuntime.PersistentTerm.get(@key, %{})
    def clear, do: SystemsRuntime.PersistentTerm.erase(@key)

    @impl true
    def get(agent_id, session_id) do
      cfg = get_cfg()
      calls = Map.get(cfg, :calls, 0) + 1
      SystemsRuntime.PersistentTerm.put(@key, Map.put(cfg, :calls, calls))

      case Map.get(cfg, :get_fun) do
        fun when is_function(fun, 3) -> fun.(agent_id, session_id, calls)
        _ -> Salix.Bindings.IMSessionActivity.get(agent_id, session_id)
      end
    end

    @impl true
    def subscribe(a, s), do: Salix.Bindings.IMSessionActivity.subscribe(a, s)
    @impl true
    def unsubscribe(a, s), do: Salix.Bindings.IMSessionActivity.unsubscribe(a, s)
    @impl true
    def subscription_auth_recovered?(a, act),
      do: Salix.Bindings.IMSessionActivity.subscription_auth_recovered?(a, act)
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixIM.TestSupport.Fleet.stop_all!()
    FaultyAgentDelivery.clear()
    CustomSessionActivity.clear()
    CmftMachine.clear_gate()
    CmftMachine.reset_count()

    overrides = [
      {:salix_store, :s3_backend, S3.Fake},
      {:salix_agent, :llm, SalixAgent.LLM.Mock},
      {:salix_agent, :conversation_source_mod, ConversationSource},
      {:salix_agent, :cmft_inbound_dispatcher, CmftMachine},
      {:salix_im, :agent_delivery_mod, FaultyAgentDelivery},
      {:salix_im, :session_activity_mod, Salix.Bindings.IMSessionActivity},
      {:salix_im, :task_worker_watch_grace_ms, 60_000},
      {:salix_im, :task_worker_watch_external_recheck_ms, 10 * 60_000 + 5_000}
    ]

    previous =
      for {app, key, val} <- overrides do
        old = SystemsRuntime.get_env(app, key)
        SystemsRuntime.put_env(app, key, val)
        {app, key, old}
      end

    if SystemsRuntime.Proc.whereis(S3.Fake),
      do: S3.Fake.reset(),
      else: start_supervised!(S3.Fake)

    start_supervised!(SalixAgent.LLM.Mock)
    CmftMachine.turn(true)

    on_exit(fn ->
      try do
        SalixAgent.TestSupport.stop_all_agents()
        SalixIM.TestSupport.Fleet.stop_all!()
      after
        CmftMachine.turn(false)
        CmftMachine.clear_gate()
        FaultyAgentDelivery.clear()
        CustomSessionActivity.clear()

        Enum.each(previous, fn
          {app, key, nil} -> SystemsRuntime.delete_env(app, key)
          {app, key, val} -> SystemsRuntime.put_env(app, key, val)
        end)
      end
    end)

    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    SalixAgent.TestSupport.create_control_group!(group)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "role" => "router",
        "name" => "Router",
        "runtime_config" => %{"kind" => "internal"}
      })

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "role" => "worker",
        "name" => "Worker",
        "runtime_config" => %{"kind" => "internal"}
      })

    {:ok, _} =
      SalixStore.CasRecord.update(
        Keys.ctl_group(group),
        &Map.put(&1, "router_agent_id", router["agent_id"])
      )

    %{
      tenant: tenant,
      group: group,
      router_id: router["agent_id"],
      worker_id: worker["agent_id"]
    }
  end

  # -- 1. Cross-temporal splicing (old timeout inside PG-committed / pre-taken window) + exact 59,999ms / 60,000ms --

  test "cross-temporal splicing during PG-commit/pre-taken window produces 0 false notify; exact 59,999ms/60,000ms grace",
       ctx do
    CmftMachine.turn(false)
    task = create_standard_task!(ctx, "shape1-splicing")
    CmftMachine.turn(true)

    # Stage 1: commit delegation (d_seq) and advance 60s to produce un-ACKed nudge (n_seq > d_seq).
    ack_message_on_cmft!(ctx, task, task.delegation_msg, task.worker_pid, task.worker_session_id)
    d_seq = task.delegation_msg["seq"]
    assert worker_frontier_seq(ctx.worker_id, task.worker_session_id, task.worker_pid) == d_seq

    notify_activity!(ctx.worker_id, task.worker_session_id)
    advance_and_settle!(60_000)
    assert [nudge] = nudges(ctx.group, task.cid)
    assert nudge["seq"] > d_seq

    {:ok, nudge_src} =
      ConversationSourceIdentity.encode(task.cid, nudge["message_id"], task.worker_pid, nil)

    # Stage 2: suspend built-in watch; start proxy watch gating the 2nd get_conversation (old handle_timeout).
    suspend_builtin_watch!(task.owner)
    timeout_entered = :atomics.new(1, [])

    {proxy, watch, cap} =
      start_proxy_watch!(ctx, task, %{
        conv_gate_on_call: 2,
        conv_gate_test_pid: self(),
        timeout_entered: timeout_entered
      })

    send(proxy, {:reconcile_watch, watch, cap})
    settle()

    assert :sys.get_state(watch).workers[{ctx.worker_id, task.worker_session_id}][
             :stop_source_seq
           ] == d_seq

    # Advance 60s so the old stop timeout enters handle_timeout and parks at the get_conversation gate.
    SystemsClock.advance(60_000)

    conv_gate_pid =
      receive do
        {:timeout_conv_entered, pid} -> pid
      end

    assert :atomics.get(timeout_entered, 1) == 1

    # Stage 3: run real SessionDelivery.stage(nudge) and pause via synchronous telemetry RIGHT AFTER
    # PG commit (:cmft_commit outcome: :ok) and BEFORE ExternalTurnSources.taken / SessionActivity.notify.
    parent = self()
    tel_ref = make_ref()
    stage_holder = :ets.new(:stage_pid_holder, [:public, :set])

    :telemetry.attach(
      tel_ref,
      [:salix, :delivery, :stop],
      fn _ev, _meas, meta, {test_pid, tab} ->
        case {meta, :ets.lookup(tab, :stage_pid)} do
          {%{phase: p, outcome: o}, [{:stage_pid, pid}]}
          when pid == self() and p in [:cmft_commit, "cmft_commit"] and o in [:ok, "ok"] ->
            send(test_pid, {:after_pg_commit_before_taken, pid})

            receive do
              {:release_after_commit, ^pid} -> :ok
            end

          _ ->
            :ok
        end
      end,
      {parent, stage_holder}
    )

    try do
      stage_pid =
        spawn_link(fn ->
          receive do
            :go -> :ok
          end

          res =
            SessionDelivery.stage(
              ctx.worker_id,
              cmft_entry(task, nudge, task.worker_pid, task.worker_session_id),
              cmft_check: true
            )

          send(parent, {:stage_done, nudge_src, res})
        end)

      :ets.insert(stage_holder, {:stage_pid, stage_pid})
      send(stage_pid, :go)

      receive do
        {:after_pg_commit_before_taken, ^stage_pid} ->
          :ok

        {:stage_done, ^nudge_src, res} ->
          flunk("SessionDelivery.stage exited with #{inspect(res)} before emitting :cmft_commit")
      end

      # Right here: PG has committed the nudge ACK (moving _conversation_sources to nudge["seq"]),
      # while ExternalTurnSources.taken / SessionActivity.notify has NOT executed yet!
      assert Salix.Bindings.IMAgentDelivery.external_shell_input_committed?(
               ctx.worker_id,
               task.worker_session_id,
               nudge_src
             ) == {:ok, true}

      refute nudge_src in ExternalTurnSources.list(ctx.worker_id, task.worker_session_id)

      assert worker_frontier_seq(ctx.worker_id, task.worker_session_id, task.worker_pid) ==
               nudge["seq"]

      # Release the old timeout gate while stage_pid is STILL paused before taken/PubSub -> 0 false notify!
      # Sync directly on watch & owner (not settle(), which would wait on our intentionally paused stage_pid).
      send(conv_gate_pid, {:release_conv_gate})
      _ = :sys.get_state(watch)
      _ = :sys.get_state(task.owner)
      assert notifies(ctx.group, task.cid) == []

      # Stage 4: release stage_pid to complete ExternalTurnSources.taken + SessionActivity.notify.
      send(stage_pid, {:release_after_commit, stage_pid})

      stage_res =
        receive do
          {:stage_done, ^nudge_src, res} -> res
        end

      assert {:ok, :committed, _} = stage_res
    after
      :telemetry.detach(tel_ref)
      :ets.delete(stage_holder)
    end

    settle()

    assert worker_frontier_seq(ctx.worker_id, task.worker_session_id, task.worker_pid) ==
             nudge["seq"]

    assert [%{"revision" => 1}] = session_rows(ctx.worker_id, task.worker_session_id)

    # Exact deadline verification (no settle_until): 59,999ms -> 0 notify; +1ms -> 1 notify.
    advance_and_settle!(59_999)
    assert notifies(ctx.group, task.cid) == []

    advance_and_settle!(1)
    assert [notice] = notifies(ctx.group, task.cid)

    assert get_in(notice, ["metadata", "task_worker_watch", "reason"]) ==
             "external_worker_unconfirmed_after_reminder"

    text = Enum.map_join(notice["content"], " ", &(&1["text"] || ""))
    assert text =~ "external_worker_unconfirmed_after_reminder"
    assert text =~ "do not assume a crash"
    refute Map.has_key?(notice, "watch_guard")
    refute Map.has_key?(notice["metadata"] || %{}, "watch_guard")
  end

  # -- 2. Shape 2 (0-token fast turn + idle) & Shape 3 (silent crash, recheck_liveness) --

  test "CMFT 0-token fast turn + idle missing active gets fresh exact 60s grace and notifies once",
       ctx do
    CmftMachine.turn(false)
    task = create_standard_task!(ctx, "shape2")
    CmftMachine.turn(true)

    ack_message_on_cmft!(ctx, task, task.delegation_msg, task.worker_pid, task.worker_session_id)
    notify_activity!(ctx.worker_id, task.worker_session_id)

    advance_and_settle!(60_000)
    assert [nudge] = nudges(ctx.group, task.cid)

    ack_message_on_cmft!(ctx, task, nudge, task.worker_pid, task.worker_session_id)

    {:ok, _} =
      SessionCommand.external_activity(ctx.worker_id, task.worker_session_id, "idle", nil)

    notify_activity!(ctx.worker_id, task.worker_session_id)

    advance_and_settle!(59_999)
    assert notifies(ctx.group, task.cid) == []

    advance_and_settle!(1)
    assert [notice] = notifies(ctx.group, task.cid)

    assert get_in(notice, ["metadata", "task_worker_watch", "reason"]) ==
             "external_worker_unconfirmed_after_reminder"
  end

  test "CMFT silent crash without idle (resident working & presentation-only working) expires via recheck_liveness + delete_object",
       ctx do
    CmftMachine.turn(false)
    task = create_standard_task!(ctx, "shape3a")
    CmftMachine.turn(true)

    ack_message_on_cmft!(ctx, task, task.delegation_msg, task.worker_pid, task.worker_session_id)
    notify_activity!(ctx.worker_id, task.worker_session_id)

    advance_and_settle!(60_000)
    assert [nudge] = nudges(ctx.group, task.cid)

    # Prior working surface is resident when nudge ACK lands, then machine crashes silently.
    {:ok, _} = AgentActor.external_activity(ctx.worker_id, task.worker_session_id, "working", nil)
    ack_message_on_cmft!(ctx, task, nudge, task.worker_pid, task.worker_session_id)

    # Per-table SQL assertion: active non-resident external read hits 0 queries on session tables.
    {snap, tables} =
      count_pg_tables(fn ->
        Salix.Bindings.IMSessionActivity.get(ctx.worker_id, task.worker_session_id)
      end)

    assert {:ok, %{"recheck_liveness" => true}} = snap
    assert Map.get(tables, :salix_sessions, 0) == 0
    assert Map.get(tables, :salix_session_input_dedupe, 0) == 0
    assert Map.get(tables, :salix_session_inputs, 0) == 0

    notify_activity!(ctx.worker_id, task.worker_session_id)

    # Advance past 10m5s external_recheck_ms -> lazy delete_object evicts ActivitySurface -> arms 60s grace.
    advance_and_settle!(10 * 60_000 + 5_000)
    assert notifies(ctx.group, task.cid) == []
    assert ActivitySurface.get_session(ctx.worker_id, task.worker_session_id) == nil

    advance_and_settle!(59_999)
    assert notifies(ctx.group, task.cid) == []

    advance_and_settle!(1)
    assert [notice] = notifies(ctx.group, task.cid)

    assert get_in(notice, ["metadata", "task_worker_watch", "reason"]) ==
             "external_worker_unconfirmed_after_reminder"

    # Shape 3b: external working surface with empty ExternalTurnSources while PG has persisted nudge ACK.
    CmftMachine.turn(false)
    task2 = create_standard_task!(ctx, "shape3b")
    CmftMachine.turn(true)

    ack_message_on_cmft!(
      ctx,
      task2,
      task2.delegation_msg,
      task2.worker_pid,
      task2.worker_session_id
    )

    notify_activity!(ctx.worker_id, task2.worker_session_id)
    advance_and_settle!(60_000)
    assert [nudge2] = nudges(ctx.group, task2.cid)

    ack_message_on_cmft!(ctx, task2, nudge2, task2.worker_pid, task2.worker_session_id)
    ExternalTurnSources.clear(ctx.worker_id, task2.worker_session_id)

    {:ok, _} =
      AgentActor.external_activity(ctx.worker_id, task2.worker_session_id, "working", nil)

    {:ok, snap2} = Salix.Bindings.IMSessionActivity.get(ctx.worker_id, task2.worker_session_id)
    assert snap2["recheck_liveness"] == true
    assert snap2["state"] == "stopped"
    refute Map.has_key?(snap2, "version")

    notify_activity!(ctx.worker_id, task2.worker_session_id)
    advance_and_settle!(10 * 60_000 + 5_000)
    assert notifies(ctx.group, task2.cid) == []
    advance_and_settle!(60_000)
    assert length(notifies(ctx.group, task2.cid)) == 1
  end

  test "truly unstored empty shell with NO PG row produces 0 notifications", ctx do
    CmftMachine.turn(false)
    task = create_standard_task!(ctx, "unstored-shell")
    CmftMachine.turn(true)

    assert session_rows(ctx.worker_id, task.worker_session_id) == []
    assert dedupe_count(ctx.worker_id, task.worker_session_id) == 0

    {:ok, _} = AgentActor.external_activity(ctx.worker_id, task.worker_session_id, "working", nil)
    notify_activity!(ctx.worker_id, task.worker_session_id)

    advance_and_settle!(10 * 60_000 + 5_000 + 120_000)
    assert session_rows(ctx.worker_id, task.worker_session_id) == []
    assert dedupe_count(ctx.worker_id, task.worker_session_id) == 0
    assert nudges(ctx.group, task.cid) == []
    assert notifies(ctx.group, task.cid) == []
  end

  # -- 3. Watch restart with stale updated_at preserves full remaining grace --

  test "TaskWorkerWatch restart after nudge with stale session updated_at waits remaining grace instead of 0ms alert",
       ctx do
    CmftMachine.turn(false)
    task = create_standard_task!(ctx, "restart-grace")
    CmftMachine.turn(true)

    stale_t0 = SystemsClock.system_time(:millisecond)
    ack_message_on_cmft!(ctx, task, task.delegation_msg, task.worker_pid, task.worker_session_id)
    notify_activity!(ctx.worker_id, task.worker_session_id)

    # First grace completes -> nudge persisted at t = t0 + 60_000.
    advance_and_settle!(60_000)
    assert [nudge] = nudges(ctx.group, task.cid)

    # Suspend built-in watch (watch down during ACK), advance 1s, ACK nudge on stale t0 session.
    suspend_builtin_watch!(task.owner)
    advance_and_settle!(1_000)
    ack_message_on_cmft!(ctx, task, nudge, task.worker_pid, task.worker_session_id)

    # Simulate resident session whose salix_sessions.updated_at is still stale t0 (61s old).
    SystemsRuntime.put_env(:salix_im, :session_activity_mod, CustomSessionActivity)

    CustomSessionActivity.set(%{
      calls: 0,
      get_fun: fn a, s, _c ->
        case Salix.Bindings.IMSessionActivity.get(a, s) do
          {:ok, act} -> {:ok, Map.put(act, "updated_at", stale_t0)}
          other -> other
        end
      end
    })

    # Start a brand-new TaskWorkerWatch (empty memory: last_source_seq = nil) after ACK.
    {proxy, watch, cap} = start_proxy_watch!(ctx, task, %{})
    send(proxy, {:reconcile_watch, watch, cap})
    settle()

    # Must NOT alert at 0ms or 58,999ms (remaining grace from nudge created_at is 59,000ms).
    assert notifies(ctx.group, task.cid) == []
    advance_and_settle!(58_999)
    assert notifies(ctx.group, task.cid) == []

    # At exactly 60,000ms from nudge created_at -> notifies once!
    advance_and_settle!(1)
    assert [notice] = notifies(ctx.group, task.cid)

    assert get_in(notice, ["metadata", "task_worker_watch", "reason"]) ==
             "external_worker_unconfirmed_after_reminder"
  end

  # -- 4. Conflicting input behavior: recheck_liveness vs _participant_realtime --

  test "recheck_liveness hint alone controls liveness recheck timer (never _participant_realtime)",
       ctx do
    SystemsRuntime.put_env(:salix_im, :session_activity_mod, CustomSessionActivity)
    SystemsRuntime.put_env(:salix_im, :task_worker_watch_external_recheck_ms, 30_000)

    CustomSessionActivity.set(%{
      calls: 0,
      get_fun: fn _a, _s, _c ->
        {:ok,
         %{
           "state" => "active",
           "_participant_realtime" => %{"activity" => %{"runtime_kind" => "external"}}
         }}
      end
    })

    _task_a = create_standard_task!(ctx, "conflict-a")
    settle()
    calls_before_a = CustomSessionActivity.get_cfg().calls
    advance_and_settle!(60_000)
    assert CustomSessionActivity.get_cfg().calls == calls_before_a

    CustomSessionActivity.set(%{
      calls: 0,
      get_fun: fn _a, _s, _c ->
        {:ok, %{"state" => "active", "recheck_liveness" => true}}
      end
    })

    _task_b = create_standard_task!(ctx, "conflict-b")
    settle()
    calls_before_b = CustomSessionActivity.get_cfg().calls
    advance_and_settle!(30_000)
    assert CustomSessionActivity.get_cfg().calls > calls_before_b
  end

  # -- 5. Real TaskWorkerWatch + proxy owner watch_guard races & dual-worker --

  test "real TaskWorkerWatch watch_guard rejects secondary deactivation & real same-slot recreate; dual-worker primary+secondary both notify with distinct keys",
       ctx do
    CmftMachine.turn(false)
    task = create_standard_task!(ctx, "dual-real-watch")
    sec_session = Ids.new_session_id()

    {:ok, sec_p} =
      ConversationServer.ensure_group_conversation_agent_participant(ctx.group, task.cid, %{
        "actor_type" => "agent",
        "agent_id" => ctx.worker_id,
        "role_label" => "worker",
        "target_key" => "secondary",
        "payload" => %{"session_id" => sec_session}
      })

    sec_pid = sec_p["participant_id"]
    CmftMachine.turn(true)

    # Delegate to secondary worker as well.
    {:ok, sec_del} =
      ConversationServer.append_group_conversation_agent_message(
        ctx.group,
        task.cid,
        ctx.router_id,
        %{
          "client_request_id" => "del-sec",
          "content" => "secondary work",
          "mentions" => %{"participant_ids" => [sec_pid]},
          "delivery_filter" => %{"participant_ids" => [sec_pid]}
        }
      )

    ack_message_on_cmft!(ctx, task, sec_del, sec_pid, sec_session)
    notify_activity!(ctx.worker_id, sec_session)
    advance_and_settle!(60_000)

    assert [sec_nudge] =
             Enum.filter(
               nudges(ctx.group, task.cid),
               &(get_in(&1, ["metadata", "task_worker_watch", "target_participant_id"]) == sec_pid)
             )

    # Intercept real TaskWorkerWatch's watch_guard call -> deactivate secondary worker -> forward -> :stale_watch_state!
    suspend_builtin_watch!(task.owner)
    stale_seen = :atomics.new(1, [])
    router_wakes_before_deact = FaultyAgentDelivery.notify_count(ctx.router_id)

    {proxy, watch, cap} =
      start_proxy_watch!(ctx, task, %{
        before_guard_send: fn _guard ->
          {:ok, _} =
            ConversationServer.deactivate_group_conversation_participant(
              ctx.group,
              task.cid,
              sec_pid
            )
        end,
        after_guard_reply: fn reply ->
          if reply == {:error, :stale_watch_state}, do: :atomics.add(stale_seen, 1, 1)
        end
      })

    ack_message_on_cmft!(ctx, task, sec_nudge, sec_pid, sec_session)
    send(proxy, {:reconcile_watch, watch, cap})
    settle()
    advance_and_settle!(60_000)

    assert :atomics.get(stale_seen, 1) == 1
    assert notifies(ctx.group, task.cid) == []
    assert FaultyAgentDelivery.notify_count(ctx.router_id) == router_wakes_before_deact
    {:ok, conv_after} = get_conv_as_watch(task.owner)
    assert get_in(conv_after, ["metadata", TaskWorkerWatch.quiet_key(), sec_pid]) == nil
    refute Map.has_key?(:sys.get_state(watch).workers, {ctx.worker_id, sec_session})

    # Real target same-slot recreate: deactivate target secondary worker and recreate the SAME target_key slot.
    CmftMachine.turn(false)
    task2 = create_standard_task!(ctx, "same-slot-recreate")
    sec2_session = Ids.new_session_id()

    {:ok, sec2_p} =
      ConversationServer.ensure_group_conversation_agent_participant(ctx.group, task2.cid, %{
        "actor_type" => "agent",
        "agent_id" => ctx.worker_id,
        "role_label" => "worker",
        "target_key" => "secondary",
        "payload" => %{"session_id" => sec2_session}
      })

    sec2_pid = sec2_p["participant_id"]
    reconcile_builtin_watch!(task2.owner)
    CmftMachine.turn(true)

    {:ok, sec2_del} =
      ConversationServer.append_group_conversation_agent_message(
        ctx.group,
        task2.cid,
        ctx.router_id,
        %{
          "client_request_id" => "del-sec-recreate",
          "content" => "secondary recreate work",
          "mentions" => %{"participant_ids" => [sec2_pid]},
          "delivery_filter" => %{"participant_ids" => [sec2_pid]}
        }
      )

    ack_message_on_cmft!(ctx, task2, sec2_del, sec2_pid, sec2_session)
    notify_activity!(ctx.worker_id, sec2_session)
    advance_and_settle!(60_000)

    assert [nudge2] =
             Enum.filter(
               nudges(ctx.group, task2.cid),
               &(get_in(&1, ["metadata", "task_worker_watch", "target_participant_id"]) ==
                   sec2_pid)
             )

    suspend_builtin_watch!(task2.owner)
    stale2 = :atomics.new(1, [])
    once2 = :atomics.new(1, [])
    recreated_session = Ids.new_session_id()
    recreated_holder = :ets.new(:recreated_slot, [:public, :set])
    {:ok, conv2_before} = get_conv_as_watch(task2.owner)
    rev2_before = conv2_before["membership_revision"] || 0
    tail2_before = conv2_before["message_tail_seq"]
    router_wakes_before_recreate = FaultyAgentDelivery.notify_count(ctx.router_id)

    try do
      {proxy2, watch2, cap2} =
        start_proxy_watch!(ctx, task2, %{
          before_guard_send: fn guard ->
            if guard["target_participant_id"] == sec2_pid and
                 :atomics.compare_exchange(once2, 1, 0, 1) == :ok do
              {:ok, _} =
                ConversationServer.deactivate_group_conversation_participant(
                  ctx.group,
                  task2.cid,
                  sec2_pid
                )

              {:ok, recreated} =
                ConversationServer.ensure_group_conversation_agent_participant(
                  ctx.group,
                  task2.cid,
                  %{
                    "actor_type" => "agent",
                    "agent_id" => ctx.worker_id,
                    "role_label" => "worker",
                    "target_key" => "secondary",
                    "payload" => %{"session_id" => recreated_session}
                  }
                )

              :ets.insert(
                recreated_holder,
                {:slot, recreated["participant_id"], get_in(recreated, ["payload", "session_id"])}
              )
            end
          end,
          after_guard_reply: fn reply ->
            if reply == {:error, :stale_watch_state}, do: :atomics.add(stale2, 1, 1)
          end
        })

      ack_message_on_cmft!(ctx, task2, nudge2, sec2_pid, sec2_session)
      send(proxy2, {:reconcile_watch, watch2, cap2})
      settle()
      advance_and_settle!(60_000)

      [{:slot, recreated_pid, recreated_sid}] = :ets.lookup(recreated_holder, :slot)
      assert recreated_pid == sec2_pid
      assert recreated_sid == recreated_session
      assert recreated_sid != sec2_session
      {:ok, conv2_after} = get_conv_as_watch(task2.owner)
      assert (conv2_after["membership_revision"] || 0) > rev2_before
      assert conv2_after["message_tail_seq"] == tail2_before
      assert :atomics.get(stale2, 1) == 1
      assert notifies(ctx.group, task2.cid) == []
      assert FaultyAgentDelivery.notify_count(ctx.router_id) == router_wakes_before_recreate
      workers2 = :sys.get_state(watch2).workers
      refute Map.has_key?(workers2, {ctx.worker_id, sec2_session})
      assert Map.has_key?(workers2, {ctx.worker_id, recreated_session})
    after
      :ets.delete(recreated_holder)
    end

    # Dual-worker primary & secondary both notify on same epoch with distinct idempotency keys.
    CmftMachine.turn(false)
    task3 = create_standard_task!(ctx, "dual-both-ok")
    sec3_session = Ids.new_session_id()

    {:ok, sec3_p} =
      ConversationServer.ensure_group_conversation_agent_participant(ctx.group, task3.cid, %{
        "actor_type" => "agent",
        "agent_id" => ctx.worker_id,
        "role_label" => "worker",
        "target_key" => "secondary",
        "payload" => %{"session_id" => sec3_session}
      })

    sec3_pid = sec3_p["participant_id"]
    CmftMachine.turn(true)

    {:ok, both_del} =
      ConversationServer.append_group_conversation_agent_message(
        ctx.group,
        task3.cid,
        ctx.router_id,
        %{
          "client_request_id" => "del-both",
          "content" => "both workers work",
          "mentions" => %{"participant_ids" => [task3.worker_pid, sec3_pid]},
          "delivery_filter" => %{"participant_ids" => [task3.worker_pid, sec3_pid]}
        }
      )

    ack_message_on_cmft!(ctx, task3, both_del, task3.worker_pid, task3.worker_session_id)
    ack_message_on_cmft!(ctx, task3, both_del, sec3_pid, sec3_session)
    notify_activity!(ctx.worker_id, task3.worker_session_id)
    notify_activity!(ctx.worker_id, sec3_session)
    advance_and_settle!(60_000)

    n3_list = nudges(ctx.group, task3.cid)

    p_nudge =
      Enum.find(
        n3_list,
        &(get_in(&1, ["metadata", "task_worker_watch", "target_participant_id"]) ==
            task3.worker_pid)
      )

    s_nudge =
      Enum.find(
        n3_list,
        &(get_in(&1, ["metadata", "task_worker_watch", "target_participant_id"]) == sec3_pid)
      )

    assert p_nudge && s_nudge

    ack_message_on_cmft!(ctx, task3, p_nudge, task3.worker_pid, task3.worker_session_id)
    ack_message_on_cmft!(ctx, task3, s_nudge, sec3_pid, sec3_session)
    notify_activity!(ctx.worker_id, task3.worker_session_id)
    notify_activity!(ctx.worker_id, sec3_session)
    advance_and_settle!(60_000)

    both_notices = notifies(ctx.group, task3.cid)
    assert length(both_notices) == 2
    keys = Enum.map(both_notices, & &1["idempotency_key"]) |> Enum.sort()

    assert keys == [
             "task-worker-watch:notify:#{both_del["seq"]}",
             "task-worker-watch:notify:#{both_del["seq"]}:#{sec3_pid}"
           ]
  end

  test "real ConversationActor translates ConversationStore.load_raw failure into {:watch_guard_read_failed, _}; quiet-only & reply reject :stale_watch_state",
       ctx do
    CmftMachine.turn(false)
    task = create_standard_task!(ctx, "actor-guard-load-fail")
    CmftMachine.turn(true)

    router_pid = router_participant_id!(task.owner, ctx.router_id)
    {:ok, conv} = get_conv_as_watch(task.owner)

    guard = %{
      "expected_worker_agent_id" => ctx.worker_id,
      "expected_target_worker_agent_id" => ctx.worker_id,
      "expected_worker_session_id" => task.worker_session_id,
      "expected_run_ended_seq" => conv["run_ended_seq"],
      "expected_tail_seq" => conv["message_tail_seq"],
      "expected_membership_revision" => conv["membership_revision"] || 0,
      "target_participant_id" => task.worker_pid,
      "expected_quiet_seq" => nil
    }

    attrs = fn key, g ->
      %{
        "idempotency_key" => key,
        "role_label" => "runtime",
        "content" => "advisory",
        "metadata" => %{"message_type" => TaskWorkerWatch.notify_type()},
        "watch_guard" => g
      }
    end

    # Swap store_pid to a failing store responder to verify real ConversationActor error translation.
    {:ok, bad_store} =
      Task.start_link(fn ->
        receive do
          {:"$gen_call", from, :load_raw} -> GenServer.reply(from, {:error, :db_unavailable})
        end
      end)

    orig_store = :sys.get_state(task.owner).store_pid
    :sys.replace_state(task.owner, &%{&1 | store_pid: bad_store})

    try do
      assert {:error, {:watch_guard_read_failed, :db_unavailable}} =
               send_as_watch(task.owner, router_pid, attrs.("g-load-fail", guard))
    after
      :sys.replace_state(task.owner, &%{&1 | store_pid: orig_store})
    end

    # Quiet-only metadata change (tail_seq unchanged) -> :stale_watch_state.
    {:ok, _wake_msg} =
      send_as_watch(task.owner, task.worker_pid, %{
        "idempotency_key" => "task-loop-wake:loop:lp1_test:wake1",
        "role_label" => "runtime",
        "content" => "loop wake",
        "source_message_id" => "loop:lp1_test:wake1",
        "metadata" => %{"message_type" => "task_loop_wake"}
      })

    {:ok, conv_q} = get_conv_as_watch(task.owner)
    guard_q = Map.put(guard, "expected_tail_seq", conv_q["message_tail_seq"])

    assert {:ok, _} =
             ConversationServer.task_loop_quiet(
               ctx.group,
               task.cid,
               ctx.worker_id,
               task.worker_session_id,
               ["loop:lp1_test:wake1"]
             )

    assert {:error, :stale_watch_state} =
             send_as_watch(task.owner, router_pid, attrs.("g-quiet", guard_q))

    # Concurrent real Worker reply (direct watch_guard rejection + end-to-end Watch intercept -> 0 false notify).
    {:ok, conv_before_reply} = get_conv_as_watch(task.owner)

    guard_reply = %{
      guard
      | "expected_tail_seq" => conv_before_reply["message_tail_seq"],
        "expected_quiet_seq" =>
          get_in(conv_before_reply, ["metadata", TaskWorkerWatch.quiet_key(), task.worker_pid])
    }

    {:ok, _worker_reply} =
      ConversationServer.append_group_conversation_agent_message(
        ctx.group,
        task.cid,
        ctx.worker_id,
        %{
          "client_request_id" => "worker-reply-direct",
          "content" => "Done checking support queue"
        }
      )

    assert {:error, :stale_watch_state} =
             send_as_watch(task.owner, router_pid, attrs.("g-reply-direct", guard_reply))

    # End-to-end Watch intercept: worker replies right before guarded send -> :stale_watch_state & 0 notify.
    task_r = create_standard_task!(ctx, "e2e-worker-reply-guard")

    ack_message_on_cmft!(
      ctx,
      task_r,
      task_r.delegation_msg,
      task_r.worker_pid,
      task_r.worker_session_id
    )

    notify_activity!(ctx.worker_id, task_r.worker_session_id)
    advance_and_settle!(60_000)
    assert [nudge_r] = nudges(ctx.group, task_r.cid)

    suspend_builtin_watch!(task_r.owner)
    reply_once = :atomics.new(1, [])
    reply_stale = :atomics.new(1, [])

    {proxy_r, watch_r, cap_r} =
      start_proxy_watch!(ctx, task_r, %{
        before_guard_send: fn _g ->
          if :atomics.compare_exchange(reply_once, 1, 0, 1) == :ok do
            {:ok, _} =
              ConversationServer.append_group_conversation_agent_message(
                ctx.group,
                task_r.cid,
                ctx.worker_id,
                %{
                  "client_request_id" => "worker-reply-e2e",
                  "content" => "Completed before alert"
                }
              )
          end
        end,
        after_guard_reply: fn reply ->
          if reply == {:error, :stale_watch_state}, do: :atomics.add(reply_stale, 1, 1)
        end
      })

    ack_message_on_cmft!(ctx, task_r, nudge_r, task_r.worker_pid, task_r.worker_session_id)
    send(proxy_r, {:reconcile_watch, watch_r, cap_r})
    settle()
    advance_and_settle!(60_000)
    assert :atomics.get(reply_stale, 1) == 1
    assert notifies(ctx.group, task_r.cid) == []
  end

  # -- 6. 6x watch_guard_read_failed exact count + P1 #2 stale->reconcile_retry --

  test "watch_guard_read_failed 6 consecutive failures (0 notify) recover on exact 7th attempt (1 notify)",
       ctx do
    CmftMachine.turn(false)
    task = create_standard_task!(ctx, "guard-read-fail-6")
    CmftMachine.turn(true)

    ack_message_on_cmft!(ctx, task, task.delegation_msg, task.worker_pid, task.worker_session_id)
    notify_activity!(ctx.worker_id, task.worker_session_id)
    advance_and_settle!(60_000)
    assert [nudge] = nudges(ctx.group, task.cid)

    suspend_builtin_watch!(task.owner)
    guard_fails = :atomics.new(1, [])
    :atomics.put(guard_fails, 1, 6)
    attempts = :atomics.new(1, [])

    {proxy, watch, cap} =
      start_proxy_watch!(ctx, task, %{
        guard_fails: guard_fails,
        guard_attempts: attempts
      })

    ack_message_on_cmft!(ctx, task, nudge, task.worker_pid, task.worker_session_id)
    send(proxy, {:reconcile_watch, watch, cap})
    settle()

    # Initial grace (attempt 1 fails), then 5 backoff retries (attempts 2..6 fail) -> still 0 notifies.
    advance_and_settle!(60_000)
    assert :atomics.get(attempts, 1) == 1
    assert notifies(ctx.group, task.cid) == []

    for {delay, expected_attempt} <- Enum.zip([5_000, 15_000, 30_000, 60_000, 60_000], 2..6) do
      advance_and_settle!(delay)
      assert :atomics.get(attempts, 1) == expected_attempt
      assert notifies(ctx.group, task.cid) == []
    end

    # 7th attempt succeeds with no new events -> exactly 1 notify!
    advance_and_settle!(60_000)
    assert :atomics.get(attempts, 1) == 7
    assert length(notifies(ctx.group, task.cid)) == 1
  end

  test "P1 #2: stale_watch_state followed by transient get_conversation and task_worker_identities errors recovers via reconcile_retry without unwatching",
       ctx do
    CmftMachine.turn(false)
    task = create_standard_task!(ctx, "reconcile-retry-active")
    CmftMachine.turn(true)

    ack_message_on_cmft!(ctx, task, task.delegation_msg, task.worker_pid, task.worker_session_id)
    notify_activity!(ctx.worker_id, task.worker_session_id)
    advance_and_settle!(60_000)
    assert [nudge] = nudges(ctx.group, task.cid)

    suspend_builtin_watch!(task.owner)
    stale_once = :atomics.new(1, [])
    :atomics.put(stale_once, 1, 1)
    conv_fails = :atomics.new(1, [])
    roster_fails = :atomics.new(1, [])

    {proxy, watch, cap} =
      start_proxy_watch!(ctx, task, %{
        inject_stale_once: stale_once,
        on_stale_injected: fn ->
          :atomics.put(conv_fails, 1, 2)
          :atomics.put(roster_fails, 1, 2)
        end,
        conv_fails: conv_fails,
        roster_fails: roster_fails
      })

    ack_message_on_cmft!(ctx, task, nudge, task.worker_pid, task.worker_session_id)
    send(proxy, {:reconcile_watch, watch, cap})
    settle()

    # Grace fires -> proxy returns :stale_watch_state -> do_reconcile hits 2x get_conversation error
    # and 2x task_worker_identities error -> must NOT unwatch, must arm reconcile_retry.
    advance_and_settle!(60_000)
    assert notifies(ctx.group, task.cid) == []
    assert Map.has_key?(:sys.get_state(watch).workers, {ctx.worker_id, task.worker_session_id})

    # Advance through the 4 transient reconcile retries (5s, 15s, 30s, 60s) with NO new events.
    for delay <- [5_000, 15_000, 30_000, 60_000] do
      advance_and_settle!(delay)
    end

    assert :atomics.get(conv_fails, 1) == 0
    assert :atomics.get(roster_fails, 1) == 0

    # After reconcile succeeds, stop re-arms and delivers exactly 1 notification!
    advance_and_settle!(60_000)
    assert length(notifies(ctx.group, task.cid)) == 1

    # Part B: deactivated secondary worker + transient roster errors -> 0 notifications & removed.
    task2 = create_standard_task!(ctx, "reconcile-retry-deactivated")
    sec_session = Ids.new_session_id()

    {:ok, sec_p} =
      ConversationServer.ensure_group_conversation_agent_participant(ctx.group, task2.cid, %{
        "actor_type" => "agent",
        "agent_id" => ctx.worker_id,
        "role_label" => "worker",
        "target_key" => "sec2",
        "payload" => %{"session_id" => sec_session}
      })

    sec_pid = sec_p["participant_id"]
    reconcile_builtin_watch!(task2.owner)
    settle()

    {:ok, sec_del} =
      ConversationServer.append_group_conversation_agent_message(
        ctx.group,
        task2.cid,
        ctx.router_id,
        %{
          "client_request_id" => "del-sec2",
          "content" => "secondary worker work",
          "mentions" => %{"participant_ids" => [sec_pid]},
          "delivery_filter" => %{"participant_ids" => [sec_pid]}
        }
      )

    ack_message_on_cmft!(ctx, task2, sec_del, sec_pid, sec_session)
    notify_activity!(ctx.worker_id, sec_session)
    advance_and_settle!(60_000)

    [nudge2] =
      Enum.filter(
        nudges(ctx.group, task2.cid),
        &(get_in(&1, ["metadata", "task_worker_watch", "target_participant_id"]) == sec_pid)
      )

    suspend_builtin_watch!(task2.owner)
    conv_fails2 = :atomics.new(1, [])
    roster_fails2 = :atomics.new(1, [])
    hook_hits2 = :atomics.new(1, [])

    {proxy2, watch2, cap2} =
      start_proxy_watch!(ctx, task2, %{
        before_guard_send: fn _guard ->
          :atomics.add(hook_hits2, 1, 1)

          {:ok, _} =
            ConversationServer.deactivate_group_conversation_participant(
              ctx.group,
              task2.cid,
              sec_pid
            )

          :atomics.put(conv_fails2, 1, 2)
          :atomics.put(roster_fails2, 1, 2)
        end,
        conv_fails: conv_fails2,
        roster_fails: roster_fails2
      })

    ack_message_on_cmft!(ctx, task2, nudge2, sec_pid, sec_session)
    send(proxy2, {:reconcile_watch, watch2, cap2})
    settle()

    advance_and_settle!(60_000)
    for delay <- [5_000, 15_000, 30_000, 60_000], do: advance_and_settle!(delay)
    assert :atomics.get(hook_hits2, 1) == 1
    assert :atomics.get(conv_fails2, 1) == 0
    assert :atomics.get(roster_fails2, 1) == 0
    advance_and_settle!(60_000)
    assert notifies(ctx.group, task2.cid) == []
    refute Map.has_key?(:sys.get_state(watch2).workers, {ctx.worker_id, sec_session})
  end

  test "cold-start reconcile_retry survives roster->conv transient failures; QuickCua/TaskRequest do not arm reconcile_retry",
       ctx do
    task = create_standard_task!(ctx, "cold-start-reconcile")
    ack_message_on_cmft!(ctx, task, task.delegation_msg, task.worker_pid, task.worker_session_id)
    notify_activity!(ctx.worker_id, task.worker_session_id)
    advance_and_settle!(60_000)
    assert [nudge] = nudges(ctx.group, task.cid)

    suspend_builtin_watch!(task.owner)
    ack_message_on_cmft!(ctx, task, nudge, task.worker_pid, task.worker_session_id)

    roster_fails = :atomics.new(1, [])
    :atomics.put(roster_fails, 1, 1)
    conv_fails = :atomics.new(1, [])
    :atomics.put(conv_fails, 1, 0)

    {proxy, watch, cap} =
      start_proxy_watch!(ctx, task, %{
        roster_fails: roster_fails,
        on_roster_fail: fn -> :atomics.put(conv_fails, 1, 1) end,
        conv_fails: conv_fails
      })

    send(proxy, {:reconcile_watch, watch, cap})
    settle()

    st1 = :sys.get_state(watch)
    assert st1.delegator_agent_id == nil
    assert st1.workers == %{}
    assert {_, _, 1} = st1.reconcile_retry

    # 5s retry hits get_conversation error -> must NOT drop retry chain, must escalate to attempt 2 (15s).
    advance_and_settle!(5_000)
    assert :atomics.get(conv_fails, 1) == 0
    st2 = :sys.get_state(watch)
    assert st2.delegator_agent_id == nil
    assert {_, _, 2} = st2.reconcile_retry

    # 15s retry succeeds -> reconcile_retry cleared, worker attached, no second manual reconcile!
    advance_and_settle!(15_000)
    st3 = :sys.get_state(watch)
    assert st3.reconcile_retry == nil
    assert Map.has_key?(st3.workers, {ctx.worker_id, task.worker_session_id})

    # Remaining grace completes (total 60s from nudge) -> exactly 1 notification!
    advance_and_settle!(60_000)
    assert [notice] = notifies(ctx.group, task.cid)

    assert get_in(notice, ["metadata", "task_worker_watch", "reason"]) ==
             "external_worker_unconfirmed_after_reminder"

    # Negative cold-start: QuickCua & TaskRequest hitting roster error must NOT arm reconcile_retry.
    for {label, meta_key, meta_val} <- [
          {"cold-quick-cua", "quick_cua_direct", true},
          {"cold-task-req", "task_request", %{"id" => "tr-cold"}}
        ] do
      neg_task = create_standard_task!(ctx, label)

      {:ok, _} =
        ConversationServer.update_group_conversation_metadata_key(
          ctx.group,
          neg_task.cid,
          meta_key,
          meta_val
        )

      suspend_builtin_watch!(neg_task.owner)
      rf = :atomics.new(1, [])
      :atomics.put(rf, 1, 1)
      {p_neg, w_neg, c_neg} = start_proxy_watch!(ctx, neg_task, %{roster_fails: rf})
      send(p_neg, {:reconcile_watch, w_neg, c_neg})
      settle()
      assert :sys.get_state(w_neg).reconcile_retry == nil
    end
  end

  test "6 consecutive PG external_shell_input_committed? failures + duplicate stops recover on 7th attempt",
       ctx do
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FaultyAgentDelivery)
    CmftMachine.turn(false)
    task = create_standard_task!(ctx, "pg-retry-6")
    CmftMachine.turn(true)

    ack_message_on_cmft!(ctx, task, task.delegation_msg, task.worker_pid, task.worker_session_id)
    notify_activity!(ctx.worker_id, task.worker_session_id)
    advance_and_settle!(60_000)
    assert [nudge] = nudges(ctx.group, task.cid)

    FaultyAgentDelivery.set_faults(6)
    ack_message_on_cmft!(ctx, task, nudge, task.worker_pid, task.worker_session_id)
    notify_activity!(ctx.worker_id, task.worker_session_id)

    advance_and_settle!(60_000)
    assert notifies(ctx.group, task.cid) == []

    for delay <- [5_000, 15_000, 30_000, 60_000, 60_000] do
      notify_activity!(ctx.worker_id, task.worker_session_id)
      advance_and_settle!(delay)
      assert notifies(ctx.group, task.cid) == []
    end

    advance_and_settle!(60_000)
    assert FaultyAgentDelivery.calls() == 7
    assert length(notifies(ctx.group, task.cid)) == 1
  end

  # -- 7. Real ETS delete_object concurrency + P1 #1 permanent error & N-1 zero-loop --

  test "lazy ETS delete_object evicts expired entries and preserves concurrent fresh put/taken",
       ctx do
    sid = Ids.new_session_id()

    old = %{
      "agent_id" => ctx.worker_id,
      "session_id" => sid,
      "phase" => "thinking",
      "sequence" => 1
    }

    fresh = %{
      "agent_id" => ctx.worker_id,
      "session_id" => sid,
      "phase" => "messaging",
      "sequence" => 2
    }

    # 1. Normal expiry without concurrent write evicts both tables.
    :ok = ActivitySurface.put(old)
    :ok = ExternalTurnSources.taken(ctx.worker_id, sid, "src-expired")
    SystemsClock.advance(31 * 60_000)
    assert ActivitySurface.get_session(ctx.worker_id, sid) == nil
    assert ExternalTurnSources.list(ctx.worker_id, sid) == []

    # 2. Concurrent race: capture stale record tuple, fresh write lands, production resolve_* calls delete_object(stale) and keeps fresh!
    :ok = ActivitySurface.put(old)
    :ok = ExternalTurnSources.taken(ctx.worker_id, sid, "src-old")
    [stale_act_rec] = SystemsRuntime.ETS.lookup(ActivitySurface, {ctx.worker_id, sid})
    [stale_src_rec] = SystemsRuntime.ETS.lookup(ExternalTurnSources, {ctx.worker_id, sid})

    SystemsClock.advance(31 * 60_000)
    :ok = ActivitySurface.put(fresh)
    :ok = ExternalTurnSources.taken(ctx.worker_id, sid, "src-fresh")

    now = SystemsClock.monotonic_time(:millisecond)
    assert ActivitySurface.resolve_session_record(stale_act_rec, now) == nil
    assert ExternalTurnSources.resolve_entry(stale_src_rec, now) == {[], %{}, false}
    assert ActivitySurface.get_session(ctx.worker_id, sid)["sequence"] == 2
    assert ExternalTurnSources.list(ctx.worker_id, sid) == ["src-fresh"]
  end

  test "P1 #1: permanent errors (:session_activity_not_configured, {:bad_request, invalid/archived}) and N-1 missing callback do not loop",
       ctx do
    SystemsRuntime.put_env(:salix_im, :session_activity_mod, CustomSessionActivity)

    for perm_err <- [
          :session_activity_not_configured,
          {:bad_request, "invalid session_id"},
          {:bad_request, "agent is archived"}
        ] do
      CustomSessionActivity.set(%{calls: 0, get_fun: fn _a, _s, _c -> {:error, perm_err} end})

      _task =
        create_standard_task!(ctx, "perm-#{SystemsRuntime.Proc.unique_integer([:positive])}")

      settle()
      calls_initial = CustomSessionActivity.get_cfg().calls
      assert calls_initial > 0
      for delay <- [5_000, 15_000, 30_000, 60_000, 60_000], do: advance_and_settle!(delay)
      assert CustomSessionActivity.get_cfg().calls == calls_initial
    end

    # N-1 missing external_shell_input_committed? callback settles to :acted with ZERO retry loop!
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, LegacyAgentDelivery)

    CustomSessionActivity.set(%{
      calls: 0,
      get_fun: fn a, s, _c -> Salix.Bindings.IMSessionActivity.get(a, s) end
    })

    CmftMachine.turn(false)
    task = create_standard_task!(ctx, "n-minus-1-no-loop")
    CmftMachine.turn(true)

    ack_message_on_cmft!(ctx, task, task.delegation_msg, task.worker_pid, task.worker_session_id)
    notify_activity!(ctx.worker_id, task.worker_session_id)
    advance_and_settle!(60_000)
    assert [nudge] = nudges(ctx.group, task.cid)

    ack_message_on_cmft!(ctx, task, nudge, task.worker_pid, task.worker_session_id)
    notify_activity!(ctx.worker_id, task.worker_session_id)
    advance_and_settle!(60_000)
    assert notifies(ctx.group, task.cid) == []

    # Watch must be settled (:acted), NOT looping in :evidence_retry across backoff intervals!
    calls_after_grace = CustomSessionActivity.get_cfg().calls
    for delay <- [5_000, 15_000, 30_000, 60_000, 60_000], do: advance_and_settle!(delay)
    assert CustomSessionActivity.get_cfg().calls == calls_after_grace
    assert notifies(ctx.group, task.cid) == []
  end

  # -- 8. Eligibility & negative invariants --

  test "external_shell_input_committed? rejects cloud queued (queue_id != nil) and cloud non-queued (last_seq > 0)",
       ctx do
    CmftMachine.turn(false)
    task = create_standard_task!(ctx, "pg-neg")
    CmftMachine.turn(true)

    ack_message_on_cmft!(ctx, task, task.delegation_msg, task.worker_pid, task.worker_session_id)

    {:ok, src_id} =
      ConversationSourceIdentity.encode(
        task.cid,
        task.delegation_msg["message_id"],
        task.worker_pid,
        nil
      )

    assert {:ok, true} =
             InternalSessionStore.external_shell_input_committed?(
               ctx.worker_id,
               task.worker_session_id,
               src_id
             )

    Repo.query!(
      "UPDATE salix_session_input_dedupe SET queue_id = 1 WHERE agent_id = $1 AND session_id = $2",
      [ctx.worker_id, task.worker_session_id]
    )

    assert {:ok, false} =
             InternalSessionStore.external_shell_input_committed?(
               ctx.worker_id,
               task.worker_session_id,
               src_id
             )

    Repo.query!(
      "UPDATE salix_session_input_dedupe SET queue_id = NULL WHERE agent_id = $1 AND session_id = $2",
      [ctx.worker_id, task.worker_session_id]
    )

    Repo.query!(
      "UPDATE salix_sessions SET last_seq = 1 WHERE agent_id = $1 AND session_id = $2",
      [ctx.worker_id, task.worker_session_id]
    )

    assert {:ok, false} =
             InternalSessionStore.external_shell_input_committed?(
               ctx.worker_id,
               task.worker_session_id,
               src_id
             )
  end

  test "collaborative, privacy, quick_cua, task_request, and child tasks remain untouched (0 PG external_shell_input_committed? queries)",
       ctx do
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FaultyAgentDelivery)
    FaultyAgentDelivery.set_faults(0)
    parent = create_standard_task!(ctx, "neg-parent")

    meta_cases = [
      {"collab", "collaboration", %{"mode" => "shared"}},
      {"privacy", "privacy_cft", %{"chat_id" => "pc1"}},
      {"quick_cua", "quick_cua_direct", true},
      {"task_request", "task_request", %{"id" => "tr1"}}
    ]

    for {label, meta_key, meta_val} <- meta_cases do
      task = create_standard_task!(ctx, "neg-#{label}")

      {:ok, _} =
        ConversationServer.update_group_conversation_metadata_key(
          ctx.group,
          task.cid,
          meta_key,
          meta_val
        )

      reconcile_builtin_watch!(task.owner)
      settle()

      ack_message_on_cmft!(
        ctx,
        task,
        task.delegation_msg,
        task.worker_pid,
        task.worker_session_id
      )

      notify_activity!(ctx.worker_id, task.worker_session_id)
      advance_and_settle!(60_000)

      case nudges(ctx.group, task.cid) do
        [nudge] ->
          ack_message_on_cmft!(ctx, task, nudge, task.worker_pid, task.worker_session_id)
          notify_activity!(ctx.worker_id, task.worker_session_id)
          advance_and_settle!(120_000)

          refute Enum.any?(
                   notifies(ctx.group, task.cid),
                   &(get_in(&1, ["metadata", "task_worker_watch", "reason"]) ==
                       "external_worker_unconfirmed_after_reminder")
                 )

        [] ->
          :ok
      end

      assert {label, FaultyAgentDelivery.calls()} == {label, 0}
    end

    child_task =
      create_standard_task!(ctx, "neg-child", %{
        "worker_child_task" => %{
          "report_to" => "parent_task",
          "origin_task_conversation_id" => parent.cid
        }
      })

    settle()

    ack_message_on_cmft!(
      ctx,
      child_task,
      child_task.delegation_msg,
      child_task.worker_pid,
      child_task.worker_session_id
    )

    notify_activity!(ctx.worker_id, child_task.worker_session_id)
    advance_and_settle!(60_000)

    case nudges(ctx.group, child_task.cid) do
      [nudge] ->
        ack_message_on_cmft!(
          ctx,
          child_task,
          nudge,
          child_task.worker_pid,
          child_task.worker_session_id
        )

        notify_activity!(ctx.worker_id, child_task.worker_session_id)
        advance_and_settle!(120_000)

        refute Enum.any?(
                 notifies(ctx.group, child_task.cid),
                 &(get_in(&1, ["metadata", "task_worker_watch", "reason"]) ==
                     "external_worker_unconfirmed_after_reminder")
               )

      [] ->
        :ok
    end

    # Non-same-version / non-standard paths must hit 0 external_shell_input_committed? calls.
    assert FaultyAgentDelivery.calls() == 0
  end

  defp reconcile_builtin_watch!(owner) do
    st = :sys.get_state(owner)
    GenServer.cast(st.worker_watch_pid, {:reconcile, owner, st.worker_watch_capability, false})
    _ = :sys.get_state(st.worker_watch_pid)
    :ok
  end

  # -- Helpers -----------------------------------------------------------------

  defp create_standard_task!(ctx, req_id, extra_attrs \\ %{}) do
    command = "Check support queue #{req_id}"

    attrs =
      Map.merge(
        %{
          "content" => command,
          "client_request_id" => req_id,
          "schedule" => %{"schedule_id" => nil, "command" => command},
          "initial_message_attrs" => %{
            "kind" => "message",
            "actor_type" => "agent",
            "agent_id" => ctx.router_id,
            "content" => command,
            "metadata" => %{"message_type" => "task_command"},
            "client_request_id" => "delegate-" <> req_id,
            "created_at" => SystemsClock.system_time(:millisecond)
          }
        },
        extra_attrs
      )

    {:ok, cid} =
      ConversationServer.reserve_task_conversation_id(
        ctx.group,
        ctx.router_id,
        ctx.worker_id,
        attrs
      )

    {:ok, _conv} =
      TaskConversationInput.create_with_id(
        ctx.group,
        cid,
        ctx.router_id,
        ctx.worker_id,
        attrs
      )

    {:ok, owner} = SalixIM.ConversationPlacement.ensure_started(ctx.group, cid, [])

    {:ok, %{"workers" => [w | _]}} =
      call_as_watch(owner, fn -> ConversationActor.task_worker_identities(owner) end)

    {:ok, msgs} = Conversations.list_group_conversation_messages(ctx.group, cid, limit: 20)
    delegation = List.last(msgs)

    %{
      cid: cid,
      owner: owner,
      worker_pid: w["participant_id"],
      worker_session_id: get_in(w, ["payload", "session_id"]),
      delegation_msg: delegation
    }
  end

  defp cmft_entry(task, msg, worker_pid, worker_session_id) do
    {:ok, src_id} =
      ConversationSourceIdentity.encode(task.cid, msg["message_id"], worker_pid, nil)

    %{
      source_message_id: src_id,
      conversation_source: %{
        "conversation_id" => task.cid,
        "participant_id" => worker_pid,
        "seq" => msg["seq"]
      },
      payload: %{
        session_id: worker_session_id,
        kind: "user",
        role: "user",
        content: msg["content"] || "msg"
      }
    }
  end

  defp ack_message_on_cmft!(ctx, task, msg, worker_pid, worker_session_id) do
    before = CmftMachine.count()
    entry = cmft_entry(task, msg, worker_pid, worker_session_id)
    assert {:ok, :committed, _} = SessionDelivery.stage(ctx.worker_id, entry, cmft_check: true)
    assert CmftMachine.count() == before + 1
    settle()
  end

  defp worker_frontier_seq(agent_id, session_id, participant_id) do
    case Salix.Bindings.IMSessionActivity.get(agent_id, session_id) do
      {:ok, act} -> get_in(act, ["_conversation_sources", participant_id, "seq"])
      _ -> nil
    end
  end

  defp suspend_builtin_watch!(owner) do
    old_watch = :sys.get_state(owner).worker_watch_pid
    if old_watch && Process.alive?(old_watch), do: :sys.suspend(old_watch)
    on_exit(fn -> if old_watch && Process.alive?(old_watch), do: :sys.resume(old_watch) end)
  end

  defp start_proxy_watch!(ctx, task, opts) do
    real_owner = task.owner
    conv_calls = :atomics.new(1, [])
    opts = Map.put(opts, :conv_calls, conv_calls)

    {:ok, proxy} =
      Task.start_link(fn ->
        proxy_loop(real_owner, opts)
      end)

    cap = make_ref()

    {:ok, watch} =
      TaskWorkerWatch.start_link(
        owner: proxy,
        capability: cap,
        group_id: ctx.group,
        conversation_id: task.cid
      )

    {proxy, watch, cap}
  end

  defp proxy_loop(real_owner, opts) do
    receive do
      {:reconcile_watch, watch, cap} ->
        TaskWorkerWatch.reconcile(watch, cap, false)
        proxy_loop(real_owner, opts)

      {:"$gen_call", from, {:conversation_api, :get_conversation} = req} ->
        call_n = :atomics.add_get(opts.conv_calls, 1, 1)

        if opts[:conv_gate_on_call] == call_n do
          if opts[:timeout_entered], do: :atomics.add(opts[:timeout_entered], 1, 1)
          send(opts[:conv_gate_test_pid], {:timeout_conv_entered, self()})

          receive do
            {:release_conv_gate} -> :ok
          end
        end

        reply =
          if opts[:conv_fails] && :atomics.sub_get(opts[:conv_fails], 1, 1) >= 0 do
            {:error, :injected_conv_error}
          else
            if opts[:conv_fails], do: :atomics.put(opts[:conv_fails], 1, 0)
            call_as_watch(real_owner, fn -> GenServer.call(real_owner, req) end)
          end

        GenServer.reply(from, reply)
        proxy_loop(real_owner, opts)

      {:"$gen_call", from, {:conversation_api, :task_worker_identities} = req} ->
        reply =
          if opts[:roster_fails] && :atomics.sub_get(opts[:roster_fails], 1, 1) >= 0 do
            if opts[:on_roster_fail], do: opts[:on_roster_fail].()
            {:error, :injected_roster_error}
          else
            if opts[:roster_fails], do: :atomics.put(opts[:roster_fails], 1, 0)
            call_as_watch(real_owner, fn -> GenServer.call(real_owner, req) end)
          end

        GenServer.reply(from, reply)
        proxy_loop(real_owner, opts)

      {:"$gen_call", from,
       {:conversation_api, {:send_system_message, _pid, %{"watch_guard" => guard}}} = req} ->
        if opts[:guard_attempts], do: :atomics.add(opts[:guard_attempts], 1, 1)

        reply =
          cond do
            opts[:inject_stale_once] && :atomics.sub_get(opts[:inject_stale_once], 1, 1) >= 0 ->
              if opts[:on_stale_injected], do: opts[:on_stale_injected].()
              {:error, :stale_watch_state}

            opts[:guard_fails] && :atomics.sub_get(opts[:guard_fails], 1, 1) >= 0 ->
              {:error, {:watch_guard_read_failed, :injected_store_error}}

            true ->
              if opts[:guard_fails], do: :atomics.put(opts[:guard_fails], 1, 0)
              if opts[:before_guard_send], do: opts[:before_guard_send].(guard)
              call_as_watch(real_owner, fn -> GenServer.call(real_owner, req) end)
          end

        if opts[:after_guard_reply], do: opts[:after_guard_reply].(reply)
        GenServer.reply(from, reply)
        proxy_loop(real_owner, opts)

      {:"$gen_call", from, req} ->
        reply = call_as_watch(real_owner, fn -> GenServer.call(real_owner, req) end)
        GenServer.reply(from, reply)
        proxy_loop(real_owner, opts)
    end
  end

  defp notify_activity!(agent_id, session_id) do
    Phoenix.PubSub.broadcast(
      SalixWeb.PubSub,
      SalixWeb.PubSubNotifier.session_activity_topic(agent_id, session_id),
      {:session_activity_updated, agent_id, session_id}
    )

    settle()
  end

  defp advance_and_settle!(ms) do
    SystemsClock.advance(ms)
    settle()
  end

  defp call_as_watch(owner, fun) do
    caller = self()
    prev = :sys.get_state(owner).worker_watch_pid
    :sys.replace_state(owner, &%{&1 | worker_watch_pid: caller})

    try do
      fun.()
    after
      :sys.replace_state(owner, &%{&1 | worker_watch_pid: prev})
    end
  end

  defp get_conv_as_watch(owner),
    do: call_as_watch(owner, fn -> ConversationActor.get_conversation(owner) end)

  defp send_as_watch(owner, participant_id, attrs),
    do:
      call_as_watch(owner, fn ->
        ConversationActor.send_system_message(owner, participant_id, attrs)
      end)

  defp nudges(group, cid) do
    {:ok, msgs} = Conversations.list_group_conversation_messages(group, cid, limit: 50)
    Enum.filter(msgs, &(get_in(&1, ["metadata", "message_type"]) == TaskWorkerWatch.nudge_type()))
  end

  defp notifies(group, cid) do
    {:ok, msgs} = Conversations.list_group_conversation_messages(group, cid, limit: 50)

    Enum.filter(
      msgs,
      &(get_in(&1, ["metadata", "message_type"]) == TaskWorkerWatch.notify_type())
    )
  end

  defp router_participant_id!(owner, router_id) do
    {:ok, p} =
      call_as_watch(owner, fn -> ConversationActor.get_agent_participant(owner, router_id) end)

    p["participant_id"]
  end

  defp session_rows(agent_id, session_id) do
    %{columns: cols, rows: rows} =
      Repo.query!(
        "SELECT revision FROM salix_sessions WHERE agent_id = $1 AND session_id = $2",
        [agent_id, session_id]
      )

    Enum.map(rows, &(Enum.zip(cols, &1) |> Map.new()))
  end

  defp dedupe_count(agent_id, session_id) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM salix_session_input_dedupe WHERE agent_id = $1 AND session_id = $2",
        [agent_id, session_id]
      )

    count
  end

  defp count_pg_tables(fun) do
    ref = make_ref()
    tab = :ets.new(:pg_table_counts, [:public, :set])

    :telemetry.attach(
      ref,
      [:salix_store, :repo, :query],
      fn _ev, _m, meta, _cfg ->
        q = meta[:query] || ""

        for tbl <- [:salix_sessions, :salix_session_input_dedupe, :salix_session_inputs] do
          if String.contains?(q, Atom.to_string(tbl)) do
            :ets.update_counter(tab, tbl, {2, 1}, {tbl, 0})
          end
        end
      end,
      nil
    )

    try do
      res = fun.()
      counts = :ets.tab2list(tab) |> Map.new()
      {res, counts}
    after
      :telemetry.detach(ref)
      :ets.delete(tab)
    end
  end
end
