defmodule SalixStore.TriageContextSweeper do
  @moduledoc "Periodic bounded sweeper for stale `project`-scoped `project_fact` and `follow_up` entries."
  use SystemsRuntime.Server
  require Logger
  alias SalixStore.TriageContextMaintenance

  @default_interval_ms :timer.hours(6)
  @default_initial_delay_ms :timer.minutes(5)

  def start_link(opts \\ []) when is_list(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> SystemsRuntime.Server.start_link(__MODULE__, opts)
      name -> SystemsRuntime.Server.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec run_once(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def run_once(opts \\ []), do: TriageContextMaintenance.expire_stale_project_facts(opts)

  @impl true
  def init(opts) do
    merged = Keyword.merge(SystemsRuntime.get_env(:salix_store, __MODULE__, []), opts)
    ms = Keyword.get(merged, :interval_ms, @default_interval_ms)
    interval_ms = if is_integer(ms) and ms > 0, do: ms, else: @default_interval_ms
    delay = Keyword.get(merged, :initial_delay_ms)

    initial_delay_ms =
      if is_integer(delay) and delay > 0,
        do: delay,
        else: min(@default_initial_delay_ms, interval_ms)

    schedule(initial_delay_ms)

    follow_up_opts =
      Keyword.take(merged, [:limit]) ++
        case Keyword.fetch(merged, :follow_up_stale_days) do
          {:ok, d} -> [stale_days: d]
          :error -> []
        end

    {:ok,
     %{
       interval_ms: interval_ms,
       initial_delay_ms: initial_delay_ms,
       sweep_opts: Keyword.take(merged, [:stale_days, :limit]),
       follow_up_opts: follow_up_opts
     }}
  end

  @impl true
  def handle_info(:sweep, state) do
    run_sweep("stale cleanup", fn -> run_once(state.sweep_opts) end)

    run_sweep("follow-up expiry", fn ->
      TriageContextMaintenance.expire_stale_follow_ups(state.follow_up_opts)
    end)

    schedule(state.interval_ms)
    {:noreply, state}
  end

  defp run_sweep(label, fun) do
    case fun.() do
      {:ok, count} when is_integer(count) and count > 0 ->
        Logger.info("triage context #{label} expired #{count} entries")

      {:ok, _} ->
        :ok

      {:error, r} ->
        Logger.warning("triage context #{label} failed: #{inspect(r)}")
    end
  rescue
    e -> Logger.warning("triage context #{label} crashed: #{Exception.message(e)}")
  catch
    :exit, r -> Logger.warning("triage context #{label} exited: #{inspect(r)}")
  end

  defp schedule(ms), do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :sweep, ms)
end
