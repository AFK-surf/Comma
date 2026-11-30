defmodule BillingCommerce.CycleScheduler do
  @moduledoc false

  use SystemsRuntime.Server

  require Logger

  alias BillingCommerce.Subscriptions

  def start_link(opts) do
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    state = %{
      interval_ms: Keyword.get(opts, :interval_ms, 60_000),
      limit: Keyword.get(opts, :limit, 50)
    }

    schedule(0)
    {:ok, state}
  end

  @impl true
  def handle_info(:run, state) do
    _ = Subscriptions.run_due_cycles(%{limit: state.limit})

    try do
      _ = BillingCommerce.TeamWorkspacePool.run_due_team_pool_allocations(%{limit: state.limit})
    rescue
      error ->
        Logger.error(
          "team workspace pool scheduler sweep failed: #{Exception.format(:error, error, __STACKTRACE__)}"
        )
    end

    schedule(state.interval_ms)
    {:noreply, state}
  end

  defp schedule(interval_ms),
    do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :run, interval_ms)
end
