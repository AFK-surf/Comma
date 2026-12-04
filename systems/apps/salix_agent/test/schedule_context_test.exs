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
    def list_by_agents(["agt1_router"]),
      do: SystemsRuntime.fetch_env!(:salix_agent, :schedule_context_test_answer)
  end

  setup do
    previous = SystemsRuntime.get_env(:salix_agent, :schedules_mod)
    SystemsRuntime.put_env(:salix_agent, :schedules_mod, Store)
    answer([daily(), weekly()])

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_agent, :schedule_context_test_answer)

      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :schedules_mod, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :schedules_mod)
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

  test "a one-shot, an interval and a paused schedule each read as what they are" do
    answer([
      %{"id" => "sch1_once", "run_at" => 1_796_400_000_000, "prompt" => "8 点提醒 shadow"},
      %{"id" => "sch1_poll", "interval_minutes" => 15, "prompt" => "查余额", "status" => "paused"}
    ])

    {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, router_config())
    [message] = schedule_messages(delta)
    assert message.content =~ "- sch1_once | once at 2026-12-04T"
    assert message.content =~ "- sch1_poll | every 15 min [paused] | 查余额"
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
