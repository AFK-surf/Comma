defmodule SalixAgent.ScheduleContextTest do
  @moduledoc """
  The Router's schedule list (`SalixAgent.ScheduleContext`) through
  `ContextProviders.prepare_activation_delta/2`: what a Router is told about
  its own schedules, and when.
  """
  use ExUnit.Case, async: false

  alias SalixAgent.{ContextProviders, MigrationNotice}

  @agent "agt1_router"

  defmodule Store do
    @moduledoc false
    def list_by_agents([_agent_id]),
      do: SystemsRuntime.fetch_env!(:salix_agent, :schedule_context_test_answer)
  end

  defmodule OperatorGroupContext do
    @moduledoc false
    @behaviour SalixAgent.GroupContext

    @impl true
    def list(_tenant_id), do: []

    @impl true
    def get(_group_id, _tenant_id),
      do: SystemsRuntime.get_env(:salix_agent, :schedule_context_test_group, {:ok, %{}})

    @impl true
    def swarm_paused(_group_id),
      do: SystemsRuntime.get_env(:salix_agent, :schedule_context_test_paused, {:ok, false})
  end

  setup do
    previous = SystemsRuntime.get_env(:salix_agent, :schedules_mod)
    previous_group_ctx = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    SystemsRuntime.put_env(:salix_agent, :schedules_mod, Store)
    answer([daily(), weekly()])

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_agent, :schedule_context_test_answer)
      SystemsRuntime.delete_env(:salix_agent, :schedule_context_test_group)
      SystemsRuntime.delete_env(:salix_agent, :schedule_context_test_paused)

      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :schedules_mod, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :schedules_mod)

      if previous_group_ctx,
        do: SystemsRuntime.put_env(:salix_agent, :group_context_mod, previous_group_ctx),
        else: SystemsRuntime.delete_env(:salix_agent, :group_context_mod)
    end)
  end

  test "a Router gets its schedules once; a firing sends nothing" do
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, router_config())
    assert [message] = schedule_messages(delta)

    assert message.content =~
             "Task and Loop schedules and the daily brief also fire but are not listed here."

    assert message.content =~ "- sch1_daily | cron `0 9 * * *` (Asia/Shanghai) | 每天 17:00 提醒大家交日报"
    assert message.content =~ "- sch1_weekly | cron `0 9 * * 0` (Asia/Shanghai) |"

    session = adopt(%{}, delta)
    assert :none = ContextProviders.prepare_activation_delta(session, router_config())

    # A firing moves last_run and updated_at, not the definition.
    answer([Map.merge(daily(), %{"last_run" => 1, "updated_at" => 2}), weekly()])
    assert :none = ContextProviders.prepare_activation_delta(session, router_config())
  end

  # From production: the Router deleted both schedules to rebuild them and
  # rebuilt only the daily one, while it kept promising the weekly report.
  test "a deleted schedule sends the new list without it; none left says so" do
    session = adopt(%{}, first_delta())

    answer([daily()])
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, router_config())
    assert [message] = schedule_messages(delta)
    assert message.content =~ "sch1_daily"
    refute message.content =~ "sch1_weekly"

    session = adopt(session, delta)
    answer([])
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, router_config())
    assert [message] = schedule_messages(delta)
    assert message.content =~ "You have no schedules now."
  end

  test "a one-shot schedule that fired and was deleted leaves the list" do
    once = %{"id" => "sch1_once", "run_at" => 1_796_400_000_000, "prompt" => "8 点提醒 shadow"}
    answer([daily(), once])
    session = adopt(%{}, first_delta())

    answer([daily()])
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, router_config())
    assert [message] = schedule_messages(delta)
    refute message.content =~ "sch1_once"
  end

  test "a Router with no schedule, a Worker, and a failed read are told nothing" do
    answer([])
    assert schedule_messages(first_delta()) == []

    worker = %{router_config() | role: "worker"}

    case ContextProviders.prepare_activation_delta(%{}, worker) do
      :none -> :ok
      {:delta, delta} -> assert schedule_messages(delta) == []
    end

    answer([daily()])
    session = adopt(%{}, first_delta())
    answer({:error, :unavailable})
    assert :none = ContextProviders.prepare_activation_delta(session, router_config())
  end

  test "a compacted session gets the list again" do
    session = adopt(%{}, first_delta())
    compacted = Map.put(session, "compacted_through", 42)

    assert {:delta, delta} = ContextProviders.prepare_activation_delta(compacted, router_config())
    assert [_message] = schedule_messages(delta)
  end

  test "marks active schedules as paused when the AI colleague is paused, and updates on resume" do
    tenant_id = SalixStore.Ids.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    agent_id = SalixStore.Ids.new_agent_id(group_id)

    config = %{router_config() | agent_id: agent_id, tenant_id: tenant_id, group_id: group_id}
    already_paused = Map.merge(weekly(), %{"status" => "paused"})
    answer([daily(), already_paused])

    SystemsRuntime.put_env(:salix_agent, :group_context_mod, OperatorGroupContext)

    SystemsRuntime.put_env(
      :salix_agent,
      :schedule_context_test_group,
      {:ok, %{"operator" => true}}
    )

    SystemsRuntime.put_env(:salix_agent, :schedule_context_test_paused, {:ok, true})

    assert {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, config)
    assert [message] = schedule_messages(delta)

    assert message.content =~
             "- sch1_daily | cron `0 9 * * *` (Asia/Shanghai) [paused (AI colleague paused)] |"

    assert message.content =~
             "- sch1_weekly | cron `0 9 * * 0` (Asia/Shanghai) [paused] |"

    session = adopt(%{}, delta)
    assert :none = ContextProviders.prepare_activation_delta(session, config)

    # Resuming the AI colleague changes the digest and clears the operator pause marker.
    SystemsRuntime.put_env(:salix_agent, :schedule_context_test_paused, {:ok, false})
    assert {:delta, resumed_delta} = ContextProviders.prepare_activation_delta(session, config)
    assert [resumed_message] = schedule_messages(resumed_delta)
    assert resumed_message.content =~ "- sch1_daily | cron `0 9 * * *` (Asia/Shanghai) |"
    refute resumed_message.content =~ "AI colleague paused"

    assert resumed_message.content =~
             "- sch1_weekly | cron `0 9 * * 0` (Asia/Shanghai) [paused] |"
  end

  test "leaves schedules active for non-operator groups and when group context is unbound" do
    tenant_id = SalixStore.Ids.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    agent_id = SalixStore.Ids.new_agent_id(group_id)

    config = %{router_config() | agent_id: agent_id, tenant_id: tenant_id, group_id: group_id}
    answer([daily()])

    # Unbound group_context_mod returns {:error, :operator_pause_unbound} -> treated as not paused.
    SystemsRuntime.delete_env(:salix_agent, :group_context_mod)
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, config)
    assert [message] = schedule_messages(delta)
    assert message.content =~ "- sch1_daily | cron `0 9 * * *` (Asia/Shanghai) |"
    refute message.content =~ "paused"

    # Non-operator group returns :working -> treated as not paused.
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, OperatorGroupContext)

    SystemsRuntime.put_env(
      :salix_agent,
      :schedule_context_test_group,
      {:ok, %{"operator" => false}}
    )

    SystemsRuntime.put_env(:salix_agent, :schedule_context_test_paused, {:ok, true})

    assert {:delta, delta2} = ContextProviders.prepare_activation_delta(%{}, config)
    assert [message2] = schedule_messages(delta2)
    assert message2.content =~ "- sch1_daily | cron `0 9 * * *` (Asia/Shanghai) |"
    refute message2.content =~ "paused"
  end

  defp daily,
    do: %{
      "id" => "sch1_daily",
      "cron" => "0 9 * * *",
      "timezone" => "Asia/Shanghai",
      "prompt" => "每天 17:00 提醒大家交日报",
      "created_at" => 1
    }

  defp weekly,
    do: %{
      "id" => "sch1_weekly",
      "cron" => "0 9 * * 0",
      "timezone" => "Asia/Shanghai",
      "prompt" => String.duplicate("周报", 200),
      "created_at" => 2
    }

  defp answer(schedules) when is_list(schedules),
    do: SystemsRuntime.put_env(:salix_agent, :schedule_context_test_answer, {:ok, schedules})

  defp answer(error),
    do: SystemsRuntime.put_env(:salix_agent, :schedule_context_test_answer, error)

  defp first_delta do
    {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, router_config())
    delta
  end

  defp adopt(session, delta) do
    Map.merge(session, %{
      "context_provider_states" => ContextProviders.adopted_provider_state(delta),
      "messages" => [%{"role" => "assistant", "content" => "earlier reply"}]
    })
  end

  defp schedule_messages(delta) do
    delta
    |> ContextProviders.model_messages()
    |> Enum.filter(&(&1.content =~ "Your schedule.create schedules now"))
  end

  defp router_config do
    %{
      role: "router",
      agent_id: @agent,
      tenant_id: "ten1",
      group_id: "grp1",
      tool_disclosure: %{"tools" => []},
      migration_notice_version: MigrationNotice.version()
    }
  end
end
