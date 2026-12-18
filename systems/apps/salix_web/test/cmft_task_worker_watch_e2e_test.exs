defmodule SalixWeb.CmftTaskWorkerWatchE2ETest do
  @moduledoc """
  End-to-end verification of CMFT external worker liveness recheck, same-version
  reminder escalation, ConversationActor `watch_guard`, transient PG failure
  recovery, and task eligibility boundaries.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixWeb", "Elixir.SalixEnv"]

  alias SalixAgent.{ActivitySurface, AgentActor}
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

  alias SalixStore.{Ids, Keys, S3}

  defmodule CmftMachine do
    @on_key {__MODULE__, :on}
    @count_key {__MODULE__, :count}

    def maybe_dispatch_staged_delivery(_agent_id, _entry, _opts) do
      if on?() do
        {:cmft_forward,
         fn ->
           SystemsRuntime.PersistentTerm.put(@count_key, count() + 1)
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

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixIM.TestSupport.Fleet.stop_all!()
    FaultyAgentDelivery.clear()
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
        FaultyAgentDelivery.clear()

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

  test "CMFT 0-token fast turn + idle missing active gets fresh 60s grace and notifies once",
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

    advance_and_settle!(60_000)
    assert [notice] = notifies(ctx.group, task.cid)

    assert get_in(notice, ["metadata", "task_worker_watch", "reason"]) ==
             "external_worker_unconfirmed_after_reminder"
  end

  test "CMFT silent crash without idle (resident working) expires via recheck_liveness + delete_object",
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

    assert {:ok, %{"recheck_liveness" => true}} =
             Salix.Bindings.IMSessionActivity.get(ctx.worker_id, task.worker_session_id)

    notify_activity!(ctx.worker_id, task.worker_session_id)

    # Advance past 10m5s external_recheck_ms -> lazy delete_object evicts ActivitySurface -> arms 60s grace.
    advance_and_settle!(10 * 60_000 + 5_000)
    assert notifies(ctx.group, task.cid) == []
    assert ActivitySurface.get_session(ctx.worker_id, task.worker_session_id) == nil

    advance_and_settle!(60_000)
    assert [notice] = notifies(ctx.group, task.cid)

    assert get_in(notice, ["metadata", "task_worker_watch", "reason"]) ==
             "external_worker_unconfirmed_after_reminder"
  end

  test "watch_guard rejects secondary deactivation and dual-worker primary+secondary both notify with distinct keys",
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

    recreated_session = Ids.new_session_id()
    once = :atomics.new(1, [])

    {proxy, watch, cap} =
      start_proxy_watch!(ctx, task, %{
        before_guard_send: fn _guard ->
          if :atomics.compare_exchange(once, 1, 0, 1) == :ok do
            {:ok, _} =
              ConversationServer.deactivate_group_conversation_participant(
                ctx.group,
                task.cid,
                sec_pid
              )

            {:ok, %{"participant_id" => ^sec_pid}} =
              ConversationServer.ensure_group_conversation_agent_participant(
                ctx.group,
                task.cid,
                %{
                  "actor_type" => "agent",
                  "agent_id" => ctx.worker_id,
                  "role_label" => "worker",
                  "target_key" => "secondary",
                  "payload" => %{"session_id" => recreated_session}
                }
              )
          end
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
    workers = :sys.get_state(watch).workers
    refute Map.has_key?(workers, {ctx.worker_id, sec_session})
    assert Map.has_key?(workers, {ctx.worker_id, recreated_session})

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

    # Worker reply inserted right before guarded send -> :stale_watch_state & 0 notify.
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
        after_guard_reply: fn r ->
          if r == {:error, :stale_watch_state}, do: :atomics.add(reply_stale, 1, 1)
        end
      })

    ack_message_on_cmft!(ctx, task_r, nudge_r, task_r.worker_pid, task_r.worker_session_id)
    send(proxy_r, {:reconcile_watch, watch_r, cap_r})
    settle()
    advance_and_settle!(60_000)
    assert :atomics.get(reply_stale, 1) == 1
    assert notifies(ctx.group, task_r.cid) == []
  end

  test "transient PG external_shell_input_committed? failure + duplicate stop recovers and notifies once",
       ctx do
    CmftMachine.turn(false)
    task = create_standard_task!(ctx, "pg-retry-1")
    CmftMachine.turn(true)
    ack_message_on_cmft!(ctx, task, task.delegation_msg, task.worker_pid, task.worker_session_id)
    notify_activity!(ctx.worker_id, task.worker_session_id)
    advance_and_settle!(60_000)
    assert [nudge] = nudges(ctx.group, task.cid)
    FaultyAgentDelivery.set_faults(1)
    ack_message_on_cmft!(ctx, task, nudge, task.worker_pid, task.worker_session_id)
    notify_activity!(ctx.worker_id, task.worker_session_id)
    advance_and_settle!(60_000)
    assert notifies(ctx.group, task.cid) == []
    notify_activity!(ctx.worker_id, task.worker_session_id)
    advance_and_settle!(5_000)
    assert FaultyAgentDelivery.calls() == 2
    assert length(notifies(ctx.group, task.cid)) == 1
  end

  test "collaborative, privacy, quick_cua, task_request, and child tasks remain untouched (0 PG external_shell_input_committed? queries)",
       ctx do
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
      assert_untouched!(ctx, task, label)
    end

    child_task =
      create_standard_task!(ctx, "neg-child", %{
        "worker_child_task" => %{
          "report_to" => "parent_task",
          "origin_task_conversation_id" => parent.cid
        }
      })

    assert_untouched!(ctx, child_task, "child")
  end

  defp assert_untouched!(ctx, task, label) do
    settle()
    ack_message_on_cmft!(ctx, task, task.delegation_msg, task.worker_pid, task.worker_session_id)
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

  defp suspend_builtin_watch!(owner) do
    old_watch = :sys.get_state(owner).worker_watch_pid
    if old_watch && Process.alive?(old_watch), do: :sys.suspend(old_watch)
    on_exit(fn -> if old_watch && Process.alive?(old_watch), do: :sys.resume(old_watch) end)
  end

  defp start_proxy_watch!(ctx, task, opts) do
    real_owner = task.owner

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

      {:"$gen_call", from,
       {:conversation_api, {:send_system_message, _pid, %{"watch_guard" => guard}}} = req} ->
        if opts[:before_guard_send], do: opts[:before_guard_send].(guard)
        reply = call_as_watch(real_owner, fn -> GenServer.call(real_owner, req) end)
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
end
