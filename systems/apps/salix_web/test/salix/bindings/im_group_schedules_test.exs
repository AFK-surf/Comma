defmodule Salix.Bindings.IMGroupSchedulesTest do
  @moduledoc """
  The `SalixIM.Ports.GroupSchedules` binding delegates to
  `SalixCluster.Schedules.list_for_owners/2` and `SalixAgent.Loops.list_for_owners/2`,
  returning only the requested group's agents and Task-bound items.
  """
  use SystemsClock.Case, async: false

  alias Salix.Bindings.IMGroupSchedules
  alias SalixStore.Ids

  setup do
    previous = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    SalixAgent.TestSupport.configure_control_fixtures!()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      case previous do
        nil -> SystemsRuntime.delete_env(:salix_store, :s3_backend)
        backend -> SystemsRuntime.put_env(:salix_store, :s3_backend, backend)
      end
    end)

    :ok
  end

  test "lists schedules and task loops scoped to the group and its agents" do
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant)
    agent_id = Ids.new_agent_id(group_id)

    other_group_id = Ids.new_group_id(tenant)
    other_agent_id = Ids.new_agent_id(other_group_id)

    SalixAgent.TestSupport.create_control_agent!(agent_id, %{
      "tenant_id" => tenant,
      "group_id" => group_id,
      "role" => "router"
    })

    SalixAgent.TestSupport.create_control_agent!(other_agent_id, %{
      "tenant_id" => tenant,
      "group_id" => other_group_id,
      "role" => "router"
    })

    sched_id = Ids.new_schedule_id()
    other_sched_id = Ids.new_schedule_id()
    task_conv_id = Ids.new_conversation_id()

    {:ok, _} =
      SalixCluster.Schedules.create(sched_id, %{
        "agent_id" => agent_id,
        "name" => "Swarm Status",
        "prompt" => "Report swarm status",
        "interval_minutes" => 60,
        "origin_chat" => %{"private" => false}
      })

    {:ok, _} =
      SalixCluster.Schedules.create(other_sched_id, %{
        "agent_id" => other_agent_id,
        "name" => "Other Swarm Job",
        "prompt" => "Do not leak across swarms",
        "interval_minutes" => 60,
        "origin_chat" => %{"private" => false}
      })

    {:ok, loop} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant,
        "agent_id" => agent_id,
        "group_id" => group_id,
        "task_conversation_id" => task_conv_id,
        "name" => "Proactive reflection",
        "trigger" => %{"every_minutes" => 120}
      })

    ended_task_conv_id = Ids.new_conversation_id()

    {:ok, ended_loop} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => tenant,
        "agent_id" => agent_id,
        "group_id" => group_id,
        "task_conversation_id" => ended_task_conv_id,
        "name" => "Finished reflection",
        "trigger" => %{"every_minutes" => 120}
      })

    :ok = SalixAgent.Loops.end_task_loops(group_id, ended_task_conv_id, "done")

    on_exit(fn ->
      SalixCluster.Schedules.delete(sched_id)
      SalixCluster.Schedules.delete(other_sched_id)
      SalixAgent.Loops.delete_task_loops(group_id, task_conv_id)
      SalixAgent.Loops.delete_task_loops(group_id, ended_task_conv_id)
    end)

    assert {:ok, schedules} = IMGroupSchedules.list_schedules([agent_id], group_id)
    schedule_ids = Enum.map(schedules, & &1["id"])
    assert sched_id in schedule_ids
    refute other_sched_id in schedule_ids

    assert {:ok, loops} = IMGroupSchedules.list_loops([agent_id], group_id)
    assert Enum.any?(loops, &(&1["loop_id"] == loop["loop_id"] and &1["kind"] == "task"))
    refute Enum.any?(loops, &(&1["loop_id"] == ended_loop["loop_id"]))
  end

  test "SalixStore.Loops.list_for_owners/3 and SalixAgent.Loops.list_for_owners/3 enforce limit bounds strictly" do
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant)
    agent_id = Ids.new_agent_id(group_id)

    for mod <- [SalixStore.Loops, SalixAgent.Loops] do
      assert {:ok, []} = mod.list_for_owners([agent_id], group_id)
      assert {:ok, []} = mod.list_for_owners([agent_id], group_id, nil)
      assert {:ok, []} = mod.list_for_owners([agent_id], group_id, 1)
      assert {:ok, []} = mod.list_for_owners([agent_id], group_id, 500)
      assert {:ok, []} = mod.list_for_owners([agent_id], group_id, limit: 1)
      assert {:ok, []} = mod.list_for_owners([agent_id], group_id, limit: 500)
      assert {:ok, []} = mod.list_for_owners([agent_id], group_id, limit: nil, live_only: true)

      assert_raise FunctionClauseError, fn -> mod.list_for_owners([agent_id], group_id, 0) end
      assert_raise FunctionClauseError, fn -> mod.list_for_owners([agent_id], group_id, 501) end
      assert_raise FunctionClauseError, fn -> mod.list_for_owners([agent_id], group_id, -1) end

      assert_raise ArgumentError, fn -> mod.list_for_owners([agent_id], group_id, limit: 0) end
      assert_raise ArgumentError, fn -> mod.list_for_owners([agent_id], group_id, limit: 501) end
      assert_raise ArgumentError, fn -> mod.list_for_owners([agent_id], group_id, limit: "10") end

      assert_raise ArgumentError, fn ->
        mod.list_for_owners([agent_id], group_id, live_only: "yes")
      end

      assert_raise ArgumentError, fn -> mod.list_for_owners([agent_id], group_id, ["not_kw"]) end
      assert_raise ArgumentError, fn -> mod.list_for_owners([agent_id], group_id, limt: 10) end

      assert_raise ArgumentError, fn ->
        mod.list_for_owners([agent_id], group_id, limit: nil, limit: 501)
      end
    end
  end
end
