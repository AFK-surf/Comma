defmodule BillingCommerce.CycleScheduler do
  @moduledoc false

  use SystemsRuntime.Server

  require Logger

  alias BillingCommerce.Subscriptions

  def start_link(opts) do
    server_opts =
      case Keyword.fetch(opts, :name) do
        {:ok, nil} -> []
        {:ok, name} -> [name: name]
        :error -> [name: __MODULE__]
      end

    SystemsRuntime.Server.start_link(__MODULE__, opts, server_opts)
  end

  @default_max_drain_batches 20

  @impl true
  def init(opts) do
    state = %{
      interval_ms: Keyword.get(opts, :interval_ms, 60_000),
      limit: Keyword.get(opts, :limit, 50),
      max_drain_batches:
        max(Keyword.get(opts, :max_drain_batches, @default_max_drain_batches), 1),
      drain_batches: 0,
      run_cycles: Keyword.get(opts, :run_cycles, &Subscriptions.run_due_cycles/1),
      run_team_pools:
        Keyword.get(
          opts,
          :run_team_pools,
          &BillingCommerce.TeamWorkspacePool.run_due_team_pool_allocations/1
        ),
      next_cycle_at: Keyword.get(opts, :next_cycle_at, &Subscriptions.next_pending_cycle_at/1),
      now: Keyword.get(opts, :now, &SystemsClock.utc_now/0)
    }

    schedule(0)
    {:ok, state}
  end

  @impl true
  def handle_info(:run, state) do
    cycles_res = state.run_cycles.(%{limit: state.limit})
    team_res = run_team_pools(state)
    if state.drain_batches == 0, do: recover_auto_topup()
    more? = more_cycles?(cycles_res, state.limit) or more_team_pools?(team_res, state.limit)

    {delay_ms, next_drain_batches} =
      cond do
        more? and state.drain_batches + 1 < state.max_drain_batches ->
          {0, state.drain_batches + 1}

        more? ->
          {state.interval_ms, 0}

        true ->
          {next_wakeup_delay_ms(state), 0}
      end

    schedule(delay_ms)
    {:noreply, %{state | drain_batches: next_drain_batches}}
  end

  defp recover_auto_topup do
    if callback = SystemsRuntime.get_env(:billing_core, :org_auto_topup_callback),
      do: callback.recover()
  rescue
    _ -> Logger.warning("Organization auto top-up recovery could not start")
  catch
    _, _ -> Logger.warning("Organization auto top-up recovery could not start")
  end

  defp run_team_pools(state) do
    state.run_team_pools.(%{limit: state.limit})
  rescue
    error ->
      Logger.error(
        "team workspace pool scheduler sweep failed: #{Exception.format(:error, error, __STACKTRACE__)}"
      )

      {:error, error}
  end

  defp more_cycles?({:ok, %{processed: processed, cycles: cycles}}, limit)
       when is_integer(processed) and is_list(cycles) and processed >= limit and limit > 0 do
    Enum.any?(cycles, &cycle_issued?/1)
  end

  defp more_cycles?(_other, _limit), do: false

  defp cycle_issued?(%{error: error}) when not is_nil(error), do: false
  defp cycle_issued?(%{cycle: %{status: "issued"}}), do: true
  defp cycle_issued?(_other), do: false

  defp more_team_pools?({:ok, %{processed: processed, issued: issued}}, limit)
       when is_integer(processed) and is_integer(issued) and processed >= limit and issued > 0 and
              limit > 0,
       do: true

  defp more_team_pools?(_other, _limit), do: false

  defp next_wakeup_delay_ms(state) do
    now = state.now.()

    case state.next_cycle_at.(%{after: now}) do
      {:ok, %DateTime{} = next_at} ->
        diff_us = DateTime.diff(next_at, now, :microsecond)
        diff_ms = if diff_us > 0, do: div(diff_us + 999, 1_000), else: 1

        if diff_ms < state.interval_ms do
          diff_ms
        else
          state.interval_ms
        end

      _ ->
        state.interval_ms
    end
  rescue
    error ->
      Logger.error(
        "subscription cycle next wakeup lookup failed: #{Exception.format(:error, error, __STACKTRACE__)}"
      )

      state.interval_ms
  end

  defp schedule(interval_ms),
    do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :run, interval_ms)
end
