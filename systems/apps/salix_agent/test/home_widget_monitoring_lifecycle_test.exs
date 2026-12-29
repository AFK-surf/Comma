defmodule SalixAgent.HomeWidgetMonitoringLifecycleTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  alias SalixAgent.Loops.{Capabilities, Host}
  alias SalixAgent.Tools.HomeWidgets, as: WidgetTool
  alias SalixStore.{HomeSpaces, HomeWidgets, Repo, Schedules}

  defmodule FakeSourceLifecycle do
    @behaviour SalixStore.HomeWidgets.SourceLifecycle

    def start_recorder do
      {:ok, pid} = Agent.start_link(fn -> [] end)
      SystemsRuntime.PersistentTerm.put({__MODULE__, :recorder}, pid)
      pid
    end

    def events do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :recorder}, nil) do
        pid when is_pid(pid) -> Agent.get(pid, &Enum.reverse/1)
        _ -> []
      end
    end

    def stop_recorder do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :recorder}, nil) do
        pid when is_pid(pid) ->
          SystemsRuntime.PersistentTerm.erase({__MODULE__, :recorder})
          if Process.alive?(pid), do: Agent.stop(pid)

        _ ->
          :ok
      end
    end

    @impl true
    def release_after_pause(agent_id, loop_id) do
      record({:release_after_pause, agent_id, loop_id})
      :ok
    end

    @impl true
    def adopt_after_resume(agent_id) do
      record({:adopt_after_resume, agent_id})
      :ok
    end

    defp record(event) do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :recorder}, nil) do
        pid when is_pid(pid) -> Agent.update(pid, &[event | &1])
        _ -> :ok
      end
    end
  end

  defmodule FakeTaskOwner do
    @behaviour SalixAgent.Loops.TaskOwner

    def start_recorder(notify_pid) do
      SystemsRuntime.PersistentTerm.put({__MODULE__, :notify_pid}, notify_pid)
    end

    def stop_recorder do
      SystemsRuntime.PersistentTerm.erase({__MODULE__, :notify_pid})
    end

    @impl true
    def loop_wake(_loop, _payload, _source_id), do: {:ok, :created}

    @impl true
    def loop_worker(_loop), do: {:ok, "ses_fake"}

    @impl true
    def loop_ended(loop, fact) do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :notify_pid}, nil) do
        pid when is_pid(pid) -> send(pid, {:task_owner_loop_ended, loop["loop_id"], fact})
        _ -> :ok
      end

      :ok
    end
  end

  defp unique_id(prefix) do
    prefix <> "_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
  end

  defp unique_uuid do
    n = SystemsRuntime.Proc.unique_integer([:positive])
    hex = n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(12, "0")
    "00000000-0000-4000-8000-" <> String.slice(hex, -12, 12)
  end

  defp unique_widget_id do
    "hwg_" <> unique_uuid()
  end

  defp ctx_for(ws, role) do
    %{
      agent_id: unique_id("agt1_hwl"),
      group_id: ws,
      tenant_id: "ten1_hwl",
      role: role,
      guest_policy: :ordinary,
      home_spaces_enabled: true,
      acting: {:person, %{"provider" => "internal", "conversation_id" => "cnv1_hwl"}, "msg_hwl_1"}
    }
  end

  defp seed_agent!(ws, agent_id, archived_at \\ nil) do
    Repo.query!(
      """
      INSERT INTO salix_agents
        (agent_id, tenant_id, group_id, role, config_revision, config_payload, owner_node, owner_epoch, root_revision, archived_at)
      VALUES ($1, $2, $3, $4, 1, ''::bytea, 'owner', 1, 1, $5)
      ON CONFLICT (agent_id) DO NOTHING
      """,
      [agent_id, "ten1_hwl", ws, "worker", archived_at]
    )

    agent_id
  end

  defp create_loop!(ws, attrs \\ %{}) do
    now = SystemsClock.system_time(:millisecond)
    loop_id = Map.get(attrs, "id", unique_id("loop_hwl"))
    agent_id = Map.get(attrs, "agent_id", unique_id("agt1_loop"))
    seed_agent!(ws, agent_id)

    record =
      Map.merge(
        %{
          "id" => loop_id,
          "tenant_id" => "ten1_hwl",
          "group_id" => ws,
          "agent_id" => agent_id,
          "session_id" => unique_id("ses1_loop"),
          "name" => "Widget Monitor Loop",
          "trigger" => %{"every_minutes" => 5},
          "status" => "active",
          "config" => %{},
          "checkpoint" => %{"baseline" => %{"item-1" => %{"hash" => "42", "summary" => "OK"}}},
          "incarnation" => 1,
          "created_at" => now,
          "updated_at" => now
        },
        attrs
      )

    {:ok, created} = SalixStore.Loops.create(record)
    created
  end

  defp create_owned_loop!(ws, widget_id, attrs \\ %{}) do
    config =
      attrs
      |> Map.get("config", %{})
      |> Map.put("owned_by_widget_id", widget_id)
      |> Map.put("owned_by_workspace_id", ws)

    create_loop!(ws, Map.put(attrs, "config", config))
  end

  defp create_schedule!(ws, attrs \\ %{}) do
    now = SystemsClock.system_time(:millisecond)
    sched_id = Map.get(attrs, "id", unique_id("sch_hwl"))
    agent_id = Map.get(attrs, "agent_id", unique_id("agt1_sched"))
    seed_agent!(ws, agent_id)

    record =
      Map.merge(
        %{
          "id" => sched_id,
          "receiver" => "agent",
          "agent_id" => agent_id,
          "session_id" => unique_id("ses1_sched"),
          "prompt" => "refresh monitor",
          "interval_minutes" => 15,
          "status" => "active",
          "payload" => %{"agent_group_id" => ws},
          "created_at" => now,
          "updated_at" => now
        },
        attrs
      )

    {:ok, created} = Schedules.create(record, now - 1_000)
    created
  end

  defp create_owned_schedule!(ws, widget_id, attrs \\ %{}) do
    create_schedule!(
      ws,
      Map.merge(attrs, %{
        "owned_by_widget_id" => widget_id,
        "owned_by_workspace_id" => ws
      })
    )
  end

  setup do
    prev_lifecycle = SystemsRuntime.get_env(:salix_store, :home_widget_source_lifecycle_mod)
    prev_task_owner = SystemsRuntime.get_env(:salix_agent, :loop_task_owner_mod)
    prev_grace = SystemsRuntime.get_env(:salix_agent, :widget_archived_grace_ms)

    FakeSourceLifecycle.start_recorder()
    SystemsRuntime.put_env(:salix_store, :home_widget_source_lifecycle_mod, FakeSourceLifecycle)

    on_exit(fn ->
      FakeSourceLifecycle.stop_recorder()
      FakeTaskOwner.stop_recorder()

      if is_nil(prev_lifecycle),
        do: SystemsRuntime.delete_env(:salix_store, :home_widget_source_lifecycle_mod),
        else:
          SystemsRuntime.put_env(:salix_store, :home_widget_source_lifecycle_mod, prev_lifecycle)

      if is_nil(prev_task_owner),
        do: SystemsRuntime.delete_env(:salix_agent, :loop_task_owner_mod),
        else: SystemsRuntime.put_env(:salix_agent, :loop_task_owner_mod, prev_task_owner)

      if is_nil(prev_grace),
        do: SystemsRuntime.delete_env(:salix_agent, :widget_archived_grace_ms),
        else: SystemsRuntime.put_env(:salix_agent, :widget_archived_grace_ms, prev_grace)
    end)

    :ok
  end

  test "concurrent widget delete atomically pauses owned Loop & Schedule, rejects notifications, and Undo restores with intact checkpoint" do
    ws = unique_id("grp1_hwl")
    {:ok, [default_space]} = HomeSpaces.list(ws)

    widget_id = unique_widget_id()
    loop = create_owned_loop!(ws, widget_id)
    sched = create_owned_schedule!(ws, widget_id)

    {:ok, widget} =
      HomeWidgets.create(ws, %{
        "id" => widget_id,
        "space_id" => default_space["id"],
        "kind" => "custom_ui",
        "title" => "BTC Price Watch",
        "loop_id" => loop["id"],
        "schedule_id" => sched["id"],
        "owns_source" => true
      })

    refute Map.has_key?(widget["state_json"], "_owns_source")
    assert widget["source_status"] == "active"

    # Ownership stamped onto both Loop config and Schedule attrs
    {:ok, stamped_loop} = SalixStore.Loops.get(loop["id"])
    assert stamped_loop["config"]["owned_by_widget_id"] == widget["id"]

    {:ok, stamped_sched} = Schedules.get(sched["id"])
    assert stamped_sched["owned_by_widget_id"] == widget["id"]

    # Concurrent delete: exactly one wins, pauses Loop & Schedule atomically
    results =
      1..4
      |> Task.async_stream(fn _ -> HomeWidgets.delete_with_meta(ws, widget["id"]) end,
        max_concurrency: 4
      )
      |> Enum.map(fn {:ok, res} -> res end)

    oks = Enum.filter(results, &match?({:ok, _}, &1))
    not_founds = Enum.filter(results, &(&1 == {:error, :not_found}))
    assert length(oks) == 1
    assert length(not_founds) == 3

    [{:ok, meta}] = oks
    assert meta["deleted"] == true
    assert meta["paused_loop_id"] == loop["id"]
    assert meta["paused_schedule_id"] == sched["id"]
    refute Map.has_key?(meta, "shared_loop_still_active")

    # Loop is atomically paused and immediately rejects in-flight notifications
    {:ok, paused_loop} = SalixStore.Loops.get(loop["id"])
    assert paused_loop["status"] == "paused"
    assert paused_loop["paused_by"] == "widget_archived"
    assert paused_loop["config"]["pause_reason"] == "widget_archived"
    assert is_integer(paused_loop["config"]["paused_at"])
    assert {:error, :not_active} = SalixAgent.Loops.admit_notification(loop["id"], 1)

    # Schedule is atomically paused and skipped by due_candidates
    {:ok, paused_sched} = Schedules.get(sched["id"])
    assert paused_sched["status"] == "paused"
    assert paused_sched["paused_by"] == "widget_archived"
    assert paused_sched["paused_by_widget_id"] == widget["id"]
    assert is_integer(paused_sched["paused_at"])

    {:ok, due} = Schedules.due_candidates(SystemsClock.system_time(:millisecond) + 60_000)
    refute Enum.any?(due, &(&1["id"] == sched["id"]))

    # Runtime port released the live actor once
    assert FakeSourceLifecycle.events() == [{:release_after_pause, loop["agent_id"], loop["id"]}]

    # Undo (same-ID create) atomically restores Loop & Schedule with 100% intact checkpoint
    {:ok, restored} =
      HomeWidgets.create(ws, %{
        "id" => widget["id"],
        "space_id" => default_space["id"],
        "kind" => "custom_ui",
        "title" => "BTC Price Watch"
      })

    assert restored["id"] == widget["id"]
    assert restored["source_status"] == "active"

    {:ok, resumed_loop} = SalixStore.Loops.get(loop["id"])
    assert resumed_loop["status"] == "active"
    assert is_nil(resumed_loop["paused_by"])
    refute Map.has_key?(resumed_loop["config"], "pause_reason")
    refute Map.has_key?(resumed_loop["config"], "paused_at")
    assert resumed_loop["checkpoint"] == loop["checkpoint"]

    {:ok, resumed_sched} = Schedules.get(sched["id"])
    assert resumed_sched["status"] == "active"
    refute Map.has_key?(resumed_sched, "paused_by")

    {:ok, due_after_undo} =
      Schedules.due_candidates(SystemsClock.system_time(:millisecond) + 60_000)

    assert Enum.any?(due_after_undo, &(&1["id"] == sched["id"]))

    assert FakeSourceLifecycle.events() == [
             {:release_after_pause, loop["agent_id"], loop["id"]},
             {:adopt_after_resume, loop["agent_id"]}
           ]
  end

  test "shared external Loop and multi-widget Loop are never paused on delete; home.widget.remove reports shared_loop_still_active" do
    ws = unique_id("grp1_hwl_shared")
    {:ok, [default_space]} = HomeSpaces.list(ws)
    ctx = ctx_for(ws, "router")

    # 1. External shared Loop (no owned_by_widget_id, widget has no _owns_source)
    shared_loop = create_loop!(ws)

    {:ok, pinned_shared} =
      HomeWidgets.create(ws, %{
        "space_id" => default_space["id"],
        "kind" => "custom_ui",
        "title" => "Daily Digest",
        "loop_id" => shared_loop["id"]
      })

    removed =
      Jason.decode!(WidgetTool.widget_remove(%{"widget_id" => pinned_shared["id"]}, ctx))

    assert removed["removed"] == true
    assert removed["shared_loop_still_active"] == true
    assert removed["loop_id"] == shared_loop["id"]
    refute Map.has_key?(removed, "paused_loop_id")

    {:ok, still_active} = SalixStore.Loops.get(shared_loop["id"])
    assert still_active["status"] == "active"
    assert FakeSourceLifecycle.events() == []

    # 2. Multi-widget reference across spaces: deleting one does not pause while another ref is active
    {:ok, space2} = HomeSpaces.create(ws, %{"name" => "Ops"})
    w1_id = unique_widget_id()
    owned_loop = create_owned_loop!(ws, w1_id)

    {:ok, w1} =
      HomeWidgets.create(ws, %{
        "id" => w1_id,
        "space_id" => default_space["id"],
        "kind" => "custom_ui",
        "title" => "Owned Card 1",
        "loop_id" => owned_loop["id"],
        "owns_source" => true
      })

    {:ok, w2} =
      HomeWidgets.create(ws, %{
        "space_id" => space2["id"],
        "kind" => "custom_ui",
        "title" => "Mirror Card 2",
        "loop_id" => owned_loop["id"]
      })

    res1 = Jason.decode!(WidgetTool.widget_remove(%{"widget_id" => w2["id"]}, ctx))
    assert res1["shared_loop_still_active"] == true
    assert {:ok, %{"status" => "active"}} = SalixStore.Loops.get(owned_loop["id"])

    res2 = Jason.decode!(WidgetTool.widget_remove(%{"widget_id" => w1["id"]}, ctx))
    assert res2["paused_loop_id"] == owned_loop["id"]

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             SalixStore.Loops.get(owned_loop["id"])
  end

  test "Reconciler reaps expired widget_archived Loop & Schedule after 10m grace and settles exclusive Loop Task" do
    ws = unique_id("grp1_hwl_reap")
    {:ok, [default_space]} = HomeSpaces.list(ws)

    FakeTaskOwner.start_recorder(self())
    SystemsRuntime.put_env(:salix_agent, :loop_task_owner_mod, FakeTaskOwner)

    task_conv_id = unique_id("cnv1_task")
    widget_id = unique_widget_id()
    loop = create_owned_loop!(ws, widget_id, %{"task_conversation_id" => task_conv_id})
    sched = create_owned_schedule!(ws, widget_id)

    {:ok, widget} =
      HomeWidgets.create(ws, %{
        "id" => widget_id,
        "space_id" => default_space["id"],
        "kind" => "custom_ui",
        "title" => "Expiring Monitor",
        "loop_id" => loop["id"],
        "schedule_id" => sched["id"],
        "owns_source" => true
      })

    assert {:ok, _} = HomeWidgets.delete_with_meta(ws, widget["id"])

    # Within the 10-minute grace window: nothing is reaped
    assert :ok = SalixAgent.Loops.reap_widget_archived_sources()
    assert {:ok, %{"status" => "paused"}} = SalixStore.Loops.get(loop["id"])
    assert {:ok, %{"status" => "paused"}} = Schedules.get(sched["id"])

    # Past the 10-minute grace window: Loop is formally ended, TaskOwner settles Task, Schedule deleted
    SystemsRuntime.put_env(:salix_agent, :widget_archived_grace_ms, 0)
    assert :ok = SalixAgent.Loops.reap_widget_archived_sources()

    assert {:ok, ended_loop} = SalixStore.Loops.get(loop["id"])
    assert ended_loop["status"] == "ended"
    assert ended_loop["ended_reason"] == "widget_archived"

    # Verify synchronous settlement delivers loop_ended to TaskOwner
    :ok = SalixAgent.Loops.TaskOwner.settle(ended_loop)
    expected_loop_id = loop["id"]

    assert_received {:task_owner_loop_ended, ^expected_loop_id,
                     %{"ended_reason" => "widget_archived"}}

    assert {:error, :not_found} = Schedules.get(sched["id"])
    SystemsClock.NodeTimers.check!()
  end

  test "eBPF Loop capability home.widget.read_state reads own widget and strictly rejects cross-Loop & cross-tenant access" do
    assert "home.widget.read_state" in Capabilities.allowed_names()
    assert "home.widget.read_state" in Capabilities.read_only_allowed_names()

    ws1 = unique_id("grp1_hwl_iso1")
    ws2 = unique_id("grp1_hwl_iso2")
    {:ok, [sp1]} = HomeSpaces.list(ws1)
    {:ok, [sp2]} = HomeSpaces.list(ws2)

    loop_a = create_loop!(ws1)
    loop_b = create_loop!(ws1)
    loop_c = create_loop!(ws2)

    {:ok, widget_a} =
      HomeWidgets.create(ws1, %{
        "space_id" => sp1["id"],
        "kind" => "custom_ui",
        "title" => "Monitor A",
        "loop_id" => loop_a["id"],
        "state_json" => %{"_notify_mode" => "heads_up", "watch_keys" => ["pr-42"]}
      })

    {:ok, _} = HomeWidgets.upsert_records(ws1, widget_a["id"], %{"threshold" => 95}, "usr_1")

    {:ok, widget_b} =
      HomeWidgets.create(ws1, %{
        "space_id" => sp1["id"],
        "kind" => "custom_ui",
        "title" => "Monitor B",
        "loop_id" => loop_b["id"],
        "state_json" => %{"secret" => "loop_b_only"}
      })

    {:ok, widget_c} =
      HomeWidgets.create(ws2, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "title" => "Monitor C",
        "loop_id" => loop_c["id"],
        "state_json" => %{"secret" => "tenant_2_only"}
      })

    loop_a_ref = %{
      loop_id: loop_a["id"],
      incarnation: 1,
      agent_id: loop_a["agent_id"],
      session_id: loop_a["session_id"],
      tenant_id: "ten1_hwl",
      group_id: ws1
    }

    # Own widget (implicit and explicit widget_id) succeeds
    assert {:ok, own_implicit} = Capabilities.call(loop_a_ref, "home.widget.read_state", %{})
    assert own_implicit["status"] == "ok"
    assert own_implicit["widget_id"] == widget_a["id"]
    assert own_implicit["state_json"]["_notify_mode"] == "heads_up"
    assert own_implicit["state_json"]["watch_keys"] == ["pr-42"]
    assert Enum.any?(own_implicit["records"], &(&1["key"] == "threshold" and &1["value"] == 95))

    assert {:ok, own_explicit} =
             Capabilities.call(loop_a_ref, "home.widget.read_state", %{
               "widget_id" => widget_a["id"]
             })

    assert own_explicit["widget_id"] == widget_a["id"]

    # Cross-Loop in same workspace: strictly rejected
    assert {:error, "widget not bound to this loop"} =
             Capabilities.call(loop_a_ref, "home.widget.read_state", %{
               "widget_id" => widget_b["id"]
             })

    # Cross-tenant / cross-workspace: strictly rejected
    assert {:error, "widget not bound to this loop"} =
             Capabilities.call(loop_a_ref, "home.widget.read_state", %{
               "widget_id" => widget_c["id"]
             })
  end

  test "reverse honest source_status projection and Worker owns_source binding via home.widget.update" do
    ws = unique_id("grp1_hwl_proj")
    {:ok, [default_space]} = HomeSpaces.list(ws)

    {:ok, widget} =
      HomeWidgets.create(ws, %{
        "space_id" => default_space["id"],
        "kind" => "custom_ui",
        "title" => "Worker Bound Monitor"
      })

    loop = create_owned_loop!(ws, widget["id"])
    worker_ctx = Map.put(ctx_for(ws, "worker"), :target_widget_id, widget["id"])

    # Worker binds loop_id with owns_source: true via home.widget.update
    updated_resp =
      Jason.decode!(
        WidgetTool.widget_update(
          %{
            "widget_id" => widget["id"],
            "loop_id" => loop["id"],
            "owns_source" => true
          },
          worker_ctx
        )
      )

    assert updated_resp["widget"]["loop_id"] == loop["id"]
    refute Map.has_key?(updated_resp["widget"]["state_json"], "_owns_source")
    assert updated_resp["widget"]["source_status"] == "active"

    {:ok, layout_active} = HomeWidgets.get_layout(ws)
    w_active = Enum.find(layout_active["widgets"], &(&1["id"] == widget["id"]))
    assert w_active["source_status"] == "active"

    # Transition Loop to failed -> layout and get reflect "failed"
    {:ok, _} =
      SalixStore.Loops.update(loop["id"], fn row ->
        {:ok, Map.put(row, "status", "failed")}
      end)

    {:ok, layout_failed} = HomeWidgets.get_layout(ws)
    w_failed = Enum.find(layout_failed["widgets"], &(&1["id"] == widget["id"]))
    assert w_failed["source_status"] == "failed"

    {:ok, fetched_failed} = HomeWidgets.get(ws, widget["id"])
    assert fetched_failed["source_status"] == "failed"
  end

  test "P0-1/P1-1/P1-2: cross-tenant bind/delete/source_status rejected; independent/heartbeat/task owns_source rejected; worker update scoped" do
    ws1 = unique_id("grp1_sec1")
    ws2 = unique_id("grp1_sec2")
    {:ok, [sp1]} = HomeSpaces.list(ws1)
    {:ok, [sp2]} = HomeSpaces.list(ws2)

    ws2_loop = create_loop!(ws2)
    ws2_sched = create_schedule!(ws2)

    # Cross-tenant bind rejected on create, update, pin_working_placeholder, register_and_pin_view
    assert {:error, {:invalid_field, "loop_id", _}} =
             HomeWidgets.create(ws1, %{
               "space_id" => sp1["id"],
               "kind" => "custom_ui",
               "title" => "Evil Loop Bind",
               "loop_id" => ws2_loop["id"]
             })

    assert {:error, {:invalid_field, "schedule_id", _}} =
             HomeWidgets.create(ws1, %{
               "space_id" => sp1["id"],
               "kind" => "custom_ui",
               "title" => "Evil Sched Bind",
               "schedule_id" => ws2_sched["id"]
             })

    {:ok, own_w} =
      HomeWidgets.create(ws1, %{
        "space_id" => sp1["id"],
        "kind" => "custom_ui",
        "title" => "Legit Card"
      })

    assert {:error, {:invalid_field, "loop_id", _}} =
             HomeWidgets.update(ws1, own_w["id"], %{"loop_id" => ws2_loop["id"]})

    assert {:error, {:invalid_field, "schedule_id", _}} =
             HomeWidgets.update(ws1, own_w["id"], %{"schedule_id" => ws2_sched["id"]})

    # Verify ws2 Loop & Schedule untouched
    assert {:ok, %{"status" => "active"}} = SalixStore.Loops.get(ws2_loop["id"])
    assert {:ok, %{"status" => "active"}} = Schedules.get(ws2_sched["id"])

    # Even if a legacy row somehow held a foreign schedule_id/loop_id, source_status does NOT leak existence
    Repo.query!(
      "UPDATE home_widgets SET loop_id = $1, schedule_id = $2 WHERE id = $3",
      [ws2_loop["id"], ws2_sched["id"], own_w["id"]]
    )

    {:ok, fetched_legacy} = HomeWidgets.get(ws1, own_w["id"])
    assert is_nil(fetched_legacy["source_status"])

    {:ok, layout_legacy} = HomeWidgets.get_layout(ws1)
    w_legacy = Enum.find(layout_legacy["widgets"], &(&1["id"] == own_w["id"]))
    assert is_nil(w_legacy["source_status"])

    # Deleting ws1 legacy widget NEVER touches ws2 Loop or Schedule
    assert {:ok, _} = HomeWidgets.delete_with_meta(ws1, own_w["id"])
    assert {:ok, %{"status" => "active"}} = SalixStore.Loops.get(ws2_loop["id"])
    assert {:ok, %{"status" => "active"}} = Schedules.get(ws2_sched["id"])

    # Independent (unowned) Loop / Schedule cannot be claimed with owns_source: true
    indep_loop = create_loop!(ws1)
    indep_sched = create_schedule!(ws1)

    assert {:error, {:invalid_field, "owns_source", _}} =
             HomeWidgets.create(ws1, %{
               "space_id" => sp1["id"],
               "kind" => "custom_ui",
               "title" => "Hijack Loop",
               "loop_id" => indep_loop["id"],
               "owns_source" => true
             })

    assert {:error, {:invalid_field, "owns_source", _}} =
             HomeWidgets.create(ws1, %{
               "space_id" => sp1["id"],
               "kind" => "custom_ui",
               "title" => "Hijack Sched",
               "schedule_id" => indep_sched["id"],
               "owns_source" => true
             })

    # Heartbeat and task-receiver schedules cannot be owned by widgets
    hb_sched = create_schedule!(ws1, %{"kind" => "heartbeat", "owned_by_widget_id" => "wid_x"})

    task_sched =
      create_schedule!(ws1, %{"receiver" => "task", "owned_by_widget_id" => "wid_y"})

    assert {:error, {:invalid_field, "owns_source", _}} =
             HomeWidgets.create(ws1, %{
               "space_id" => sp1["id"],
               "kind" => "custom_ui",
               "title" => "Heartbeat Claim",
               "schedule_id" => hb_sched["id"],
               "owns_source" => true
             })

    assert {:error, {:invalid_field, "owns_source", _}} =
             HomeWidgets.create(ws1, %{
               "space_id" => sp1["id"],
               "kind" => "custom_ui",
               "title" => "Task Claim",
               "schedule_id" => task_sched["id"],
               "owns_source" => true
             })

    # Worker home.widget.update is strictly scoped to target_widget_id or source_conversation_id
    {:ok, other_w} =
      HomeWidgets.create(ws1, %{
        "space_id" => sp1["id"],
        "kind" => "custom_ui",
        "title" => "Unrelated Widget"
      })

    scoped_worker_ctx = Map.put(ctx_for(ws1, "worker"), :target_widget_id, "wid_different")

    denied =
      Jason.decode!(
        WidgetTool.widget_update(
          %{"widget_id" => other_w["id"], "title" => "Tampered"},
          scoped_worker_ctx
        )
      )

    assert denied["error"] == "forbidden"
    assert {:ok, %{"title" => "Unrelated Widget"}} = HomeWidgets.get(ws1, other_w["id"])

    # Also verify ws2 space has no custom/foreign widgets injected
    assert {:ok, ws2_widgets} = HomeWidgets.list(ws2, space_id: sp2["id"])
    assert Enum.all?(ws2_widgets, &(&1["kind"] == "builtin"))
  end

  test "P1-5: delete W1 then W2, rebind X -> Y, register_and_pin_view delete, new-ID rebind resume, and NOT EXISTS reap" do
    ws = unique_id("grp1_p15")
    {:ok, [sp]} = HomeSpaces.list(ws)

    # 1. Delete W1 (original owner) first, then W2 (second ref in another space): Loop pauses when W2 is deleted
    {:ok, sp2} = HomeSpaces.create(ws, %{"name" => "Ops P15"})
    w1_id = unique_widget_id()
    loop1 = create_owned_loop!(ws, w1_id)

    {:ok, w1} =
      HomeWidgets.create(ws, %{
        "id" => w1_id,
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "W1",
        "loop_id" => loop1["id"],
        "owns_source" => true
      })

    {:ok, w2} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "title" => "W2",
        "loop_id" => loop1["id"]
      })

    assert w1["id"] != w2["id"]

    assert {:ok, meta1} = HomeWidgets.delete_with_meta(ws, w1["id"])
    assert meta1["shared_loop_still_active"] == true
    assert {:ok, %{"status" => "active"}} = SalixStore.Loops.get(loop1["id"])

    assert {:ok, meta2} = HomeWidgets.delete_with_meta(ws, w2["id"])
    assert meta2["paused_loop_id"] == loop1["id"]

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             SalixStore.Loops.get(loop1["id"])

    # 2. Rebind X -> Y pauses X and activates Y
    wx_id = unique_widget_id()
    loop_x = create_owned_loop!(ws, wx_id)
    loop_y = create_owned_loop!(ws, wx_id)

    {:ok, wx} =
      HomeWidgets.create(ws, %{
        "id" => wx_id,
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Rebind Card",
        "loop_id" => loop_x["id"],
        "owns_source" => true
      })

    {:ok, _updated_wx} =
      HomeWidgets.update(ws, wx["id"], %{"loop_id" => loop_y["id"], "owns_source" => true})

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             SalixStore.Loops.get(loop_x["id"])

    assert {:ok, %{"status" => "active"}} = SalixStore.Loops.get(loop_y["id"])

    # New widget ID rebinding widget_archived loop_x resumes it and transfers ownership
    {:ok, w_new} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "New Owner Card",
        "loop_id" => loop_x["id"],
        "owns_source" => true
      })

    assert w_new["source_status"] == "active"
    {:ok, resumed_x} = SalixStore.Loops.get(loop_x["id"])
    assert resumed_x["status"] == "active"
    assert resumed_x["config"]["owned_by_widget_id"] == w_new["id"]

    # 3. register_and_pin_view (used by ui.create(pin)) with owns_source: true pauses on delete
    pin_wid = unique_widget_id()
    pin_loop = create_owned_loop!(ws, pin_wid)

    {:ok, pinned_w, _created_space} =
      HomeWidgets.register_and_pin_view(
        ws,
        unique_uuid(),
        %{
          "version" => 5,
          "view" => %{"type" => "surface", "title" => "Pinned Monitor", "children" => []},
          "state" => %{}
        },
        %{
          "id" => pin_wid,
          "space_id" => sp["id"],
          "title" => "Pinned Monitor",
          "loop_id" => pin_loop["id"],
          "owns_source" => true
        }
      )

    refute Map.has_key?(pinned_w["state_json"], "_owns_source")
    assert {:ok, pin_del} = HomeWidgets.delete_with_meta(ws, pinned_w["id"])
    assert pin_del["paused_loop_id"] == pin_loop["id"]

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             SalixStore.Loops.get(pin_loop["id"])

    # 4. 20 old widget_archived rows WITH active widget refs + 21st truly unreferenced expired row
    old_ts = SystemsClock.system_time(:millisecond) - 3_600_000

    for i <- 1..20 do
      busy_wid = unique_widget_id()
      busy_loop = create_owned_loop!(ws, busy_wid)

      {:ok, _busy_w} =
        HomeWidgets.create(ws, %{
          "id" => busy_wid,
          "space_id" => sp["id"],
          "kind" => "custom_ui",
          "title" => "Busy #{i}",
          "loop_id" => busy_loop["id"]
        })

      {:ok, _} =
        SalixStore.Loops.update(busy_loop["id"], fn row ->
          {:ok,
           row
           |> Map.put("status", "paused")
           |> Map.put("paused_by", "widget_archived")
           |> Map.put(
             "config",
             (row["config"] || %{})
             |> Map.put("pause_reason", "widget_archived")
             |> Map.put("paused_at", old_ts - i * 1_000)
           )}
        end)
    end

    orphan_loop =
      create_owned_loop!(ws, unique_id("wid_orphan"), %{
        "status" => "paused",
        "paused_by" => "widget_archived",
        "config" => %{
          "pause_reason" => "widget_archived",
          "paused_at" => old_ts
        }
      })

    SystemsRuntime.put_env(:salix_agent, :widget_archived_grace_ms, 0)
    assert :ok = SalixAgent.Loops.reap_widget_archived_sources()

    # The 21st truly unreferenced expired loop MUST be reaped in a single pass!
    assert {:ok, %{"status" => "ended", "ended_reason" => "widget_archived"}} =
             SalixStore.Loops.get(orphan_loop["id"])
  end

  test "P1-3: Undo goes through admit_active (quota full -> paused(quota), pending_events extended, pending restored, stale incarnation fenced)" do
    ws = unique_id("grp1_p13")
    {:ok, [sp]} = HomeSpaces.list(ws)

    # 1. Pending loop archived -> Undo restores status to "pending" (not forced "active")
    w_pend_id = unique_widget_id()
    pending_loop = create_owned_loop!(ws, w_pend_id, %{"status" => "pending"})

    {:ok, w_pend} =
      HomeWidgets.create(ws, %{
        "id" => w_pend_id,
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Pending Watch",
        "loop_id" => pending_loop["id"],
        "owns_source" => true
      })

    assert {:ok, _} = HomeWidgets.delete_with_meta(ws, w_pend["id"])

    assert {:ok, %{"status" => "paused", "config" => %{"paused_from_status" => "pending"}}} =
             SalixStore.Loops.get(pending_loop["id"])

    {:ok, _restored_pend} =
      HomeWidgets.create(ws, %{
        "id" => w_pend["id"],
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Pending Watch"
      })

    assert {:ok, %{"status" => "pending"}} = SalixStore.Loops.get(pending_loop["id"])

    # 2. Undo extends expiring pending_events deadlines and bumps incarnation so stale record_exit is fenced
    now = SystemsClock.system_time(:millisecond)
    w_inc_id = unique_widget_id()

    inc_loop =
      create_owned_loop!(ws, w_inc_id, %{
        "incarnation" => 2,
        "pending_events" => %{
          "ev_1" => %{"deadline_ms" => now + 1_000}
        }
      })

    {:ok, w_inc} =
      HomeWidgets.create(ws, %{
        "id" => w_inc_id,
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Incarnation Watch",
        "loop_id" => inc_loop["id"],
        "owns_source" => true
      })

    assert {:ok, _} = HomeWidgets.delete_with_meta(ws, w_inc["id"])

    {:ok, _restored_inc} =
      HomeWidgets.create(ws, %{
        "id" => w_inc["id"],
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Incarnation Watch"
      })

    {:ok, resumed_inc} = SalixStore.Loops.get(inc_loop["id"])
    assert resumed_inc["status"] == "active"
    assert resumed_inc["incarnation"] == 3
    ev = resumed_inc["pending_events"]["ev_1"]
    assert ev["deadline_ms"] >= now + 14 * 60_000

    # Stale exit from old incarnation 2 must NOT pause incarnation 3
    assert :ok = SalixAgent.Loops.record_exit(inc_loop["id"], 2, 1, "old crash")

    assert {:ok, %{"status" => "active", "incarnation" => 3}} =
             SalixStore.Loops.get(inc_loop["id"])

    # 3. Quota full on Undo: widget still unarchives, Loop transitions to paused(quota) and surfaces source_resume_error
    quota_agent = unique_id("agt1_quota")
    w_q_id = unique_widget_id()
    q_loop = create_owned_loop!(ws, w_q_id, %{"agent_id" => quota_agent})

    {:ok, w_q} =
      HomeWidgets.create(ws, %{
        "id" => w_q_id,
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Quota Watch",
        "loop_id" => q_loop["id"],
        "owns_source" => true
      })

    assert {:ok, _} = HomeWidgets.delete_with_meta(ws, w_q["id"])

    # Fill agent's 20 active loop slots while widget is archived
    for _ <- 1..20 do
      create_loop!(ws, %{"agent_id" => quota_agent, "status" => "active"})
    end

    {:ok, restored_q} =
      HomeWidgets.create(ws, %{
        "id" => w_q["id"],
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Quota Watch"
      })

    assert restored_q["id"] == w_q["id"]
    assert restored_q["source_status"] == "paused"
    assert restored_q["source_resume_error"] == "quota_exceeded"

    assert {:ok, %{"status" => "paused", "paused_by" => "quota"}} =
             SalixStore.Loops.get(q_loop["id"])
  end

  test "P1-4: manual resume then manual pause clears widget_archived markers so reap keeps Schedule intact" do
    ws = unique_id("grp1_p14")
    {:ok, [sp]} = HomeSpaces.list(ws)

    wid = unique_widget_id()
    sched = create_owned_schedule!(ws, wid)

    {:ok, w} =
      HomeWidgets.create(ws, %{
        "id" => wid,
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Manual Schedule",
        "schedule_id" => sched["id"],
        "owns_source" => true
      })

    assert {:ok, _} = HomeWidgets.delete_with_meta(ws, w["id"])

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             Schedules.get(sched["id"])

    # Manual resume clears widget_archived markers
    assert {:ok, resumed} = Schedules.set_status(sched["id"], "active")
    assert resumed["status"] == "active"
    refute Map.has_key?(resumed, "paused_by")
    refute Map.has_key?(resumed, "paused_by_widget_id")
    refute Map.has_key?(resumed, "paused_at")

    # Manual pause does NOT re-introduce widget_archived markers
    assert {:ok, manually_paused} = Schedules.set_status(sched["id"], "paused")
    assert manually_paused["status"] == "paused"
    refute Map.has_key?(manually_paused, "paused_by")

    # Reap with 0ms grace leaves the manually paused Schedule completely intact
    SystemsRuntime.put_env(:salix_agent, :widget_archived_grace_ms, 0)
    assert :ok = SalixAgent.Loops.reap_widget_archived_sources()
    assert {:ok, %{"status" => "paused"}} = Schedules.get(sched["id"])
  end

  test "P2: home.widget.read_state enforces max byte budget" do
    ws = unique_id("grp1_budget")
    {:ok, [sp]} = HomeSpaces.list(ws)
    loop = create_loop!(ws)

    {:ok, w} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Big Records Card",
        "loop_id" => loop["id"],
        "state_json" => %{"_notify_mode" => "heads_up"}
      })

    big_records =
      Map.new(1..20, fn i -> {"rec_#{i}", String.duplicate("x", 400)} end)

    {:ok, _} = HomeWidgets.upsert_records(ws, w["id"], big_records, "usr_1")

    loop_ref = %{
      loop_id: loop["id"],
      incarnation: 1,
      agent_id: loop["agent_id"],
      session_id: loop["session_id"],
      tenant_id: "ten1_hwl",
      group_id: ws
    }

    assert {:ok, bounded} =
             Capabilities.call(loop_ref, "home.widget.read_state", %{"max" => 2048})

    assert byte_size(Jason.encode!(bounded)) <= 2048
    assert bounded["truncated"] == true
  end

  test "R3 P1-2: inherited missing schedule_id clears to nil on Undo after reap and on ui.create(pin) update, while explicit missing id still fails" do
    ws = unique_id("grp1_r3_p12")
    {:ok, [sp]} = HomeSpaces.list(ws)

    # 1. Owned Schedule widget -> delete -> reap -> Undo same ID succeeds with schedule_id == nil
    wid1 = unique_widget_id()
    sched1 = create_owned_schedule!(ws, wid1)

    {:ok, w1} =
      HomeWidgets.create(ws, %{
        "id" => wid1,
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Reaped Schedule Card",
        "schedule_id" => sched1["id"],
        "owns_source" => true
      })

    assert {:ok, _} = HomeWidgets.delete_with_meta(ws, w1["id"])
    SystemsRuntime.put_env(:salix_agent, :widget_archived_grace_ms, 0)
    assert :ok = SalixAgent.Loops.reap_widget_archived_sources()
    assert {:error, :not_found} = Schedules.get(sched1["id"])

    assert {:ok, restored1} =
             HomeWidgets.create(ws, %{
               "id" => wid1,
               "space_id" => sp["id"],
               "kind" => "custom_ui",
               "title" => "Reaped Schedule Card"
             })

    assert restored1["id"] == wid1
    assert is_nil(restored1["schedule_id"])
    assert restored1["source_missing"] == true

    # Explicit unknown schedule_id on create/update still fails (P0-1 fence intact)
    assert {:error, {:invalid_field, "schedule_id", _}} =
             HomeWidgets.update(ws, wid1, %{"schedule_id" => "sch1_does_not_exist"})

    # 2. Active widget whose Schedule was directly deleted -> register_and_pin_view (ui.create(pin)) succeeds
    wid2 = unique_widget_id()
    sched2 = create_owned_schedule!(ws, wid2)

    {:ok, _w2} =
      HomeWidgets.create(ws, %{
        "id" => wid2,
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Direct Deleted Schedule Card",
        "schedule_id" => sched2["id"],
        "owns_source" => true
      })

    assert :ok = Schedules.delete(sched2["id"])

    assert {:ok, updated2, nil} =
             HomeWidgets.register_and_pin_view(
               ws,
               unique_uuid(),
               %{
                 "version" => 5,
                 "view" => %{"type" => "surface", "title" => "Refreshed", "children" => []},
                 "state" => %{}
               },
               %{"widget_id" => wid2, "title" => "Refreshed"}
             )

    assert updated2["id"] == wid2
    assert is_nil(updated2["schedule_id"])
    assert updated2["source_missing"] == true
  end

  test "R3 P1-3: SalixAgent.Loops.create replacing a Task Loop program preserves ownership when target_widget_id omitted and stamps ownership when config omitted" do
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.configure_control_fixtures!()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      if is_nil(prev_s3),
        do: SystemsRuntime.delete_env(:salix_store, :s3_backend),
        else: SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3)
    end)

    agent_id = SalixAgent.TestSupport.new_agent_id()
    agent = SalixAgent.TestSupport.create_control_agent!(agent_id, %{"role" => "worker"})
    ws = agent["group_id"]
    tenant_id = agent["tenant_id"]
    {:ok, [sp]} = HomeSpaces.list(ws)
    session_id = SalixStore.Ids.new_session_id()
    task_conv_1 = unique_id("cnv1_r3_p13_a")
    task_conv_2 = unique_id("cnv1_r3_p13_b")

    elf_v1 = <<0x7F, ?E, ?L, ?F, 1, 1>>
    elf_v2 = <<0x7F, ?E, ?L, ?F, 2, 2>>

    for {path, bin} <- [{"/loops/v1.elf", elf_v1}, {"/loops/v2.elf", elf_v2}] do
      {:ok, ev} = SalixAgent.AgentWorkspace.prepare_write(agent_id, path, bin)

      {:ok, _} =
        SalixAgent.AgentWorkspace.seed_operation(
          agent_id,
          "r3-p13:#{SystemsRuntime.Proc.unique_integer([:positive])}",
          %{},
          [ev]
        )
    end

    w1_id = unique_widget_id()
    w2_id = unique_widget_id()

    {:ok, w1} =
      HomeWidgets.create(ws, %{
        "id" => w1_id,
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Task Loop Card A"
      })

    {:ok, w2} =
      HomeWidgets.create(ws, %{
        "id" => w2_id,
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Task Loop Card B"
      })

    # Case A: Task Loop 1 initially created with target_widget_id = w1, then replaced with
    # new config and NO target_widget_id -> ownership preserved and delete(w1) pauses Loop
    {:ok, %{"loop_id" => l1_id}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => task_conv_1,
        "trigger" => %{"every_minutes" => 15}
      })

    task_ctx_1 = %{
      agent_id: agent_id,
      session_id: session_id,
      role: "worker",
      conversation_id: task_conv_1,
      task_conversation_id: task_conv_1
    }

    assert {:ok, %{"loop_id" => ^l1_id}} =
             SalixAgent.Loops.create(task_ctx_1, %{
               "path" => "/loops/v1.elf",
               "config" => %{"interval" => 30},
               "target_widget_id" => w1["id"]
             })

    {:ok, _} = HomeWidgets.update(ws, w1["id"], %{"loop_id" => l1_id, "owns_source" => true})

    assert {:ok, %{"loop_id" => ^l1_id}} =
             SalixAgent.Loops.create(task_ctx_1, %{
               "path" => "/loops/v2.elf",
               "config" => %{"interval" => 60}
             })

    {:ok, replaced_a} = SalixStore.Loops.get(l1_id)
    assert replaced_a["config"]["interval"] == 60
    assert replaced_a["config"]["owned_by_widget_id"] == w1["id"]
    assert replaced_a["config"]["owned_by_workspace_id"] == ws

    assert {:ok, del_a} = HomeWidgets.delete_with_meta(ws, w1["id"])
    assert del_a["paused_loop_id"] == l1_id

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             SalixStore.Loops.get(l1_id)

    # Case B: Task Loop 2 initially created with config (no ownership yet), then replaced with
    # target_widget_id = w2 and NO config -> preserves existing config AND stamps w2 ownership
    {:ok, %{"loop_id" => l2_id}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => task_conv_2,
        "trigger" => %{"every_minutes" => 15}
      })

    task_ctx_2 = %{
      agent_id: agent_id,
      session_id: session_id,
      role: "worker",
      conversation_id: task_conv_2,
      task_conversation_id: task_conv_2
    }

    assert {:ok, %{"loop_id" => ^l2_id}} =
             SalixAgent.Loops.create(task_ctx_2, %{
               "path" => "/loops/v1.elf",
               "config" => %{"interval" => 45}
             })

    assert {:ok, %{"loop_id" => ^l2_id}} =
             SalixAgent.Loops.create(task_ctx_2, %{
               "path" => "/loops/v2.elf",
               "target_widget_id" => w2["id"]
             })

    {:ok, replaced_b} = SalixStore.Loops.get(l2_id)
    assert replaced_b["config"]["interval"] == 45
    assert replaced_b["config"]["owned_by_widget_id"] == w2["id"]
    assert replaced_b["config"]["owned_by_workspace_id"] == ws

    {:ok, _} = HomeWidgets.update(ws, w2["id"], %{"loop_id" => l2_id, "owns_source" => true})
    assert {:ok, del_b} = HomeWidgets.delete_with_meta(ws, w2["id"])
    assert del_b["paused_loop_id"] == l2_id

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             SalixStore.Loops.get(l2_id)
  end

  test "R3 P1-4/P1-5/P2-2/P2-3: widget_watch.c handles UTF-8, web.http_request envelope, HTTP 500, numeric id, oscillating alerts, and non-blocking rate-limited notify" do
    if SalixAgent.SpinfoamFixture.available?() do
      case Host.start_link(reconciler: nil) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end

      source =
        Path.expand(
          "../../../../resources/salix-system-files/skills/loop-tasks/scripts/widget_watch.c",
          __DIR__
        )
        |> File.read!()

      elf = SalixAgent.SpinfoamFixture.compile!(source)
      assert is_binary(elf)
      assert byte_size(elf) > 0

      long_zh = String.duplicate("中", 100) <> "abc"

      config = %{
        "fetch_tool" => "web.http_request",
        "fetch_args" => %{"method" => "GET", "url" => "https://example.test/status"},
        "items_field" => "items",
        "key_field" => "id",
        "summary_field" => "title",
        "title" => "服务监控",
        "icon" => "activity",
        "watch_keys" => ["svc-1", "42"],
        "state" => %{}
      }

      capabilities =
        Enum.map(
          [
            "loop.next_run",
            "home.widget.read_state",
            "web.http_request",
            "home.widget.refresh",
            "loop.state.put",
            "agent.notify"
          ],
          &%{"name" => &1, "arguments" => %{}}
        )

      {:ok, id} =
        Host.object_load(
          %{kind: :script, owner: SystemsRuntime.Proc.self(), agent_id: "test_ww"},
          elf,
          config,
          capabilities
        )

      http_ok = fn payload ->
        {:ok,
         %{
           "status" => 200,
           "ok" => true,
           "headers" => %{"content-type" => "application/json"},
           "body" => Jason.encode!(payload)
         }}
      end

      http_500 =
        {:ok,
         %{
           "status" => 500,
           "ok" => false,
           "headers" => %{},
           "body" => Jason.encode!(%{"items" => []})
         }}

      # Script 8 polls covering all R3 P1-4/P1-5/P2-2/P2-3 invariants:
      # Poll 1: initial baseline with Chinese/UTF-8 + numeric id=42 (refresh ok -> baseline saved, NO notify!)
      # Poll 2: HTTP 500 with ok:false and empty items -> MUST NOT refresh/wipe card!
      # Poll 3: all-invalid items (missing id) -> MUST NOT refresh/wipe card!
      # Poll 4: svc-1 Down ("服务中断") + refresh returns no_bound_widget -> NO state.put, NO notify!
      # Poll 5: svc-1 still Down -> refresh ok, agent.notify returns rate_limited -> pending_notify saved!
      # Poll 6: id=42 changes ("café {v2}") while pending_notify still rate_limited -> MUST STILL refresh card AND retry pending_notify with same dedup_key!
      # Poll 7: svc-1 recovers ("恢复正常"), retry of pending_notify succeeds (queued) -> card refreshed + alert #2 queued!
      # Poll 8: svc-1 oscillates back to Down ("服务中断") -> MUST alert AGAIN (seq=3, NOT silenced by old g_notified)!
      script = %{
        next_runs:
          Enum.map(1..8, fn _ -> {:ok, %{"next_run_at" => 0}} end) ++ [{:ok, %{"ended" => true}}],
        fetches: [
          http_ok.(%{
            "items" => [
              %{"id" => "svc-1", "title" => "正常 #{long_zh}"},
              %{"id" => 42, "title" => "café 正常"}
            ]
          }),
          http_500,
          http_ok.(%{"items" => [%{"bad" => 1}]}),
          http_ok.(%{
            "items" => [
              %{"id" => "svc-1", "title" => "服务中断 {v2}"},
              %{"id" => 42, "title" => "café 正常"}
            ]
          }),
          http_ok.(%{
            "items" => [
              %{"id" => "svc-1", "title" => "服务中断 {v2}"},
              %{"id" => 42, "title" => "café 正常"}
            ]
          }),
          http_ok.(%{
            "items" => [
              %{"id" => "svc-1", "title" => "服务中断 {v2}"},
              %{"id" => 42, "title" => "café 波动"}
            ]
          }),
          http_ok.(%{
            "items" => [
              %{"id" => "svc-1", "title" => "恢复正常"},
              %{"id" => 42, "title" => "café 波动"}
            ]
          }),
          http_ok.(%{
            "items" => [
              %{"id" => "svc-1", "title" => "服务中断 {v2}"},
              %{"id" => 42, "title" => "café 波动"}
            ]
          })
        ],
        refreshes: [
          {:ok, %{"status" => "refreshed", "widget_id" => "wid_ww_1"}},
          {:ok, %{"status" => "no_bound_widget"}},
          {:ok, %{"status" => "refreshed", "widget_id" => "wid_ww_1"}},
          {:ok, %{"status" => "refreshed", "widget_id" => "wid_ww_1"}},
          {:ok, %{"status" => "refreshed", "widget_id" => "wid_ww_1"}},
          {:ok, %{"status" => "refreshed", "widget_id" => "wid_ww_1"}}
        ],
        notifies: [
          {:error, "rate_limited"},
          {:error, "rate_limited"},
          {:ok, %{"status" => "queued"}},
          {:ok, %{"status" => "queued"}},
          {:ok, %{"status" => "queued"}}
        ]
      }

      calls =
        try do
          :ok = Host.object_start(id)
          collect_widget_watch(id, script, [])
        after
          Host.object_unload(id)
        end

      # Poll 1 (init), Poll 4 (no_bound_widget), Poll 5 (retry ok), Poll 6 (id=42 changed despite rate_limited notify!),
      # Poll 7 (recover), Poll 8 (oscillate back to Down) => 6 refreshes total.
      # Poll 2 (HTTP 500) and Poll 3 (all-invalid items) MUST NOT trigger refresh!
      refresh_calls = Enum.filter(calls, &(elem(&1, 0) == "home.widget.refresh"))
      assert length(refresh_calls) == 6

      # Verify UTF-8 Chinese title survived without PROGRAM_FAULT
      [{_, r1} | _] = refresh_calls
      assert r1["title"] == "服务监控"

      # Verify notify calls:
      # n1 (poll 5, seq=1, rate_limited), n2 (poll 6 retry, SAME dedup_key, rate_limited),
      # n3 (poll 7 retry, SAME dedup_key, queued), n4 (poll 7 recovery, seq=2, queued),
      # n5 (poll 8 second Down oscillation, seq=3, queued — NOT permanently silenced!)
      notify_calls = Enum.filter(calls, &(elem(&1, 0) == "agent.notify"))
      assert length(notify_calls) == 5
      [{_, n1}, {_, n2}, {_, n3}, {_, n4}, {_, n5}] = notify_calls
      assert n1["dedup_key"] == n2["dedup_key"]
      assert n2["dedup_key"] == n3["dedup_key"]
      assert String.starts_with?(n1["dedup_key"], "wmon:wid_ww_1:1:")
      assert String.starts_with?(n4["dedup_key"], "wmon:wid_ww_1:2:")
      assert String.starts_with?(n5["dedup_key"], "wmon:wid_ww_1:3:")
      assert String.contains?(n1["content"], "服务中断")
      assert String.contains?(n5["content"], "服务中断")
      refute String.contains?(n1["content"], "{")
      refute String.contains?(n1["content"], "}")
    end
  end

  defp collect_widget_watch(id, script, calls) do
    SystemsRuntime.Proc.receive do
      {:script_host_call, ^id, rpc, name, args} ->
        {reply, script} =
          case name do
            "loop.next_run" ->
              [r | rest] = script.next_runs
              {r, %{script | next_runs: rest}}

            "home.widget.read_state" ->
              {{:ok,
                %{
                  "status" => "ok",
                  "widget_id" => "wid_ww_1",
                  "state_json" => %{"_notify_mode" => "heads_up", "watch_keys" => ["svc-1", "42"]},
                  "records" => []
                }}, script}

            "web.http_request" ->
              [reply | rest] = script.fetches
              {reply, %{script | fetches: rest}}

            "home.widget.refresh" ->
              [r | rest] = script.refreshes
              {r, %{script | refreshes: rest}}

            "loop.state.put" ->
              {{:ok, %{"status" => "stored"}}, script}

            "agent.notify" ->
              [r | rest] = script.notifies
              {r, %{script | notifies: rest}}
          end

        Host.host_reply(rpc, reply)
        collect_widget_watch(id, script, calls ++ [{name, args}])

      {:script_terminal, ^id, status} ->
        assert status["outcome"]["exit_code"] == 0,
               "widget_watch.c terminated abnormally: #{inspect(status)}"

        calls
    end
  end
end
