defmodule SalixIM.ProactiveReflectionWatchTest do
  use SystemsClock.Case, async: false
  use SalixStore.QueueCase, queues: [:conversation_search_jobs]
  use SalixAgent.TestSupport.Settle

  alias SalixIM.{
    ConversationPlacement,
    ConversationServer,
    Conversations,
    TaskConversationInput,
    TaskWorkerWatch
  }

  alias SalixStore.{CasRecord, Ids, Keys}

  defmodule CaptureAgentDelivery do
    @moduledoc false
    @behaviour SalixIM.Ports.AgentDelivery

    @impl true
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(agent_id, payload, opts) do
      if pid = SystemsRuntime.get_env(:salix_im, :reflection_watch_delivery_test_pid) do
        SystemsRuntime.Proc.send(pid, {:captured_agent_delivery, agent_id, payload, opts})
      end

      {:ok, :created}
    end

    @impl true
    def conversation_progress(_agent_id, _session_id, _participant_id),
      do: {:error, :agent_delivery_not_configured}

    @impl true
    def get_session(_agent_id, _session_id, _opts), do: {:error, :not_implemented}

    @impl true
    def get_session_messages(_agent_id, _session_id), do: {:error, :not_implemented}
  end

  defmodule ReflectionSessionActivity do
    @moduledoc false
    @behaviour SalixIM.Ports.SessionActivity

    use Agent

    def start_link(_opts) do
      Agent.start_link(
        fn -> %{activities: %{}, subscriptions: MapSet.new()} end,
        name: __MODULE__
      )
    end

    def set(agent_id, session_id, state, updated_at, opts \\ []) do
      version = Keyword.get(opts, :version, Integer.to_string(updated_at))
      issue = Keyword.get(opts, :issue)
      sources = Keyword.get(opts, :conversation_sources)

      activity =
        %{
          "state" => state,
          "status" => "",
          "updated_at" => updated_at,
          "version" => version
        }
        |> then(&if(is_binary(issue), do: Map.put(&1, "issue", issue), else: &1))
        |> then(&if(is_map(sources), do: Map.put(&1, "_conversation_sources", sources), else: &1))

      Agent.update(__MODULE__, &put_in(&1, [:activities, {agent_id, session_id}], activity))
    end

    def notify(agent_id, session_id) do
      subs = Agent.get(__MODULE__, & &1.subscriptions)

      for {a, s, pid} <- subs, a == agent_id and s == session_id do
        SystemsRuntime.Proc.send(pid, {:session_activity_updated, agent_id, session_id})
      end

      :ok
    end

    def subscribed?(agent_id, session_id, pid) do
      Agent.get(__MODULE__, &MapSet.member?(&1.subscriptions, {agent_id, session_id, pid}))
    end

    @impl true
    def get(agent_id, session_id) do
      case Agent.get(__MODULE__, &Map.get(&1.activities, {agent_id, session_id})) do
        nil -> {:error, :not_found}
        activity -> {:ok, activity}
      end
    end

    @impl true
    def subscribe(agent_id, session_id) do
      pid = SystemsRuntime.Proc.self()

      Agent.update(
        __MODULE__,
        &%{&1 | subscriptions: MapSet.put(&1.subscriptions, {agent_id, session_id, pid})}
      )

      :ok
    end

    @impl true
    def unsubscribe(agent_id, session_id) do
      pid = SystemsRuntime.Proc.self()

      Agent.update(
        __MODULE__,
        &%{&1 | subscriptions: MapSet.delete(&1.subscriptions, {agent_id, session_id, pid})}
      )

      :ok
    end

    @impl true
    def subscription_auth_recovered?(_agent_id, _activity), do: false
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixIM.TestSupport.Fleet.stop_all!()

    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_agent_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    prev_session_activity = SystemsRuntime.get_env(:salix_im, :session_activity_mod)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, CaptureAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :session_activity_mod, ReflectionSessionActivity)
    SystemsRuntime.put_env(:salix_im, :reflection_watch_delivery_test_pid, self())

    start_supervised!(SalixStore.S3.Fake)
    start_supervised!(SalixAgent.LLM.Mock)
    start_supervised!(ReflectionSessionActivity)

    on_exit(fn ->
      try do
        SalixAgent.TestSupport.stop_all_agents()
        SalixIM.TestSupport.Fleet.stop_all!()
      after
        SystemsRuntime.delete_env(:salix_im, :reflection_watch_delivery_test_pid)
        restore(:salix_store, :s3_backend, prev_s3)
        restore(:salix_agent, :llm, prev_llm)
        restore(:salix_im, :agent_delivery_mod, prev_agent_delivery)
        restore(:salix_im, :session_activity_mod, prev_session_activity)
      end
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "ReflectionWatch"})

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Router",
        "role" => "router"
      })

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Worker",
        "role" => "worker"
      })

    router_id = router["agent_id"]
    worker_id = worker["agent_id"]

    {:ok, _group} =
      CasRecord.update(Keys.ctl_group(group_id), fn group ->
        Map.put(group, "router_agent_id", router_id)
      end)

    {:ok, %{group_id: group_id, router_id: router_id, worker_id: worker_id}}
  end

  test "proactive_reflection_task?/1 recognizes non-empty proactive_reflection metadata" do
    assert Conversations.proactive_reflection_task?(%{
             "metadata" => %{
               "proactive_reflection" => %{
                 "cadence" => "2h",
                 "slot_key" => "cft-proactive-2h:grp_1:100"
               }
             }
           })

    refute Conversations.proactive_reflection_task?(%{
             "metadata" => %{"proactive_reflection" => %{}}
           })

    refute Conversations.proactive_reflection_task?(%{"metadata" => %{}})
    refute Conversations.proactive_reflection_task?(%{})
    refute Conversations.proactive_reflection_task?(nil)
  end

  test "quiet stop after consuming delegation completes reflection task without nudging or waking router",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, worker_pid, session_id, watch} =
      start_reflection_task(group_id, router_id, worker_id, "cft-proactive-2h:#{group_id}:quiet")

    stopped_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(stopped_at)

    ReflectionSessionActivity.set(worker_id, session_id, "stopped", stopped_at,
      version: version,
      conversation_sources: %{
        worker_pid => %{"conversation_id" => conversation_id, "seq" => 1}
      }
    )

    ReflectionSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    assert eventually_value(fn ->
             match?(
               {:ok, %{"status" => "completed"}},
               Conversations.get_group_conversation(group_id, conversation_id)
             )
           end)

    assert watch_message_types(group_id, conversation_id) == []
    settle_refute_receive({:captured_agent_delivery, ^router_id, _, _}, 50)
  end

  test "blocking failure after consuming delegation fails reflection task without waking router",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, worker_pid, session_id, watch} =
      start_reflection_task(group_id, router_id, worker_id, "cft-proactive-2h:#{group_id}:fail")

    stopped_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(stopped_at)

    ReflectionSessionActivity.set(worker_id, session_id, "error", stopped_at,
      version: version,
      issue: "model_unavailable",
      conversation_sources: %{
        worker_pid => %{"conversation_id" => conversation_id, "seq" => 1}
      }
    )

    ReflectionSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :error, "model_unavailable", _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    assert eventually_value(fn ->
             match?(
               {:ok, %{"status" => "failed"}},
               Conversations.get_group_conversation(group_id, conversation_id)
             )
           end)

    assert watch_message_types(group_id, conversation_id) == []
    settle_refute_receive({:captured_agent_delivery, ^router_id, _, _}, 50)
  end

  test "reflection task with a worker finding reply enters normal review and delivers to router",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, worker_pid, session_id, watch} =
      start_reflection_task(group_id, router_id, worker_id, "cft-proactive-2h:#{group_id}:reply")

    assert {:ok, %{"seq" => 2}} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               worker_id,
               %{
                 "content" => "Found a stuck release PR; draft summary ready.",
                 "client_request_id" => "reflection-finding-1"
               }
             )

    # Normal delegator delivery wakes the Router with the finding.
    settle_receive({:captured_agent_delivery, ^router_id, payload, _opts})
    assert payload.content =~ "Found a stuck release PR"

    stopped_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(stopped_at)

    ReflectionSessionActivity.set(worker_id, session_id, "stopped", stopped_at,
      version: version,
      conversation_sources: %{
        worker_pid => %{"conversation_id" => conversation_id, "seq" => 1}
      }
    )

    ReflectionSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    assert eventually_value(fn ->
             match?(%{result_seq: 2}, :sys.get_state(watch, :infinity).review)
           end)

    # Must stay active for Router review rather than being silently closed.
    assert {:ok, %{"status" => "active"}} =
             Conversations.get_group_conversation(group_id, conversation_id)

    assert watch_message_types(group_id, conversation_id) == []
  end

  test "stale stop before worker consumes delegation does not close reflection task early",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, worker_pid, session_id, watch} =
      start_reflection_task(group_id, router_id, worker_id, "cft-proactive-2h:#{group_id}:stale")

    stopped_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(stopped_at)

    # Worker has not consumed seq 1 yet (seq 0).
    ReflectionSessionActivity.set(worker_id, session_id, "stopped", stopped_at,
      version: version,
      conversation_sources: %{
        worker_pid => %{"conversation_id" => conversation_id, "seq" => 0}
      }
    )

    ReflectionSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    assert eventually_value(fn ->
             match?(
               {:acted, ^version, :stopped, nil, nil, nil},
               watch_stop(watch, {worker_id, session_id})
             )
           end)

    assert {:ok, %{"status" => "active"}} =
             Conversations.get_group_conversation(group_id, conversation_id)

    assert watch_message_types(group_id, conversation_id) == []
    settle_refute_receive({:captured_agent_delivery, ^router_id, _, _}, 50)
  end

  defp start_reflection_task(group_id, router_id, worker_id, slot_key) do
    command = "Background proactive reflection."
    created_at = SystemsClock.system_time(:millisecond)

    attrs = %{
      "title" => "Proactive reflection 2h",
      "content" => command,
      "client_request_id" => slot_key,
      "conversation_metadata" => %{
        "proactive_reflection" => %{
          "cadence" => "2h",
          "slot_key" => slot_key
        }
      }
    }

    {:ok, conversation_id} =
      ConversationServer.reserve_task_conversation_id(group_id, router_id, worker_id, attrs)

    assert {:ok, %{"conversation_id" => ^conversation_id}} =
             TaskConversationInput.create_with_id(
               group_id,
               conversation_id,
               router_id,
               worker_id,
               attrs
               |> Map.put("schedule", %{"schedule_id" => nil, "command" => command})
               |> Map.put("initial_message_attrs", %{
                 "kind" => "message",
                 "actor_type" => "agent",
                 "agent_id" => router_id,
                 "content" => command,
                 "metadata" => %{"message_type" => "task_command"},
                 "client_request_id" => "delegate-task-" <> conversation_id,
                 "created_at" => created_at
               })
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _command, _opts})

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    worker = Enum.find(participants, &(&1["agent_id"] == worker_id))
    worker_pid = worker["participant_id"]
    session_id = get_in(worker, ["payload", "session_id"])

    assert {:ok, owner} = ConversationPlacement.ensure_started(group_id, conversation_id)
    assert {:ok, watch} = SalixIM.ConversationActor.task_worker_watch(owner)

    assert eventually_value(fn ->
             ReflectionSessionActivity.subscribed?(worker_id, session_id, watch)
           end)

    {conversation_id, worker_pid, session_id, watch}
  end

  test "reflection_wake_context tracks silent wakes, structured handoffs, and UTF-8 preview cap, and ConversationDelivery propagates preset_reflection" do
    worker = "prt_worker_1"
    wake_0055_ms = DateTime.to_unix(~U[2026-12-25 00:55:00Z], :millisecond)
    handoff_0105_ms = DateTime.to_unix(~U[2026-12-25 01:05:00Z], :millisecond)
    later_wake_ms = DateTime.to_unix(~U[2026-12-25 02:55:00Z], :millisecond)

    silent_wake = %{
      "seq" => 1,
      "actor_type" => "system",
      "source_message_id" => "loop:lp1:wake-1",
      "metadata" => %{"message_type" => "task_loop_wake"},
      "created_at" => wake_0055_ms,
      "content" => "wake 1"
    }

    handoff_msg = %{
      "seq" => 2,
      "participant_id" => worker,
      "created_at" => handoff_0105_ms,
      "content" => [
        %{"type" => "milestone", "title" => "核对进展"},
        %{"type" => "tool_result", "text" => "should not be extracted"},
        %{"type" => "text", "text" => String.duplicate("中文交接摘要", 30)}
      ]
    }

    # (a) Silent wake only: last_wake_at_ms set, no last_handoff.
    silent_only = SalixIM.ConversationActor.reflection_wake_context([silent_wake], worker)
    assert silent_only == %{last_wake_at_ms: wake_0055_ms}

    # (b) 00:55Z wake + 01:05Z handoff: last_wake_at_ms stays at 00:55Z (never 01:05Z).
    ctx = SalixIM.ConversationActor.reflection_wake_context([silent_wake, handoff_msg], worker)
    assert ctx.last_wake_at_ms == wake_0055_ms
    assert ctx.last_handoff.at_ms == handoff_0105_ms
    assert String.valid?(ctx.last_handoff.preview)
    assert byte_size(ctx.last_handoff.preview) <= 200
    assert ctx.last_handoff.preview =~ "中文交接摘要"
    refute ctx.last_handoff.preview =~ "should not be extracted"

    # Worker handoff without any quiet_wake leaves last_wake_at_ms absent.
    handoff_only_ctx = SalixIM.ConversationActor.reflection_wake_context([handoff_msg], worker)
    refute Map.has_key?(handoff_only_ctx, :last_wake_at_ms)
    assert handoff_only_ctx.last_handoff.at_ms == handoff_0105_ms

    # (c) Later silent wake advances last_wake_at_ms while preserving earlier last_handoff.
    later_wake = %{
      "seq" => 3,
      "actor_type" => "system",
      "source_message_id" => "loop:lp1:wake-2",
      "metadata" => %{"message_type" => "task_loop_wake"},
      "created_at" => later_wake_ms,
      "content" => "wake 2"
    }

    later_ctx =
      SalixIM.ConversationActor.reflection_wake_context(
        [silent_wake, handoff_msg, later_wake],
        worker
      )

    assert later_ctx.last_wake_at_ms == later_wake_ms
    assert later_ctx.last_handoff.at_ms == handoff_0105_ms

    # (d) Blank content / milestone-only ignored; ISO8601 created_at parsed cleanly.
    iso_ms = DateTime.to_unix(~U[2026-12-25 04:00:00Z], :millisecond)

    mixed_ctx =
      SalixIM.ConversationActor.reflection_wake_context(
        [
          %{
            "seq" => 1,
            "actor_type" => "system",
            "source_message_id" => "loop:lp1:wake-iso",
            "metadata" => %{"message_type" => "task_loop_wake"},
            "created_at" => "2026-12-25T04:00:00Z",
            "content" => "wake iso"
          },
          %{
            "seq" => 2,
            "participant_id" => worker,
            "created_at" => "2026-12-25T04:05:00Z",
            "content" => "   "
          },
          %{
            "seq" => 3,
            "participant_id" => worker,
            "created_at" => "2026-12-25T04:06:00Z",
            "content" => [%{"type" => "milestone", "title" => "only milestone"}]
          }
        ],
        worker
      )

    assert mixed_ctx == %{last_wake_at_ms: iso_ms}

    # ConversationDelivery propagates preset_reflection: true only for preset reflection tasks.
    base_rec = %{
      "conversation_id" => SalixStore.Ids.new_conversation_id(),
      "conversation_kind" => "agent_task",
      "participant_id" => SalixStore.Ids.new_participant_id(),
      "participant_agent_id" => "agt1_worker",
      "participant_payload" => %{"session_id" => SalixStore.Ids.new_session_id()},
      "message_id" => SalixStore.Ids.new_message_id(),
      "message_seq" => 1,
      "message_content" => "wake"
    }

    assert {:ok, "agt1_worker", preset_payload, _opts} =
             SalixIM.ConversationDelivery.materialize_agent(
               Map.put(base_rec, "conversation_proactive_reflection", %{
                 "preset" => true,
                 "cadence" => "2h"
               })
             )

    assert preset_payload.trusted_origin["preset_reflection"] == true
    assert preset_payload.trusted_origin["min_tier"] == "high"

    assert {:ok, "agt1_worker", ordinary_payload, _opts} =
             SalixIM.ConversationDelivery.materialize_agent(
               Map.put(base_rec, "conversation_proactive_reflection", nil)
             )

    refute Map.has_key?(ordinary_payload.trusted_origin, "preset_reflection")
    refute Map.has_key?(ordinary_payload.trusted_origin, "min_tier")
  end

  defp watch_stop(watch, key) do
    case :sys.get_state(watch, :infinity).workers do
      %{^key => %{stop: stop}} -> stop
      _ -> nil
    end
  end

  defp watch_message_types(group_id, conversation_id) do
    {:ok, messages} =
      Conversations.list_group_conversation_messages(group_id, conversation_id, tail: 20)

    messages
    |> Enum.map(&get_in(&1, ["metadata", "message_type"]))
    |> Enum.filter(&(&1 in [TaskWorkerWatch.nudge_type(), TaskWorkerWatch.notify_type()]))
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp eventually_value(fun, retries \\ 1500)
  defp eventually_value(_fun, 0), do: nil

  defp eventually_value(fun, retries) do
    case fun.() do
      nil ->
        SystemsClock.sleep(20)
        eventually_value(fun, retries - 1)

      false ->
        SystemsClock.sleep(20)
        eventually_value(fun, retries - 1)

      value ->
        value
    end
  end
end
