defmodule BridgeForTeams.ProactiveReflection.Worker do
  @moduledoc """
  Periodically ensures a bounded batch of active standard Agent Swarms have
  their persistent 2-hour proactive reflection Loop seeded
  (`BridgeForTeams.PresetReflectionLoops.ensure_seeded/1`).

  Each tick inspects at most `@default_batch` (10) Swarms in `project.id` order
  using a rotating cursor, so per-Pod work stays bounded regardless of tenant
  count while every eligible Swarm is visited across ticks.
  """
  use SystemsRuntime.Server

  require Logger

  alias BridgeForTeams.PresetReflectionLoops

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
    {:ok, %{interval_ms: interval, cursor_project_id: nil}}
  end

  @impl true
  def handle_info(:tick, state) do
    next_cursor =
      try do
        {:ok, %{next_cursor: cursor}} =
          tick(after_project_id: state.cursor_project_id)

        cursor
      rescue
        exception ->
          Logger.error(
            "bridge_for_teams.proactive_reflection.worker_failed #{Exception.message(exception)}"
          )

          state.cursor_project_id
      end

    schedule(state.interval_ms)
    {:noreply, %{state | cursor_project_id: next_cursor}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  def enabled? do
    SystemsRuntime.get_env(:bridge_for_teams_core, __MODULE__, [])
    |> Keyword.get(:enabled, false) == true
  end

  def tick(opts \\ []) do
    if enabled?() do
      PresetReflectionLoops.ensure_seeded(opts)
    else
      {:ok, %{checked: 0, started: 0, next_cursor: nil, results: []}}
    end
  end

  defp schedule(interval_ms),
    do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :tick, interval_ms)
end
