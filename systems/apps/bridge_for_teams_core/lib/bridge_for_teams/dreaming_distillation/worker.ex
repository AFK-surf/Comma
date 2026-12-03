defmodule BridgeForTeams.DreamingDistillation.Worker do
  @moduledoc """
  Starts the offline Dreaming windows that are due
  (`BridgeForTeams.DreamingDistillation.run_due/1`). Each tick takes at most a
  few due schedules, in `next_run_at` order, so the per-Pod load of a tick is
  bounded whatever the number of Organizations. A schedule is due at most
  once per period (daily or weekly), plus a retry five minutes after a
  window whose Task could not be made, so the work is about one Task create
  per enabled Organization per period.
  """
  use SystemsRuntime.Server

  require Logger

  alias BridgeForTeams.DreamingDistillation

  @default_interval_ms 60_000

  def start_link(opts \\ []) do
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    cfg = SystemsRuntime.get_env(:bridge_for_teams_core, __MODULE__, [])

    interval =
      Keyword.get(opts, :interval_ms, Keyword.get(cfg, :interval_ms, @default_interval_ms))

    schedule(interval)
    {:ok, %{interval_ms: interval}}
  end

  @impl true
  def handle_info(:tick, state) do
    try do
      DreamingDistillation.run_due()
    rescue
      exception ->
        Logger.error("bridge_for_teams.dreaming.worker_failed #{Exception.message(exception)}")
    end

    schedule(state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule(interval_ms),
    do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :tick, interval_ms)
end
