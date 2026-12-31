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
      collaboration_policy: :ordinary,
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

    loop_widget_id = unique_widget_id()
    sched_widget_id = unique_widget_id()
    loop = create_owned_loop!(ws, loop_widget_id)
    sched = create_owned_schedule!(ws, sched_widget_id)

    # Binding both a live Loop and a live Schedule onto a single widget is rejected atomically
    assert {:error, :already_bound} =
             HomeWidgets.create(ws, %{
               "id" => loop_widget_id,
               "space_id" => default_space["id"],
               "kind" => "custom_ui",
               "title" => "Dual Source Rejected",
               "loop_id" => loop["id"],
               "schedule_id" => sched["id"],
               "owns_source" => true
             })

    {:ok, loop_widget} =
      HomeWidgets.create(ws, %{
        "id" => loop_widget_id,
        "space_id" => default_space["id"],
        "kind" => "custom_ui",
        "title" => "BTC Price Watch",
        "loop_id" => loop["id"],
        "owns_source" => true
      })

    {:ok, sched_widget} =
      HomeWidgets.create(ws, %{
        "id" => sched_widget_id,
        "space_id" => default_space["id"],
        "kind" => "custom_ui",
        "title" => "Daily Digest Watch",
        "schedule_id" => sched["id"],
        "owns_source" => true
      })

    refute Map.has_key?(loop_widget["state_json"], "_owns_source")
    assert loop_widget["source_status"] == "active"
    assert sched_widget["source_status"] == "active"

    # Ownership stamped onto both Loop config and Schedule attrs
    {:ok, stamped_loop} = SalixStore.Loops.get(loop["id"])
    assert stamped_loop["config"]["owned_by_widget_id"] == loop_widget["id"]

    {:ok, stamped_sched} = Schedules.get(sched["id"])
    assert stamped_sched["owned_by_widget_id"] == sched_widget["id"]

    # Concurrent delete on loop_widget: exactly one wins, pauses Loop atomically
    loop_results =
      1..4
      |> Task.async_stream(fn _ -> HomeWidgets.delete_with_meta(ws, loop_widget["id"]) end,
        max_concurrency: 4
      )
      |> Enum.map(fn {:ok, res} -> res end)

    loop_oks = Enum.filter(loop_results, &match?({:ok, _}, &1))
    loop_not_founds = Enum.filter(loop_results, &(&1 == {:error, :not_found}))
    assert length(loop_oks) == 1
    assert length(loop_not_founds) == 3

    [{:ok, loop_meta}] = loop_oks
    assert loop_meta["deleted"] == true
    assert loop_meta["paused_loop_id"] == loop["id"]
    refute Map.has_key?(loop_meta, "shared_loop_still_active")

    # Concurrent delete on sched_widget: exactly one wins, pauses Schedule atomically
    sched_results =
      1..4
      |> Task.async_stream(fn _ -> HomeWidgets.delete_with_meta(ws, sched_widget["id"]) end,
        max_concurrency: 4
      )
      |> Enum.map(fn {:ok, res} -> res end)

    sched_oks = Enum.filter(sched_results, &match?({:ok, _}, &1))
    assert length(sched_oks) == 1
    [{:ok, sched_meta}] = sched_oks
    assert sched_meta["deleted"] == true
    assert sched_meta["paused_schedule_id"] == sched["id"]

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
    assert paused_sched["paused_by_widget_id"] == sched_widget["id"]
    assert is_integer(paused_sched["paused_at"])

    {:ok, due} = Schedules.due_candidates(SystemsClock.system_time(:millisecond) + 60_000)
    refute Enum.any?(due, &(&1["id"] == sched["id"]))

    # Runtime port released the live actor once
    assert FakeSourceLifecycle.events() == [{:release_after_pause, loop["agent_id"], loop["id"]}]

    # Undo (same-ID create) atomically restores Loop & Schedule with 100% intact checkpoint
    {:ok, restored_loop_widget} =
      HomeWidgets.create(ws, %{
        "id" => loop_widget["id"],
        "space_id" => default_space["id"],
        "kind" => "custom_ui",
        "title" => "BTC Price Watch"
      })

    {:ok, restored_sched_widget} =
      HomeWidgets.create(ws, %{
        "id" => sched_widget["id"],
        "space_id" => default_space["id"],
        "kind" => "custom_ui",
        "title" => "Daily Digest Watch"
      })

    assert restored_loop_widget["id"] == loop_widget["id"]
    assert restored_loop_widget["source_status"] == "active"
    assert restored_sched_widget["id"] == sched_widget["id"]
    assert restored_sched_widget["source_status"] == "active"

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
    loop_widget_id = unique_widget_id()
    sched_widget_id = unique_widget_id()
    loop = create_owned_loop!(ws, loop_widget_id, %{"task_conversation_id" => task_conv_id})
    sched = create_owned_schedule!(ws, sched_widget_id)

    {:ok, loop_widget} =
      HomeWidgets.create(ws, %{
        "id" => loop_widget_id,
        "space_id" => default_space["id"],
        "kind" => "custom_ui",
        "title" => "Expiring Loop Monitor",
        "loop_id" => loop["id"],
        "owns_source" => true
      })

    {:ok, sched_widget} =
      HomeWidgets.create(ws, %{
        "id" => sched_widget_id,
        "space_id" => default_space["id"],
        "kind" => "custom_ui",
        "title" => "Expiring Schedule Monitor",
        "schedule_id" => sched["id"],
        "owns_source" => true
      })

    assert {:ok, _} = HomeWidgets.delete_with_meta(ws, loop_widget["id"])
    assert {:ok, _} = HomeWidgets.delete_with_meta(ws, sched_widget["id"])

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

    worker_ctx =
      ctx_for(ws, "worker")
      |> Map.put(:session_id, unique_id("ses1_hwl_proj"))
      |> Map.put(:trusted_origins, [
        %{
          "provider" => "internal",
          "source" => "home_widget_refresh",
          "target_widget_id" => widget["id"]
        }
      ])

    loop =
      create_owned_loop!(ws, widget["id"], %{
        "agent_id" => worker_ctx.agent_id,
        "session_id" => worker_ctx.session_id
      })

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
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      conversation_id: task_conv_1,
      task_conversation_id: task_conv_1,
      trusted_origins: [
        %{
          "provider" => "internal",
          "conversation_kind" => "agent_task",
          "conversation_id" => task_conv_1,
          "target_widget_id" => w1["id"]
        }
      ]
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
    assert replaced_a["config"]["supports_widget_refresh"] == false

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
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      conversation_id: task_conv_2,
      task_conversation_id: task_conv_2,
      trusted_origins: [
        %{
          "provider" => "internal",
          "conversation_kind" => "agent_task",
          "conversation_id" => task_conv_2,
          "target_widget_id" => w2["id"]
        }
      ]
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

  test "widget_watch.c handles home_widget.refresh while sleeping, forces refresh on unchanged data, and acks event" do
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

      config = %{
        "fetch_tool" => "web.http_request",
        "fetch_args" => %{"method" => "GET", "url" => "https://example.test/sales"},
        "items_field" => "items",
        "key_field" => "id",
        "summary_field" => "title",
        "title" => "翰墨每日销量",
        "icon" => "chart",
        "watch_keys" => [],
        "supports_widget_refresh" => true,
        "state" => %{}
      }

      capabilities =
        Enum.map(
          [
            "loop.next_run",
            "loop.ack",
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
          %{kind: :script, owner: SystemsRuntime.Proc.self(), agent_id: "test_ww_refresh"},
          elf,
          config,
          capabilities
        )

      same_payload = %{
        "status" => 200,
        "ok" => true,
        "headers" => %{"content-type" => "application/json"},
        "body" => Jason.encode!(%{"items" => [%{"id" => "day-1", "title" => "2,230"}]})
      }

      future_due = SystemsClock.system_time(:millisecond) + 3_600_000

      script = %{
        next_runs: [{:ok, %{"next_run_at" => 0}}, {:ok, %{"next_run_at" => future_due}}],
        fetches: [{:ok, same_payload}, {:ok, same_payload}],
        refreshes: [
          {:ok, %{"status" => "refreshed", "widget_id" => "wid_ww_1"}},
          {:ok, %{"status" => "refreshed", "widget_id" => "wid_ww_1"}}
        ],
        notifies: [],
        on_second_next_run: fn ->
          # First send an ephemeral poke (no loop.ack), then a durable refresh event (calls loop.ack)
          Host.event_deliver(
            id,
            "widget_refresh:wid_ww_1:41",
            "home_widget.refresh",
            %{"source" => "home_widget_refresh", "widget_id" => "wid_ww_1", "ephemeral" => true}
          )

          Host.event_deliver(
            id,
            "widget_refresh:wid_ww_1:42",
            "home_widget.refresh",
            %{"source" => "home_widget_refresh", "widget_id" => "wid_ww_1"}
          )
        end,
        stop_after_ack: true
      }

      # Add a third fetch/refresh pair for the second event
      script = %{
        script
        | fetches: [{:ok, same_payload}, {:ok, same_payload}, {:ok, same_payload}],
          refreshes: [
            {:ok, %{"status" => "refreshed", "widget_id" => "wid_ww_1"}},
            {:ok, %{"status" => "refreshed", "widget_id" => "wid_ww_1"}},
            {:ok, %{"status" => "refreshed", "widget_id" => "wid_ww_1"}}
          ]
      }

      calls =
        try do
          :ok = Host.object_start(id)
          collect_widget_watch(id, script, [])
        after
          Host.object_unload(id)
        end

      refresh_calls = Enum.filter(calls, &(elem(&1, 0) == "home.widget.refresh"))
      ack_calls = Enum.filter(calls, &(elem(&1, 0) == "loop.ack"))
      state_put_calls = Enum.filter(calls, &(elem(&1, 0) == "loop.state.put"))

      # 1 initial baseline refresh + 2 forced manual refreshes despite unchanged data
      assert length(refresh_calls) == 3
      # Ephemeral poke skipped redundant loop.ack; durable event called loop.ack
      assert [{"loop.ack", %{"event_id" => "widget_refresh:wid_ww_1:42"}}] = ack_calls
      # Unchanged manual refreshes should not write redundant checkpoints
      assert length(state_put_calls) == 1
    end
  end

  defp collect_widget_watch(id, script, calls) do
    SystemsRuntime.Proc.receive do
      {:script_host_call, ^id, rpc, name, args} ->
        {reply, script} =
          case name do
            "loop.next_run" ->
              [r | rest] = script.next_runs

              if rest == [] and is_function(Map.get(script, :on_second_next_run), 0) do
                script.on_second_next_run.()
              end

              {r, %{script | next_runs: rest}}

            "loop.ack" ->
              {{:ok, %{"status" => "acked", "event_id" => args["event_id"]}}, script}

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

        if name == "loop.ack" and Map.get(script, :stop_after_ack, false) do
          calls ++ [{name, args}]
        else
          collect_widget_watch(id, script, calls ++ [{name, args}])
        end

      {:script_terminal, ^id, status} ->
        assert status["outcome"]["exit_code"] == 0,
               "widget_watch.c terminated abnormally: #{inspect(status)}"

        calls
    end
  end

  test "request_task_loop and Loops.create auto-bind HomeWidget, preserve ownership on restart, and enforce bind guards" do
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

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    ws = SalixStore.Ids.new_group_id(tenant_id)
    other_ws = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(ws, %{"name" => "Auto Bind Home"})
    SalixAgent.TestSupport.create_control_group!(other_ws, %{"name" => "Other Home"})

    agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, ws, %{
        "name" => "AutoBindWorker",
        "role" => "worker"
      })

    agent_id = agent["agent_id"]
    session_id = SalixStore.Ids.new_session_id()
    elf_ab = <<0x7F, ?E, ?L, ?F, 1, 1>>
    {:ok, ev} = SalixAgent.AgentWorkspace.prepare_write(agent_id, "/loops/ab.elf", elf_ab)

    {:ok, _} =
      SalixAgent.AgentWorkspace.seed_operation(
        agent_id,
        "ab:#{SystemsRuntime.Proc.unique_integer([:positive])}",
        %{},
        [ev]
      )

    {:ok, [sp]} = HomeSpaces.list(ws)
    {:ok, [other_sp]} = HomeSpaces.list(other_ws)

    {:ok, w_pending} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Shanghai Weather"
      })

    {:ok, w_create} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "PR Status"
      })

    {:ok, w_legacy} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Legacy Unlinked"
      })

    {:ok, w_other} =
      HomeWidgets.create(other_ws, %{
        "space_id" => other_sp["id"],
        "kind" => "custom_ui",
        "title" => "Cross Workspace"
      })

    # 1. request_task_loop rejects cross-workspace target_widget_id atomically (no orphan row)
    xws_conv = unique_id("cnv1_ab_xws")

    assert {:error, :not_found} =
             SalixAgent.Loops.request_task_loop(%{
               "tenant_id" => tenant_id,
               "group_id" => ws,
               "agent_id" => agent_id,
               "task_conversation_id" => xws_conv,
               "trigger" => %{"every_minutes" => 15},
               "target_widget_id" => w_other["id"]
             })

    assert {:ok, []} = SalixStore.Loops.list_by_tasks(ws, [xws_conv])

    # 2. request_task_loop with target_widget_id stamps ownership and auto-binds widget immediately
    task_conv_1 = unique_id("cnv1_ab_1")

    assert {:ok, %{"loop_id" => l1_id}} =
             SalixAgent.Loops.request_task_loop(%{
               "tenant_id" => tenant_id,
               "group_id" => ws,
               "agent_id" => agent_id,
               "task_conversation_id" => task_conv_1,
               "trigger" => %{"every_minutes" => 15},
               "target_widget_id" => w_pending["id"]
             })

    {:ok, bound_w1} = HomeWidgets.get(ws, w_pending["id"])
    assert bound_w1["loop_id"] == l1_id
    assert bound_w1["source_loop_task_id"] == task_conv_1
    assert bound_w1["source_conversation_id"] == task_conv_1

    # 3. Loops.create with target_widget_id auto-binds widget without a separate home.widget.update
    task_conv_2 = unique_id("cnv1_ab_2")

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
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      conversation_id: task_conv_2,
      task_conversation_id: task_conv_2,
      trusted_origins: [
        %{
          "provider" => "internal",
          "conversation_kind" => "agent_task",
          "conversation_id" => task_conv_2,
          "target_widget_id" => w_create["id"]
        }
      ]
    }

    assert {:ok, %{"loop_id" => ^l2_id}} =
             SalixAgent.Loops.create(task_ctx_2, %{
               "path" => "/loops/ab.elf",
               "config" => %{},
               "target_widget_id" => w_create["id"]
             })

    {:ok, bound_w2} = HomeWidgets.get(ws, w_create["id"])
    assert bound_w2["loop_id"] == l2_id
    assert bound_w2["source_loop_task_id"] == task_conv_2

    # 4. Loops.create falls back to sealed trusted_origin target_widget_id when omitted
    task_conv_3 = unique_id("cnv1_ab_3")

    {:ok, %{"loop_id" => l3_id}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => task_conv_3,
        "trigger" => %{"every_minutes" => 15}
      })

    task_ctx_3 = %{
      agent_id: agent_id,
      session_id: session_id,
      role: "worker",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      conversation_id: task_conv_3,
      task_conversation_id: task_conv_3,
      trusted_origins: [
        %{
          "provider" => "internal",
          "conversation_kind" => "agent_task",
          "conversation_id" => task_conv_3,
          "target_widget_id" => w_legacy["id"]
        }
      ]
    }

    assert {:ok, %{"loop_id" => ^l3_id}} =
             SalixAgent.Loops.create(task_ctx_3, %{
               "path" => "/loops/ab.elf",
               "config" => %{}
             })

    {:ok, bound_w3} = HomeWidgets.get(ws, w_legacy["id"])
    assert bound_w3["loop_id"] == l3_id
    assert bound_w3["source_loop_task_id"] == task_conv_3

    # 5. Restarting an ended widget-owned Loop via request_task_loop preserves owned_by_widget_id
    #    and rebinds home_widgets.loop_id to the new Loop ID
    assert {:ok, _} = SalixAgent.Loops.end_loop(l3_id, "max_runs")

    assert {:ok, %{"loop_id" => l3_restarted_id}} =
             SalixAgent.Loops.request_task_loop(%{
               "tenant_id" => tenant_id,
               "group_id" => ws,
               "agent_id" => agent_id,
               "task_conversation_id" => task_conv_3,
               "trigger" => %{"every_minutes" => 30}
             })

    assert l3_restarted_id != l3_id
    {:ok, rebound_w3} = HomeWidgets.get(ws, w_legacy["id"])
    assert rebound_w3["loop_id"] == l3_restarted_id
    assert rebound_w3["source_loop_task_id"] == task_conv_3

    # 6. A different Task's request_task_loop MUST NOT silently kill an existing pending Loop (:already_bound),
    #    and an independent active Loop is also protected (:already_bound)
    task_conv_replace = unique_id("cnv1_ab_rep")

    assert {:error, :already_bound} =
             SalixAgent.Loops.request_task_loop(%{
               "tenant_id" => tenant_id,
               "group_id" => ws,
               "agent_id" => agent_id,
               "task_conversation_id" => task_conv_replace,
               "trigger" => %{"every_minutes" => 10},
               "target_widget_id" => w_pending["id"]
             })

    assert {:ok, []} = SalixStore.Loops.list_by_tasks(ws, [task_conv_replace])

    assert {:ok, %{"loop_id" => ^l1_id, "source_loop_task_id" => ^task_conv_1}} =
             HomeWidgets.get(ws, w_pending["id"])

    assert {:ok, %{"status" => "pending"}} = SalixStore.Loops.get(l1_id)

    # Cross-source guard: card with an ended Loop + an active Schedule rejects binding a new Loop
    {:ok, w_ended_plus_sched} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Ended Loop Plus Active Schedule"
      })

    ended_conv = unique_id("cnv1_ab_es")

    {:ok, %{"loop_id" => l_ended_first}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => ended_conv,
        "trigger" => %{"every_minutes" => 15},
        "target_widget_id" => w_ended_plus_sched["id"]
      })

    assert {:ok, _} = SalixAgent.Loops.end_loop(l_ended_first, "max_runs")

    sched_now = SystemsClock.system_time(:millisecond)
    sched_takeover_id = unique_id("sch1_takeover")

    {:ok, _} =
      SalixStore.Schedules.create(
        %{
          "id" => sched_takeover_id,
          "receiver" => "agent",
          "agent_id" => agent_id,
          "session_id" => session_id,
          "prompt" => "takeover schedule",
          "interval_minutes" => 20,
          "status" => "active",
          "payload" => %{"agent_group_id" => ws},
          "created_at" => sched_now,
          "updated_at" => sched_now
        },
        sched_now + 60_000
      )

    {:ok, _} =
      HomeWidgets.update(ws, w_ended_plus_sched["id"], %{"schedule_id" => sched_takeover_id})

    # Attaching a live Schedule to a card with an ended Loop clears the dead loop_id pointer automatically
    assert {:ok, %{"loop_id" => nil, "schedule_id" => ^sched_takeover_id}} =
             HomeWidgets.get(ws, w_ended_plus_sched["id"])

    # Even if a legacy row still carried both an ended loop_id and an active schedule_id, bind_or_restart_loop rejects it
    SalixStore.Repo.query!(
      "UPDATE home_widgets SET loop_id = $1 WHERE workspace_id = $2 AND id = $3",
      [l_ended_first, ws, w_ended_plus_sched["id"]]
    )

    conflict_conv = unique_id("cnv1_ab_es_new")

    assert {:error, :already_bound} =
             SalixAgent.Loops.request_task_loop(%{
               "tenant_id" => tenant_id,
               "group_id" => ws,
               "agent_id" => agent_id,
               "task_conversation_id" => conflict_conv,
               "trigger" => %{"every_minutes" => 15},
               "target_widget_id" => w_ended_plus_sched["id"]
             })

    assert {:ok, []} = SalixStore.Loops.list_by_tasks(ws, [conflict_conv])

    independent_loop = create_loop!(ws)

    {:ok, w_indep} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Shared Loop Card",
        "loop_id" => independent_loop["id"]
      })

    indep_task_conv = unique_id("cnv1_ab_indep")

    assert {:error, :already_bound} =
             SalixAgent.Loops.request_task_loop(%{
               "tenant_id" => tenant_id,
               "group_id" => ws,
               "agent_id" => agent_id,
               "task_conversation_id" => indep_task_conv,
               "trigger" => %{"every_minutes" => 10},
               "target_widget_id" => w_indep["id"]
             })

    assert {:ok, []} = SalixStore.Loops.list_by_tasks(ws, [indep_task_conv])

    # 7. request_task_loop atomically rejects soft-archived and deleted widgets with zero orphan rows
    SalixStore.Repo.query!(
      "UPDATE home_widgets SET phase = 'archived' WHERE id = $1",
      [w_pending["id"]]
    )

    archived_task_conv = unique_id("cnv1_ab_arch")

    assert {:error, :widget_archived} =
             SalixAgent.Loops.request_task_loop(%{
               "tenant_id" => tenant_id,
               "group_id" => ws,
               "agent_id" => agent_id,
               "task_conversation_id" => archived_task_conv,
               "trigger" => %{"every_minutes" => 10},
               "target_widget_id" => w_pending["id"]
             })

    assert {:ok, []} = SalixStore.Loops.list_by_tasks(ws, [archived_task_conv])

    assert {:ok, _} = HomeWidgets.delete_with_meta(ws, w_pending["id"])
    deleted_task_conv = unique_id("cnv1_ab_del")

    assert {:error, :widget_archived} =
             SalixAgent.Loops.request_task_loop(%{
               "tenant_id" => tenant_id,
               "group_id" => ws,
               "agent_id" => agent_id,
               "task_conversation_id" => deleted_task_conv,
               "trigger" => %{"every_minutes" => 10},
               "target_widget_id" => w_pending["id"]
             })

    assert {:ok, []} = SalixStore.Loops.list_by_tasks(ws, [deleted_task_conv])

    missing_task_conv = unique_id("cnv1_ab_missing")

    assert {:error, :not_found} =
             SalixAgent.Loops.request_task_loop(%{
               "tenant_id" => tenant_id,
               "group_id" => ws,
               "agent_id" => agent_id,
               "task_conversation_id" => missing_task_conv,
               "trigger" => %{"every_minutes" => 10},
               "target_widget_id" => unique_widget_id()
             })

    assert {:ok, []} = SalixStore.Loops.list_by_tasks(ws, [missing_task_conv])

    {:ok, layout} = HomeWidgets.get_layout(ws)
    by_id = Map.new(layout["widgets"], &{&1["id"], &1})

    assert by_id[w_create["id"]]["loop_id"] == l2_id
    assert by_id[w_create["id"]]["source_loop_task_id"] == task_conv_2
    assert by_id[w_legacy["id"]]["loop_id"] == l3_restarted_id
    assert by_id[w_legacy["id"]]["source_loop_task_id"] == task_conv_3
  end

  test "shared Loop protection on replace, multi-widget migration on restart, and widget_archived pending Loop activation block" do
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

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    ws = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(ws, %{"name" => "Shared Loop & Pending Archive"})

    agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, ws, %{
        "name" => "SharedWorker",
        "role" => "worker"
      })

    agent_id = agent["agent_id"]
    session_id = SalixStore.Ids.new_session_id()

    {:ok, ev} =
      SalixAgent.AgentWorkspace.prepare_write(
        agent_id,
        "/loops/sh.elf",
        <<0x7F, ?E, ?L, ?F, 1, 1>>
      )

    {:ok, _} =
      SalixAgent.AgentWorkspace.seed_operation(
        agent_id,
        "sh:#{SystemsRuntime.Proc.unique_integer([:positive])}",
        %{},
        [ev]
      )

    {:ok, [sp]} = HomeSpaces.list(ws)
    {:ok, sp2} = HomeSpaces.create(ws, %{"name" => "Shared Space"})

    # 1. Two cards (W1, W2) in different spaces share one widget-owned Loop L1: replacing W1's Loop does NOT kill L1 (W2 still uses it)
    {:ok, w1} =
      HomeWidgets.create(ws, %{"space_id" => sp["id"], "kind" => "custom_ui", "title" => "W1"})

    task_shared = unique_id("cnv1_sh_1")

    {:ok, %{"loop_id" => l_shared}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => task_shared,
        "trigger" => %{"every_minutes" => 15},
        "target_widget_id" => w1["id"]
      })

    {:ok, w2} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "title" => "W2",
        "loop_id" => l_shared
      })

    assert w1["id"] != w2["id"]

    # Another Task's request_task_loop cannot silently replace W1's pending Loop
    task_w1_new = unique_id("cnv1_sh_rep")

    assert {:error, :already_bound} =
             SalixAgent.Loops.request_task_loop(%{
               "tenant_id" => tenant_id,
               "group_id" => ws,
               "agent_id" => agent_id,
               "task_conversation_id" => task_w1_new,
               "trigger" => %{"every_minutes" => 10},
               "target_widget_id" => w1["id"]
             })

    assert {:ok, []} = SalixStore.Loops.list_by_tasks(ws, [task_w1_new])

    # Explicit Router replacement (allow_replace_owned: true) swaps W1's Loop to l_w1_new,
    # keeps l_shared alive because W2 still references it, and transfers owned_by_widget_id -> W2
    router_replace_ctx = %{
      agent_id: agent_id,
      session_id: SalixStore.Ids.new_session_id(),
      group_id: ws,
      tenant_id: tenant_id,
      role: "router",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true
    }

    replaced_loop =
      Jason.decode!(
        SalixAgent.Tools.Loops.create(
          %{
            "path" => "/loops/sh.elf",
            "every_minutes" => 10,
            "target_widget_id" => w1["id"]
          },
          router_replace_ctx
        )
      )

    l_w1_new = replaced_loop["loop_id"]
    assert l_w1_new != l_shared
    assert {:ok, %{"loop_id" => ^l_w1_new}} = HomeWidgets.get(ws, w1["id"])

    # Ownership of l_shared transferred from W1 to W2, so activating l_shared never steals W1 or ends l_w1_new!
    assert {:ok, %{"status" => "pending", "config" => %{"owned_by_widget_id" => owned_after}}} =
             SalixStore.Loops.get(l_shared)

    assert owned_after == w2["id"]

    worker_ctx_shared = %{
      agent_id: agent_id,
      session_id: session_id,
      group_id: ws,
      tenant_id: tenant_id,
      role: "worker",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      conversation_id: task_shared,
      task_conversation_id: task_shared
    }

    activated_shared =
      Jason.decode!(
        SalixAgent.Tools.Loops.create(%{"path" => "/loops/sh.elf"}, worker_ctx_shared)
      )

    assert activated_shared["loop_id"] == l_shared
    assert activated_shared["status"] == "active"
    assert {:ok, %{"loop_id" => ^l_w1_new}} = HomeWidgets.get(ws, w1["id"])
    assert {:ok, %{"status" => "active"}} = SalixStore.Loops.get(l_w1_new)
    assert {:ok, %{"loop_id" => ^l_shared}} = HomeWidgets.get(ws, w2["id"])

    # 1b. Active Task B Loop on W_guard: 1-shot Task A Worker authorized on W_guard CANNOT replace Task B's Loop via loop.create
    {:ok, w_guard} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Active Task B Card"
      })

    task_b = unique_id("cnv1_sh_tb")

    {:ok, %{"loop_id" => l_task_b}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => task_b,
        "trigger" => %{"every_minutes" => 15},
        "target_widget_id" => w_guard["id"]
      })

    worker_ctx_b = %{
      agent_id: agent_id,
      session_id: SalixStore.Ids.new_session_id(),
      group_id: ws,
      tenant_id: tenant_id,
      role: "worker",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      conversation_id: task_b,
      task_conversation_id: task_b
    }

    assert %{"loop_id" => ^l_task_b, "status" => "active"} =
             Jason.decode!(
               SalixAgent.Tools.Loops.create(%{"path" => "/loops/sh.elf"}, worker_ctx_b)
             )

    # 1-shot Task A Worker has sealed target_widget_id on W_guard, tries to call loop.create(target_widget_id: W_guard)
    task_a_oneshot = unique_id("cnv1_sh_ta")

    worker_ctx_a = %{
      agent_id: agent_id,
      session_id: SalixStore.Ids.new_session_id(),
      group_id: ws,
      tenant_id: tenant_id,
      role: "worker",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      conversation_id: task_a_oneshot,
      task_conversation_id: task_a_oneshot,
      trusted_origins: [
        %{
          "provider" => "internal",
          "conversation_kind" => "agent_task",
          "conversation_id" => task_a_oneshot,
          "target_widget_id" => w_guard["id"]
        }
      ]
    }

    assert_raise RuntimeError, ~r/forbidden/, fn ->
      SalixAgent.Tools.Loops.create(
        %{
          "path" => "/loops/sh.elf",
          "every_minutes" => 10,
          "target_widget_id" => w_guard["id"]
        },
        worker_ctx_a
      )
    end

    assert {:ok, %{"status" => "active"}} = SalixStore.Loops.get(l_task_b)
    assert {:ok, %{"loop_id" => ^l_task_b}} = HomeWidgets.get(ws, w_guard["id"])

    # 1c. Manually paused Loop (paused_by: "user") is protected from auto-replacement
    assert {:ok, _} =
             SalixAgent.Loops.pause(
               %{agent_id: agent_id, session_id: worker_ctx_b.session_id, task: task_b},
               l_task_b,
               "user"
             )

    task_replace_paused = unique_id("cnv1_sh_rp")

    assert {:error, :already_bound} =
             SalixAgent.Loops.request_task_loop(%{
               "tenant_id" => tenant_id,
               "group_id" => ws,
               "agent_id" => agent_id,
               "task_conversation_id" => task_replace_paused,
               "trigger" => %{"every_minutes" => 10},
               "target_widget_id" => w_guard["id"]
             })

    assert {:ok, %{"status" => "paused", "paused_by" => "user"}} = SalixStore.Loops.get(l_task_b)

    # 2. Restarting an ended shared Loop migrates ALL active referencing widgets (W3 and W4) to the new Loop ID
    {:ok, w3} =
      HomeWidgets.create(ws, %{"space_id" => sp["id"], "kind" => "custom_ui", "title" => "W3"})

    task_mig = unique_id("cnv1_sh_mig")

    {:ok, %{"loop_id" => l_mig_old}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => task_mig,
        "trigger" => %{"every_minutes" => 15},
        "target_widget_id" => w3["id"]
      })

    {:ok, w4} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "title" => "W4",
        "loop_id" => l_mig_old
      })

    assert w3["id"] != w4["id"]

    assert {:ok, _} = SalixAgent.Loops.end_loop(l_mig_old, "max_runs")

    assert {:ok, %{"loop_id" => l_mig_new}} =
             SalixAgent.Loops.request_task_loop(%{
               "tenant_id" => tenant_id,
               "group_id" => ws,
               "agent_id" => agent_id,
               "task_conversation_id" => task_mig,
               "trigger" => %{"every_minutes" => 30}
             })

    assert l_mig_new != l_mig_old
    assert {:ok, %{"loop_id" => ^l_mig_new}} = HomeWidgets.get(ws, w3["id"])
    assert {:ok, %{"loop_id" => ^l_mig_new}} = HomeWidgets.get(ws, w4["id"])

    # 3. widget_archived paused pending Loop rejects BOTH Worker loop.create AND Loops.resume; Undo unblocks
    {:ok, w_pa} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Pending Archive Card"
      })

    task_pa = unique_id("cnv1_sh_pa")

    {:ok, %{"loop_id" => l_pa}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => task_pa,
        "trigger" => %{"every_minutes" => 15},
        "target_widget_id" => w_pa["id"]
      })

    assert {:ok, %{"paused_loop_id" => ^l_pa}} = HomeWidgets.delete_with_meta(ws, w_pa["id"])

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             SalixStore.Loops.get(l_pa)

    worker_ctx_pa = %{
      agent_id: agent_id,
      session_id: session_id,
      group_id: ws,
      tenant_id: tenant_id,
      role: "worker",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      conversation_id: task_pa,
      task_conversation_id: task_pa,
      trusted_origins: [
        %{
          "provider" => "internal",
          "conversation_kind" => "agent_task",
          "conversation_id" => task_pa,
          "target_widget_id" => w_pa["id"]
        }
      ]
    }

    assert_raise RuntimeError, ~r/target widget is archived/, fn ->
      SalixAgent.Tools.Loops.create(%{"path" => "/loops/sh.elf"}, worker_ctx_pa)
    end

    assert {:error, :widget_archived} =
             SalixAgent.Loops.resume(
               %{agent_id: agent_id, session_id: session_id, task: task_pa},
               l_pa
             )

    # loop.pause and pause_until_device MUST NOT overwrite paused_by: "widget_archived"
    assert_raise RuntimeError, ~r/widget was archived/, fn ->
      SalixAgent.Tools.Loops.pause(%{"loop_id" => l_pa}, worker_ctx_pa)
    end

    assert {:error, :widget_archived} =
             SalixAgent.Loops.pause_until_device(
               %{agent_id: agent_id, session_id: session_id, task: task_pa},
               l_pa,
               "dev1_test"
             )

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             SalixStore.Loops.get(l_pa)

    # Undo restores the widget and reactivates the Loop so Worker loop.create succeeds
    assert {:ok, _restored} =
             HomeWidgets.create(ws, %{
               "id" => w_pa["id"],
               "space_id" => sp["id"],
               "kind" => "custom_ui",
               "title" => "Pending Archive Card",
               "loop_id" => l_pa
             })

    activated =
      Jason.decode!(SalixAgent.Tools.Loops.create(%{"path" => "/loops/sh.elf"}, worker_ctx_pa))

    assert activated["loop_id"] == l_pa
    assert activated["status"] == "active"

    # Re-archive and verify reaper still reaps expired widget_archived Loop once grace window elapses
    assert {:ok, %{"paused_loop_id" => ^l_pa}} = HomeWidgets.delete_with_meta(ws, w_pa["id"])
    past_ms = SystemsClock.system_time(:millisecond) - 700_000

    SalixStore.Repo.query!(
      "UPDATE agent_loops SET config = jsonb_set(config, '{paused_at}', to_jsonb($1::bigint)) WHERE id = $2",
      [past_ms, l_pa]
    )

    assert :ok = SalixAgent.Loops.reap_widget_archived_sources()

    assert {:ok, %{"status" => "ended", "ended_reason" => "widget_archived"}} =
             SalixStore.Loops.get(l_pa)
  end

  test "shared delete/rebind transfers owner, live binding supersedes stale trusted_origin, sealed worker fails closed, and max_runs final refresh succeeds while cancelled fails" do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    ws = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(ws, %{"name" => "R3F"})
    {:ok, [sp]} = HomeSpaces.list(ws)

    agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, ws, %{
        "name" => "R3FWorker",
        "role" => "worker"
      })

    agent_id = agent["agent_id"]
    session_id = SalixStore.Ids.new_session_id()

    {:ok, ev_r3f} =
      SalixAgent.AgentWorkspace.prepare_write(
        agent_id,
        "/loops/r3f.elf",
        <<0x7F, ?E, ?L, ?F, 1, 1>>
      )

    {:ok, _} =
      SalixAgent.AgentWorkspace.seed_operation(
        agent_id,
        "hwl-r3f:#{SystemsRuntime.Proc.unique_integer([:positive])}",
        %{},
        [ev_r3f]
      )

    # 1. Shared Loop: deleting or rebinding primary widget transfers owned_by_widget_id to remaining sharer,
    #    and Worker loop.create still activates cleanly against the remaining sharer.
    {:ok, w_primary} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Primary"
      })

    {:ok, w_secondary} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Secondary"
      })

    task_shared = unique_id("cnv1_r3f_sh")

    {:ok, %{"loop_id" => shared_lid}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => task_shared,
        "trigger" => %{"every_minutes" => 15},
        "target_widget_id" => w_primary["id"]
      })

    {:ok, _} = HomeWidgets.update(ws, w_secondary["id"], %{"loop_id" => shared_lid})

    assert {:ok, %{"shared_loop_still_active" => true}} =
             HomeWidgets.delete_with_meta(ws, w_primary["id"])

    {:ok, transferred_loop} = SalixStore.Loops.get(shared_lid)
    assert transferred_loop["config"]["owned_by_widget_id"] == w_secondary["id"]

    worker_shared_ctx = %{
      agent_id: agent_id,
      session_id: session_id,
      group_id: ws,
      tenant_id: tenant_id,
      role: "worker",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      conversation_id: task_shared,
      task_conversation_id: task_shared
    }

    activated_shared =
      Jason.decode!(
        SalixAgent.Tools.Loops.create(%{"path" => "/loops/r3f.elf"}, worker_shared_ctx)
      )

    assert activated_shared["loop_id"] == shared_lid
    assert activated_shared["status"] == "active"

    # Shared Schedule: rebinding primary widget via HomeWidgets.update transfers owned_by_widget_id to sharer
    {:ok, ws_primary} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Sched Primary"
      })

    {:ok, ws_sharer} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Sched Sharer"
      })

    shared_sched = create_owned_schedule!(ws, ws_primary["id"])
    {:ok, _} = HomeWidgets.update(ws, ws_primary["id"], %{"schedule_id" => shared_sched["id"]})
    {:ok, _} = HomeWidgets.update(ws, ws_sharer["id"], %{"schedule_id" => shared_sched["id"]})
    {:ok, _} = HomeWidgets.update(ws, ws_primary["id"], %{"schedule_id" => nil})

    {:ok, transferred_sched} = Schedules.get(shared_sched["id"])
    assert transferred_sched["owned_by_widget_id"] == ws_sharer["id"]

    # 2. Card rebound to Task B's live Loop rejects old Loop Task Worker holding stale trusted_origin["target_widget_id"]
    stale_loop_task = unique_id("cnv1_r3f_stale_loop")

    {:ok, %{"loop_id" => stale_old_lid}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => stale_loop_task,
        "trigger" => %{"every_minutes" => 15}
      })

    assert {:ok, _} = SalixAgent.Loops.end_loop(stale_old_lid, "max_runs")

    stale_loop_worker_ctx =
      Map.merge(worker_shared_ctx, %{
        conversation_id: stale_loop_task,
        task_conversation_id: stale_loop_task,
        session_id: SalixStore.Ids.new_session_id(),
        trusted_origins: [
          %{
            "provider" => "internal",
            "conversation_kind" => "agent_task",
            "conversation_id" => stale_loop_task,
            "target_widget_id" => w_secondary["id"]
          }
        ]
      })

    assert %{"error" => "forbidden"} =
             Jason.decode!(
               WidgetTool.widget_update(
                 %{"widget_id" => w_secondary["id"], "title" => "Stale Hijack"},
                 stale_loop_worker_ctx
               )
             )

    assert %{"error" => "forbidden"} =
             Jason.decode!(
               WidgetTool.widget_pin(
                 %{"widget_id" => w_secondary["id"], "title" => "Stale Pin Hijack"},
                 stale_loop_worker_ctx
               )
             )

    # 3. Worker with sealed target_widget_id failing/conflicting fails closed on loop.create (never creates independent Loop)
    stale_task = unique_id("cnv1_r3f_stale")

    stale_worker_ctx =
      Map.merge(worker_shared_ctx, %{
        conversation_id: stale_task,
        task_conversation_id: stale_task,
        session_id: SalixStore.Ids.new_session_id(),
        trusted_origins: [
          %{
            "provider" => "internal",
            "conversation_kind" => "agent_task",
            "conversation_id" => stale_task,
            "target_widget_id" => w_secondary["id"]
          }
        ]
      })

    assert_raise RuntimeError, ~r/already bound/, fn ->
      SalixAgent.Tools.Loops.create(
        %{"path" => "/loops/r3f.elf", "every_minutes" => 15},
        stale_worker_ctx
      )
    end

    assert {:ok, []} = SalixStore.Loops.list_by_tasks(ws, [stale_task])

    archived_sealed_ctx =
      put_in(
        stale_worker_ctx,
        [:trusted_origins],
        [
          %{
            "provider" => "internal",
            "conversation_kind" => "agent_task",
            "conversation_id" => stale_task,
            "target_widget_id" => w_primary["id"]
          }
        ]
      )

    assert_raise RuntimeError, ~r/archived/, fn ->
      SalixAgent.Tools.Loops.create(
        %{"path" => "/loops/r3f.elf", "every_minutes" => 15},
        archived_sealed_ctx
      )
    end

    assert {:ok, []} = SalixStore.Loops.list_by_tasks(ws, [stale_task])

    # 4. max_runs: 2 two-run test: delayed 1st-run source is rejected after 2nd run ends the Loop,
    #    exact final 2nd-run source refreshes cleanly, whereas end_loop("cancelled") blocks refresh.
    {:ok, w_maxruns} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "MaxRuns Card"
      })

    task_mr = unique_id("cnv1_r3f_mr")

    {:ok, %{"loop_id" => mr_lid}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => task_mr,
        "trigger" => %{"every_minutes" => 15},
        "max_runs" => 2,
        "target_widget_id" => w_maxruns["id"]
      })

    mr_worker_ctx = %{
      worker_shared_ctx
      | conversation_id: task_mr,
        task_conversation_id: task_mr,
        session_id: SalixStore.Ids.new_session_id()
    }

    _ = Jason.decode!(SalixAgent.Tools.Loops.create(%{"path" => "/loops/r3f.elf"}, mr_worker_ctx))
    {:ok, mr_active} = SalixStore.Loops.get(mr_lid)
    mr_inc = mr_active["incarnation"]

    src_run_1 = "loop:#{mr_lid}:tick1"
    src_run_2 = "loop:#{mr_lid}:tick2"

    # Run 1 keeps Loop active; Run 2 hits max_runs: 2 -> status: "ended", ended_reason: "max_runs"
    assert :ok = SalixAgent.Loops.record_run(mr_lid, mr_inc, src_run_1)
    assert :ok = SalixAgent.Loops.record_run(mr_lid, mr_inc, src_run_2)
    {:ok, mr_ended} = SalixStore.Loops.get(mr_lid)
    assert mr_ended["status"] == "ended"
    assert mr_ended["ended_reason"] == "max_runs"
    assert mr_ended["last_run_source"] == src_run_2

    # Delayed Run 1 wake MUST NOT overwrite card after Run 2 ended the Loop
    mr_delayed_run1_ctx =
      mr_worker_ctx
      |> Map.put(:trusted_origins, [
        %{
          "provider" => "loop",
          "loop_id" => mr_lid,
          "loop_incarnation" => mr_inc,
          "source_message_id" => src_run_1,
          "conversation_kind" => "agent_task",
          "conversation_id" => task_mr
        }
      ])

    {_delayed_json, _} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "summary" => "Delayed run 1 summary",
          "view" => %{
            "type" => "surface",
            "title" => "Delayed Run 1 Stale Refresh",
            "children" => [%{"type" => "text", "text" => "Should NOT land"}]
          }
        },
        mr_delayed_run1_ctx
      )

    {:ok, after_delayed_w} = HomeWidgets.get(ws, w_maxruns["id"])
    assert is_nil(get_in(after_delayed_w, ["ui_payload", "view", "title"]))

    # Final Run 2 wake batched with a human acting origin SUCCEEDS (human source_message_id never pollutes Loop sources)
    mr_human_batched_ctx =
      mr_worker_ctx
      |> Map.put(
        :acting,
        {:person, %{"provider" => "internal", "source_actor_type" => "person"}, "msg_human_batch"}
      )
      |> Map.put(:trusted_origins, [
        %{
          "provider" => "internal",
          "source_actor_type" => "person",
          "source_message_id" => "msg_human_batch"
        },
        %{
          "provider" => "loop",
          "loop_id" => mr_lid,
          "loop_incarnation" => mr_inc,
          "source_message_id" => src_run_2,
          "conversation_kind" => "agent_task",
          "conversation_id" => task_mr
        }
      ])

    {mr_human_json, _} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "summary" => "Final max_runs batched with human",
          "view" => %{
            "type" => "surface",
            "title" => "Final MaxRuns Human Batch",
            "children" => [%{"type" => "text", "text" => "Done with human"}]
          }
        },
        mr_human_batched_ctx
      )

    assert %{"ui_ref" => _} = Jason.decode!(mr_human_json)
    {:ok, refreshed_human_w} = HomeWidgets.get(ws, w_maxruns["id"])

    assert get_in(refreshed_human_w, ["ui_payload", "view", "title"]) ==
             "Final MaxRuns Human Batch"

    # Penultimate Run 1 + Final Run 2 batched together (same incarnation, two source_message_ids) SUCCEEDS
    mr_dual_wake_ctx =
      mr_worker_ctx
      |> Map.put(:trusted_origins, [
        %{
          "provider" => "loop",
          "loop_id" => mr_lid,
          "loop_incarnation" => mr_inc,
          "source_message_id" => src_run_1,
          "conversation_kind" => "agent_task",
          "conversation_id" => task_mr
        },
        %{
          "provider" => "loop",
          "loop_id" => mr_lid,
          "loop_incarnation" => mr_inc,
          "source_message_id" => src_run_2,
          "conversation_kind" => "agent_task",
          "conversation_id" => task_mr
        }
      ])

    {mr_json, _} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "summary" => "Final max_runs summary",
          "view" => %{
            "type" => "surface",
            "title" => "Final MaxRuns Refresh",
            "children" => [%{"type" => "text", "text" => "Done"}]
          }
        },
        mr_dual_wake_ctx
      )

    assert %{"ui_ref" => _} = Jason.decode!(mr_json)

    {:ok, refreshed_mr_w} = HomeWidgets.get(ws, w_maxruns["id"])
    assert get_in(refreshed_mr_w, ["ui_payload", "view", "title"]) == "Final MaxRuns Refresh"

    # Cancelled Loop rejects stale refresh
    {:ok, w_cancel} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Cancel Card"
      })

    task_cancel = unique_id("cnv1_r3f_can")

    {:ok, %{"loop_id" => can_lid}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => task_cancel,
        "trigger" => %{"every_minutes" => 15},
        "target_widget_id" => w_cancel["id"]
      })

    can_worker_ctx = %{
      worker_shared_ctx
      | conversation_id: task_cancel,
        task_conversation_id: task_cancel,
        session_id: SalixStore.Ids.new_session_id()
    }

    _ =
      Jason.decode!(SalixAgent.Tools.Loops.create(%{"path" => "/loops/r3f.elf"}, can_worker_ctx))

    {:ok, can_active} = SalixStore.Loops.get(can_lid)
    can_inc = can_active["incarnation"] || 1
    assert {:ok, _} = SalixAgent.Loops.end_loop(can_lid, "cancelled")

    can_wake_ctx =
      Map.put(can_worker_ctx, :trusted_origins, [
        %{
          "provider" => "loop",
          "loop_id" => can_lid,
          "loop_incarnation" => can_inc,
          "conversation_kind" => "agent_task",
          "conversation_id" => task_cancel
        }
      ])

    {can_json, _} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "summary" => "Cancelled refresh summary",
          "view" => %{
            "type" => "surface",
            "title" => "Cancelled Stale Refresh",
            "children" => [%{"type" => "text", "text" => "Should NOT land"}]
          }
        },
        can_wake_ctx
      )

    assert %{"ui_ref" => _} = Jason.decode!(can_json)

    {:ok, untouched_cancel_w} = HomeWidgets.get(ws, w_cancel["id"])
    assert is_nil(get_in(untouched_cancel_w, ["ui_payload", "view", "title"]))
  end

  defmodule OwnershipTransferRaceLoopsStore do
    @moduledoc false
    def list_by_tasks(group_id, tasks) do
      res = SalixStore.Loops.list_by_tasks(group_id, tasks)

      case SystemsRuntime.PersistentTerm.get({__MODULE__, :hook}, nil) do
        fun when is_function(fun, 0) ->
          SystemsRuntime.PersistentTerm.erase({__MODULE__, :hook})
          fun.()

        _ ->
          :ok
      end

      res
    end

    def get(id), do: SalixStore.Loops.get(id)
    def update(id, fun), do: SalixStore.Loops.update(id, fun)
    def put_task_request(rec, opts), do: SalixStore.Loops.put_task_request(rec, opts)
  end

  test "one-shot delegated worker can edit content of live-bound widget while old Loop task and source mutations remain forbidden; Loops.create fences concurrent ownership transfer" do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    ws = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(ws, %{"name" => "R5"})
    {:ok, [sp]} = HomeSpaces.list(ws)

    agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, ws, %{
        "name" => "R5Worker",
        "role" => "worker"
      })

    agent_id = agent["agent_id"]

    {:ok, w_live} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Live Monitored Card"
      })

    # Bind live Loop owned by Task A
    task_a = unique_id("cnv1_r5_ta")

    {:ok, %{"loop_id" => lid_a}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => task_a,
        "trigger" => %{"every_minutes" => 15},
        "target_widget_id" => w_live["id"]
      })

    # Part 1: One-shot delegated Worker WITH sealed home_widget_write_mode: "content_only"
    # can perform content-only update/pin/ui.create(pin), but CANNOT mutate layout/lifecycle/source fields or create Loop.
    task_oneshot = unique_id("cnv1_r5_oneshot")

    oneshot_ctx = %{
      agent_id: agent_id,
      tenant_id: tenant_id,
      group_id: ws,
      role: "worker",
      conversation_id: task_oneshot,
      task_conversation_id: task_oneshot,
      session_id: SalixStore.Ids.new_session_id(),
      home_spaces_enabled: true,
      collaboration_policy: :ordinary,
      guest_policy: :ordinary,
      trusted_origins: [
        %{
          "provider" => "internal",
          "conversation_kind" => "agent_task",
          "conversation_id" => task_oneshot,
          "target_widget_id" => w_live["id"],
          "home_widget_write_mode" => "content_only"
        }
      ]
    }

    assert %{"widget" => %{"title" => "Restyled by One-Shot Worker"}} =
             Jason.decode!(
               WidgetTool.widget_update(
                 %{"widget_id" => w_live["id"], "title" => "Restyled by One-Shot Worker"},
                 oneshot_ctx
               )
             )

    {ui_json, _} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "summary" => "Restyled UI",
          "view" => %{
            "type" => "surface",
            "title" => "Restyled Surface",
            "children" => [%{"type" => "text", "text" => "Polished"}]
          },
          "pin" => %{"widget_id" => w_live["id"], "title" => "Restyled Pin"}
        },
        oneshot_ctx
      )

    assert %{"pinned" => true} = Jason.decode!(ui_json)

    # Layout, lifecycle, and source-mutating calls by one-shot content_only Worker MUST remain forbidden
    {:ok, sp_other} = HomeSpaces.create(ws, %{"name" => "Forbidden Target Space"})

    for forbidden_patch <- [
          %{"loop_id" => nil},
          %{"schedule_id" => nil},
          %{"space_id" => sp_other["id"]},
          %{"sort_order" => 5},
          %{"col" => 1},
          %{"size" => "large"},
          %{"phase" => "working"}
        ] do
      assert %{"error" => "forbidden"} =
               Jason.decode!(
                 WidgetTool.widget_update(
                   Map.put(forbidden_patch, "widget_id", w_live["id"]),
                   oneshot_ctx
                 )
               )
    end

    assert {:ok, %{"loop_id" => ^lid_a}} = HomeWidgets.get(ws, w_live["id"])

    # Old Loop Task (no home_widget_write_mode sealed) carrying stale target_widget_id is STILL forbidden
    # even if its own Loop row is hard-deleted (list_by_tasks == [])!
    task_old_loop = unique_id("cnv1_r5_oldloop")

    {:ok, %{"loop_id" => old_lid}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => task_old_loop,
        "trigger" => %{"every_minutes" => 15}
      })

    assert :ok = SalixStore.Loops.delete_agent_owned(old_lid, agent_id)
    assert {:ok, []} = SalixStore.Loops.list_by_tasks(ws, [task_old_loop])

    old_loop_worker_ctx = %{
      oneshot_ctx
      | conversation_id: task_old_loop,
        task_conversation_id: task_old_loop,
        session_id: SalixStore.Ids.new_session_id(),
        trusted_origins: [
          %{
            "provider" => "internal",
            "conversation_kind" => "agent_task",
            "conversation_id" => task_old_loop,
            "target_widget_id" => w_live["id"]
          }
        ]
    }

    assert %{"error" => "forbidden"} =
             Jason.decode!(
               WidgetTool.widget_update(
                 %{"widget_id" => w_live["id"], "title" => "Old Loop Hijack"},
                 old_loop_worker_ctx
               )
             )

    # Part 2: Loops.create lock-in expected_owner_widget_id fences concurrent W1 -> W2 ownership transfer
    {:ok, w1} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Race Owner W1"
      })

    {:ok, w2} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Race Sharer W2"
      })

    task_race = unique_id("cnv1_r5_race")

    {:ok, %{"loop_id" => race_lid}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => task_race,
        "trigger" => %{"every_minutes" => 15},
        "target_widget_id" => w1["id"]
      })

    {:ok, _} = HomeWidgets.update(ws, w2["id"], %{"loop_id" => race_lid})

    prev_store = SystemsRuntime.get_env(:salix_agent, :loops_store_mod)
    prev_elf_builder = SystemsRuntime.get_env(:salix_agent, :loops_elf_builder)
    prev_reconciler = SystemsRuntime.get_env(:salix_agent, :loops_reconciler)

    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase({OwnershipTransferRaceLoopsStore, :hook})

      if is_nil(prev_store),
        do: SystemsRuntime.delete_env(:salix_agent, :loops_store_mod),
        else: SystemsRuntime.put_env(:salix_agent, :loops_store_mod, prev_store)

      if is_nil(prev_elf_builder),
        do: SystemsRuntime.delete_env(:salix_agent, :loops_elf_builder),
        else: SystemsRuntime.put_env(:salix_agent, :loops_elf_builder, prev_elf_builder)

      if is_nil(prev_reconciler),
        do: SystemsRuntime.delete_env(:salix_agent, :loops_reconciler),
        else: SystemsRuntime.put_env(:salix_agent, :loops_reconciler, prev_reconciler)
    end)

    {:ok, ev_r5} =
      SalixAgent.AgentWorkspace.prepare_write(
        agent_id,
        "/loops/r5_race.elf",
        <<0x7F, ?E, ?L, ?F, 1, 1>>
      )

    {:ok, _} =
      SalixAgent.AgentWorkspace.seed_operation(
        agent_id,
        "hwl-r5:#{SystemsRuntime.Proc.unique_integer([:positive])}",
        %{},
        [ev_r5]
      )

    # Hook simulates concurrent transfer of ownership W1 -> W2 (leaving W1 active & unbound)
    # right between pre-read in Loops.create and lock acquisition in bind_or_restart_loop.
    SystemsRuntime.PersistentTerm.put({OwnershipTransferRaceLoopsStore, :hook}, fn ->
      {:ok, _} = HomeWidgets.update(ws, w1["id"], %{"loop_id" => nil})
    end)

    SystemsRuntime.put_env(:salix_agent, :loops_store_mod, OwnershipTransferRaceLoopsStore)

    race_worker_ctx = %{
      oneshot_ctx
      | conversation_id: task_race,
        task_conversation_id: task_race,
        session_id: SalixStore.Ids.new_session_id(),
        trusted_origins: []
    }

    assert_raise RuntimeError, ~r/ownership changed concurrently/, fn ->
      SalixAgent.Tools.Loops.create(%{"path" => "/loops/r5_race.elf"}, race_worker_ctx)
    end

    # W1 stayed unbound and Loop ownership stayed on W2 (never overwritten back to W1!)
    assert {:ok, %{"loop_id" => nil}} = HomeWidgets.get(ws, w1["id"])
    assert {:ok, %{"loop_id" => ^race_lid}} = HomeWidgets.get(ws, w2["id"])

    assert {:ok, %{"config" => %{"owned_by_widget_id" => w2_owner}}} =
             SalixStore.Loops.get(race_lid)

    assert w2_owner == w2["id"]
  end

  test "content_only worker stays restricted on empty and ended-loop widgets, blocks loop/schedule binding, and preserves provenance on pin/ui.create(pin)" do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    ws = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(ws, %{"name" => "R7"})
    {:ok, [sp]} = HomeSpaces.list(ws)
    {:ok, sp_other} = HomeSpaces.create(ws, %{"name" => "R7 Other Space"})

    agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, ws, %{
        "name" => "R7Worker",
        "role" => "worker"
      })

    agent_id = agent["agent_id"]

    {:ok, ev_r7} =
      SalixAgent.AgentWorkspace.prepare_write(
        agent_id,
        "/loops/r7_content_only.elf",
        <<0x7F, ?E, ?L, ?F, 1, 1>>
      )

    {:ok, _} =
      SalixAgent.AgentWorkspace.seed_operation(
        agent_id,
        "hwl-r7:#{SystemsRuntime.Proc.unique_integer([:positive])}",
        %{},
        [ev_r7]
      )

    # 1. Empty widget (no live source) and ended-loop widget: content_only worker can edit content,
    #    but MUST be forbidden from layout/phase mutations, schedule.create, and loop.create (omitted or explicit target).
    {:ok, w_empty} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Empty Card"
      })

    {:ok, w_ended} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Ended Loop Card"
      })

    ended_loop_task = unique_id("cnv1_r7_ended")

    {:ok, %{"loop_id" => ended_lid}} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant_id,
        "group_id" => ws,
        "agent_id" => agent_id,
        "task_conversation_id" => ended_loop_task,
        "trigger" => %{"every_minutes" => 15},
        "target_widget_id" => w_ended["id"]
      })

    assert {:ok, _} = SalixAgent.Loops.end_loop(ended_lid, "max_runs")

    for target_widget <- [w_empty, w_ended] do
      task_co = unique_id("cnv1_r7_co")

      co_ctx = %{
        agent_id: agent_id,
        tenant_id: tenant_id,
        group_id: ws,
        role: "worker",
        conversation_id: task_co,
        task_conversation_id: task_co,
        session_id: SalixStore.Ids.new_session_id(),
        home_spaces_enabled: true,
        collaboration_policy: :ordinary,
        guest_policy: :ordinary,
        trusted_origins: [
          %{
            "provider" => "internal",
            "conversation_kind" => "agent_task",
            "conversation_id" => task_co,
            "target_widget_id" => target_widget["id"],
            "home_widget_write_mode" => "content_only"
          }
        ]
      }

      # Pure content edit succeeds
      assert %{"widget" => %{"title" => "Content Updated"}} =
               Jason.decode!(
                 WidgetTool.widget_update(
                   %{"widget_id" => target_widget["id"], "title" => "Content Updated"},
                   co_ctx
                 )
               )

      # Phase / space_id / size mutations forbidden
      for forbidden_patch <- [
            %{"phase" => "working"},
            %{"space_id" => sp_other["id"]},
            %{"size" => "large"}
          ] do
        assert %{"error" => "forbidden"} =
                 Jason.decode!(
                   WidgetTool.widget_update(
                     Map.put(forbidden_patch, "widget_id", target_widget["id"]),
                     co_ctx
                   )
                 )
      end

      # schedule.create with target_widget_id forbidden
      assert_raise RuntimeError, ~r/forbidden/, fn ->
        SalixAgent.Tools.Schedules.create_schedule(
          %{
            "prompt" => "try bind schedule from content_only",
            "interval_minutes" => 15,
            "target_widget_id" => target_widget["id"]
          },
          co_ctx
        )
      end

      # loop.create with omitted target_widget_id AND explicit target_widget_id both forbidden (no independent Loop created!)
      assert_raise RuntimeError, ~r/forbidden/, fn ->
        SalixAgent.Tools.Loops.create(
          %{"path" => "/loops/r7_content_only.elf", "every_minutes" => 15},
          co_ctx
        )
      end

      assert_raise RuntimeError, ~r/forbidden/, fn ->
        SalixAgent.Tools.Loops.create(
          %{
            "path" => "/loops/r7_content_only.elf",
            "every_minutes" => 15,
            "target_widget_id" => target_widget["id"]
          },
          co_ctx
        )
      end

      assert {:ok, []} = SalixStore.Loops.list_by_tasks(ws, [task_co])
    end

    # 2. Schedule-only widget with original source_conversation_id & source_message_id:
    #    one-shot content_only Task B carrying real acting updates content via BOTH home.widget.pin and ui.create(pin),
    #    and preserves source_conversation_id, source_message_id, schedule_id, and phase.
    orig_conv_id = unique_id("cnv1_r7_orig_router")
    orig_msg_id = "msg_r7_orig_1"

    {:ok, w_sched} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "Original Schedule Card",
        "source_conversation_id" => orig_conv_id,
        "source_message_id" => orig_msg_id
      })

    sched = create_owned_schedule!(ws, w_sched["id"])
    {:ok, _} = HomeWidgets.update(ws, w_sched["id"], %{"schedule_id" => sched["id"]})
    sched_id = sched["id"]

    task_b = unique_id("cnv1_r7_oneshot_b")
    msg_b = "msg_r7_oneshot_b_1"

    origin_b = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "conversation_id" => task_b,
      "target_widget_id" => w_sched["id"],
      "home_widget_write_mode" => "content_only"
    }

    ctx_b = %{
      agent_id: agent_id,
      tenant_id: tenant_id,
      group_id: ws,
      role: "worker",
      conversation_id: task_b,
      task_conversation_id: task_b,
      session_id: SalixStore.Ids.new_session_id(),
      home_spaces_enabled: true,
      collaboration_policy: :ordinary,
      guest_policy: :ordinary,
      acting: {:person, origin_b, msg_b},
      trusted_origins: [origin_b]
    }

    # 2a. Update via home.widget.pin (after registering a valid ui_ref)
    pin_ui_ref = "88888888-8888-4888-8888-888888888887"

    :ok =
      HomeWidgets.register_ui_view(ws, pin_ui_ref, %{
        "view" => %{
          "type" => "surface",
          "title" => "Pinned Via WidgetTool",
          "children" => [%{"type" => "text", "text" => "v2"}]
        }
      })

    pin_res =
      Jason.decode!(
        WidgetTool.widget_pin(
          %{
            "widget_id" => w_sched["id"],
            "title" => "Pinned Via WidgetTool",
            "ui_ref" => pin_ui_ref
          },
          ctx_b
        )
      )

    assert %{"widget" => pinned_w} = pin_res
    assert pinned_w["title"] == "Pinned Via WidgetTool"
    assert pinned_w["ui_ref"] == pin_ui_ref
    assert pinned_w["source_conversation_id"] == orig_conv_id
    assert pinned_w["source_message_id"] == orig_msg_id
    assert pinned_w["schedule_id"] == sched_id
    assert pinned_w["phase"] == "pinned"

    assert {:ok,
            %{
              "title" => "Pinned Via WidgetTool",
              "ui_ref" => ^pin_ui_ref,
              "source_conversation_id" => ^orig_conv_id,
              "source_message_id" => ^orig_msg_id,
              "schedule_id" => ^sched_id,
              "phase" => "pinned"
            }} = HomeWidgets.get(ws, w_sched["id"])

    # 2b. Update via ui.create(pin: ...)
    {dui_json, _} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "summary" => "Pinned Via DynamicUI",
          "view" => %{
            "type" => "surface",
            "title" => "Pinned Via DynamicUI",
            "children" => [%{"type" => "text", "text" => "v3"}]
          },
          "pin" => %{"widget_id" => w_sched["id"], "title" => "Pinned Via DynamicUI"}
        },
        ctx_b
      )

    dui_res = Jason.decode!(dui_json)
    assert dui_res["pinned"] == true
    dui_ui_ref = dui_res["ui_ref"]
    assert is_binary(dui_ui_ref) and dui_ui_ref != pin_ui_ref
    assert dui_res["widget"]["title"] == "Pinned Via DynamicUI"
    assert dui_res["widget"]["source_conversation_id"] == orig_conv_id
    assert dui_res["widget"]["source_message_id"] == orig_msg_id
    assert dui_res["widget"]["schedule_id"] == sched_id
    assert dui_res["widget"]["phase"] == "pinned"

    assert {:ok,
            %{
              "title" => "Pinned Via DynamicUI",
              "ui_ref" => ^dui_ui_ref,
              "source_conversation_id" => ^orig_conv_id,
              "source_message_id" => ^orig_msg_id,
              "schedule_id" => ^sched_id,
              "phase" => "pinned"
            }} = HomeWidgets.get(ws, w_sched["id"])

    # 3. Two independent phase: "working" cards updated by content_only Worker via home.widget.pin and ui.create(pin):
    #    both update ui_ref while preserving phase: "working" and original source_conversation_id/source_message_id.
    w_working_conv_1 = unique_id("cnv1_r8_wk1")
    w_working_msg_1 = "msg_r8_wk1"

    {:ok, w_working_pin} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "phase" => "working",
        "title" => "Working Pin Card",
        "source_conversation_id" => w_working_conv_1,
        "source_message_id" => w_working_msg_1
      })

    w_working_conv_2 = unique_id("cnv1_r8_wk2")
    w_working_msg_2 = "msg_r8_wk2"

    {:ok, w_working_dui} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "phase" => "working",
        "title" => "Working DynamicUI Card",
        "source_conversation_id" => w_working_conv_2,
        "source_message_id" => w_working_msg_2
      })

    wk_pin_ui_ref = "88888888-8888-4888-8888-888888888888"

    :ok =
      HomeWidgets.register_ui_view(ws, wk_pin_ui_ref, %{
        "view" => %{
          "type" => "surface",
          "title" => "Working Card View V2",
          "children" => [%{"type" => "text", "text" => "still working"}]
        }
      })

    task_wk1 = unique_id("cnv1_r8_co_wk1")

    origin_wk1 = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "conversation_id" => task_wk1,
      "target_widget_id" => w_working_pin["id"],
      "home_widget_write_mode" => "content_only"
    }

    ctx_wk1 = %{
      ctx_b
      | conversation_id: task_wk1,
        task_conversation_id: task_wk1,
        session_id: SalixStore.Ids.new_session_id(),
        acting: {:person, origin_wk1, "msg_co_wk1"},
        trusted_origins: [origin_wk1]
    }

    assert %{"widget" => wk1_res} =
             Jason.decode!(
               WidgetTool.widget_pin(
                 %{
                   "widget_id" => w_working_pin["id"],
                   "ui_ref" => wk_pin_ui_ref,
                   "title" => "Working Pin Updated"
                 },
                 ctx_wk1
               )
             )

    assert wk1_res["ui_ref"] == wk_pin_ui_ref
    assert wk1_res["phase"] == "working"
    assert wk1_res["source_conversation_id"] == w_working_conv_1
    assert wk1_res["source_message_id"] == w_working_msg_1

    assert {:ok,
            %{
              "ui_ref" => ^wk_pin_ui_ref,
              "phase" => "working",
              "source_conversation_id" => ^w_working_conv_1,
              "source_message_id" => ^w_working_msg_1
            }} = HomeWidgets.get(ws, w_working_pin["id"])

    task_wk2 = unique_id("cnv1_r8_co_wk2")

    origin_wk2 = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "conversation_id" => task_wk2,
      "target_widget_id" => w_working_dui["id"],
      "home_widget_write_mode" => "content_only"
    }

    ctx_wk2 = %{
      ctx_b
      | conversation_id: task_wk2,
        task_conversation_id: task_wk2,
        session_id: SalixStore.Ids.new_session_id(),
        acting: {:person, origin_wk2, "msg_co_wk2"},
        trusted_origins: [origin_wk2]
    }

    {wk2_json, _} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "summary" => "Working DynamicUI V2",
          "view" => %{
            "type" => "surface",
            "title" => "Working DynamicUI V2",
            "children" => [%{"type" => "text", "text" => "still working dui"}]
          },
          "pin" => %{"widget_id" => w_working_dui["id"], "title" => "Working DynamicUI Updated"}
        },
        ctx_wk2
      )

    wk2_res = Jason.decode!(wk2_json)
    assert wk2_res["pinned"] == true
    wk2_ui_ref = wk2_res["ui_ref"]
    assert is_binary(wk2_ui_ref)
    assert wk2_res["widget"]["phase"] == "working"
    assert wk2_res["widget"]["source_conversation_id"] == w_working_conv_2
    assert wk2_res["widget"]["source_message_id"] == w_working_msg_2

    assert {:ok,
            %{
              "ui_ref" => ^wk2_ui_ref,
              "phase" => "working",
              "source_conversation_id" => ^w_working_conv_2,
              "source_message_id" => ^w_working_msg_2
            }} = HomeWidgets.get(ws, w_working_dui["id"])

    # 4. Title-only home.widget.pin by content_only Worker preserves existing ui_ref, ui_payload, and view_rev
    {:ok, w_before_title_only} = HomeWidgets.get(ws, w_sched["id"])
    orig_view_rev = w_before_title_only["view_rev"]
    orig_ui_payload = w_before_title_only["ui_payload"]
    assert is_map(orig_ui_payload)

    assert %{"widget" => title_only_res} =
             Jason.decode!(
               WidgetTool.widget_pin(
                 %{"widget_id" => w_sched["id"], "title" => "Title Only Content Pin"},
                 ctx_b
               )
             )

    assert title_only_res["title"] == "Title Only Content Pin"
    assert title_only_res["ui_ref"] == dui_ui_ref
    assert title_only_res["view_rev"] == orig_view_rev

    assert {:ok,
            %{
              "title" => "Title Only Content Pin",
              "ui_ref" => ^dui_ui_ref,
              "ui_payload" => ^orig_ui_payload,
              "view_rev" => ^orig_view_rev
            }} = HomeWidgets.get(ws, w_sched["id"])

    # 5. Archived sealed target widget: Worker omitting widget_id/target_widget_id on home.widget.pin
    #    and ui.create(pin) MUST fail (never fall back to creating a duplicate card), and Undo restores only W.
    ws_arch = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(ws_arch, %{"name" => "R8Arch"})
    {:ok, [sp_arch]} = HomeSpaces.list(ws_arch)

    arch_agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, ws_arch, %{
        "name" => "R8ArchWorker",
        "role" => "worker"
      })

    {:ok, w_sealed_arch} =
      HomeWidgets.create(ws_arch, %{
        "space_id" => sp_arch["id"],
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "Sealed Card Before Archive"
      })

    non_builtin_ids = fn workspace ->
      {:ok, widgets} = HomeWidgets.list(workspace)
      widgets |> Enum.reject(&(&1["kind"] == "builtin")) |> Enum.map(& &1["id"])
    end

    w_sealed_arch_id = w_sealed_arch["id"]
    assert {:ok, _meta} = HomeWidgets.delete_with_meta(ws_arch, w_sealed_arch_id)
    assert [] == non_builtin_ids.(ws_arch)

    task_arch = unique_id("cnv1_r8_arch")

    origin_arch = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "conversation_id" => task_arch,
      "target_widget_id" => w_sealed_arch_id
    }

    ctx_arch = %{
      agent_id: arch_agent["agent_id"],
      tenant_id: tenant_id,
      group_id: ws_arch,
      role: "worker",
      conversation_id: task_arch,
      task_conversation_id: task_arch,
      session_id: SalixStore.Ids.new_session_id(),
      home_spaces_enabled: true,
      collaboration_policy: :ordinary,
      guest_policy: :ordinary,
      acting: {:person, origin_arch, "msg_r8_arch"},
      trusted_origins: [origin_arch]
    }

    arch_ui_ref = "88888888-8888-4888-8888-888888888889"

    :ok =
      HomeWidgets.register_ui_view(ws_arch, arch_ui_ref, %{
        "view" => %{
          "type" => "surface",
          "title" => "Should Not Duplicate",
          "children" => [%{"type" => "text", "text" => "no dup"}]
        }
      })

    assert %{"error" => "not_found"} =
             Jason.decode!(
               WidgetTool.widget_pin(
                 %{"title" => "Should Not Duplicate", "ui_ref" => arch_ui_ref},
                 ctx_arch
               )
             )

    assert [] == non_builtin_ids.(ws_arch)

    {arch_dui_json, _} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "summary" => "Should Not Duplicate DUI",
          "view" => %{
            "type" => "surface",
            "title" => "Should Not Duplicate DUI",
            "children" => [%{"type" => "text", "text" => "no dup dui"}]
          },
          "pin" => %{"title" => "Should Not Duplicate DUI"}
        },
        ctx_arch
      )

    assert %{"pinned" => false, "pin_error" => "not_found"} = Jason.decode!(arch_dui_json)
    assert [] == non_builtin_ids.(ws_arch)

    assert {:ok, restored_w} =
             HomeWidgets.create(ws_arch, %{
               "id" => w_sealed_arch_id,
               "space_id" => sp_arch["id"],
               "kind" => "custom_ui",
               "phase" => "pinned",
               "title" => "Sealed Card Before Archive"
             })

    assert restored_w["id"] == w_sealed_arch_id
    assert [w_sealed_arch_id] == non_builtin_ids.(ws_arch)

    # 6. content_only pin merges state_json over existing state (preserving asked.request)
    #    and derives title from new view when title is omitted (both home.widget.pin and ui.create(pin)).
    {:ok, w_state_merge} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "phase" => "working",
        "title" => "Initial State Card",
        "state_json" => %{"asked" => %{"request" => "req_keep_1"}}
      })

    task_sm = unique_id("cnv1_r9_sm")

    origin_sm = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "conversation_id" => task_sm,
      "target_widget_id" => w_state_merge["id"],
      "home_widget_write_mode" => "content_only"
    }

    ctx_sm = %{
      ctx_b
      | conversation_id: task_sm,
        task_conversation_id: task_sm,
        session_id: SalixStore.Ids.new_session_id(),
        acting: {:person, origin_sm, "msg_r9_sm"},
        trusted_origins: [origin_sm]
    }

    # 6a. home.widget.pin with title + partial state_json merges over existing asked.request and preserves phase: "working"
    assert %{"widget" => sm_pin_res} =
             Jason.decode!(
               WidgetTool.widget_pin(
                 %{
                   "widget_id" => w_state_merge["id"],
                   "title" => "Merged State Title",
                   "state_json" => %{"city" => "Tokyo"}
                 },
                 ctx_sm
               )
             )

    assert sm_pin_res["phase"] == "working"

    assert sm_pin_res["state_json"] == %{
             "asked" => %{"request" => "req_keep_1"},
             "city" => "Tokyo"
           }

    assert {:ok,
            %{
              "phase" => "working",
              "state_json" => %{"asked" => %{"request" => "req_keep_1"}, "city" => "Tokyo"}
            }} = HomeWidgets.get(ws, w_state_merge["id"])

    # 6b. home.widget.pin with new registered ui_ref and omitted title derives title from view
    derived_ui_ref = "88888888-8888-4888-8888-888888888890"

    :ok =
      HomeWidgets.register_ui_view(ws, derived_ui_ref, %{
        "view" => %{
          "type" => "surface",
          "title" => "Derived Title From Registered View",
          "children" => [%{"type" => "text", "text" => "derived"}]
        }
      })

    assert %{"widget" => sm_derived_pin} =
             Jason.decode!(
               WidgetTool.widget_pin(
                 %{"widget_id" => w_state_merge["id"], "ui_ref" => derived_ui_ref},
                 ctx_sm
               )
             )

    assert sm_derived_pin["title"] == "Derived Title From Registered View"
    assert sm_derived_pin["phase"] == "working"

    assert {:ok, %{"title" => "Derived Title From Registered View", "phase" => "working"}} =
             HomeWidgets.get(ws, w_state_merge["id"])

    # 6c. ui.create(pin) with partial state_json and omitted title derives title from new view AND preserves existing state keys
    {sm_dui_json, _} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "summary" => "Summary Fallback",
          "view" => %{
            "type" => "surface",
            "title" => "Derived Title From DynamicUI View",
            "children" => [%{"type" => "text", "text" => "derived dui"}]
          },
          "pin" => %{
            "widget_id" => w_state_merge["id"],
            "state_json" => %{"unit" => "celsius"}
          }
        },
        ctx_sm
      )

    sm_dui_res = Jason.decode!(sm_dui_json)
    assert sm_dui_res["pinned"] == true
    assert sm_dui_res["widget"]["title"] == "Derived Title From DynamicUI View"
    assert sm_dui_res["widget"]["phase"] == "working"

    assert sm_dui_res["widget"]["state_json"] == %{
             "asked" => %{"request" => "req_keep_1"},
             "city" => "Tokyo",
             "unit" => "celsius"
           }

    assert {:ok,
            %{
              "title" => "Derived Title From DynamicUI View",
              "phase" => "working",
              "state_json" => %{
                "asked" => %{"request" => "req_keep_1"},
                "city" => "Tokyo",
                "unit" => "celsius"
              }
            }} = HomeWidgets.get(ws, w_state_merge["id"])
  end
end
