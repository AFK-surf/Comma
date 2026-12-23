defmodule BillingCore.Metering.PendingChargeWorker do
  @moduledoc """
  Periodically retries pending meter charges after pricing or normalization fixes.
  """

  use SystemsRuntime.Server

  require Logger

  @default_interval_ms 60_000
  @default_limit 250
  @default_stuck_sweep_threshold 5

  def start_link(opts \\ []) do
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)
  end

  def run_once(opts \\ []) do
    BillingCore.Metering.PricingBackfill.run(%{
      repo: opts[:repo] || SystemsRuntime.fetch_env!(:billing_core, :repo),
      sql_runner: opts[:sql_runner] || Ecto.Adapters.SQL,
      now: opts[:now] || SystemsClock.utc_now(),
      limit: opts[:limit] || @default_limit
    })
  end

  @impl true
  def init(opts) do
    state = %{
      enabled: Keyword.get(opts, :enabled, config(:enabled, true)),
      interval_ms: Keyword.get(opts, :interval_ms, config(:interval_ms, @default_interval_ms)),
      limit: Keyword.get(opts, :limit, config(:limit, @default_limit)),
      stuck_sweep_threshold:
        Keyword.get(
          opts,
          :stuck_sweep_threshold,
          config(:stuck_sweep_threshold, @default_stuck_sweep_threshold)
        ),
      stuck_sweeps: 0,
      unpriced_sweeps: 0,
      run: Keyword.get(opts, :run, &run_once/1)
    }

    if state.enabled do
      SystemsClock.send_after(SystemsRuntime.Proc.self(), :run, state.interval_ms)
    else
      Logger.warning("billing pending charge worker disabled")
    end

    {:ok, state}
  end

  @impl true
  def handle_info(:run, state) do
    state = run_safely(state)

    if state.enabled,
      do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :run, state.interval_ms)

    {:noreply, state}
  end

  defp run_safely(state) do
    started = SystemsClock.monotonic_time()

    case state.run.(limit: state.limit) do
      %{charged_count: charged, pending_count: pending, expired_count: expired} = summary ->
        # Always emit the sweep summary so a stuck sweep (selected > 0 but
        # charged == 0 every cycle) is observable/alertable.
        Logger.info(
          "billing pending charge replay completed" <>
            " selected=#{Map.get(summary, :selected_count, 0)}" <>
            " charged=#{charged}" <>
            " backed_off=#{Map.get(summary, :backed_off_count, 0)}" <>
            " failed=#{Map.get(summary, :failed_count, 0)}" <>
            " pending=#{pending} expired=#{expired}" <>
            " waived=#{Map.get(summary, :waived_count, 0)}"
        )

        BillingTelemetry.emit_operation(
          :pending_charge,
          "system",
          :ok,
          SystemsClock.monotonic_time() - started
        )

        update_stuck_sweeps(state, summary)

      {:error, reason} ->
        BillingTelemetry.emit_operation(
          :pending_charge,
          "system",
          :error,
          SystemsClock.monotonic_time() - started
        )

        Logger.warning("billing pending charge replay failed: #{inspect(reason)}")
        %{state | stuck_sweeps: 0, unpriced_sweeps: 0}
    end
  rescue
    exception ->
      Logger.warning("billing pending charge replay crashed: #{Exception.message(exception)}")
      %{state | stuck_sweeps: 0, unpriced_sweeps: 0}
  catch
    kind, reason ->
      Logger.warning("billing pending charge replay failed: #{inspect({kind, reason})}")
      %{state | stuck_sweeps: 0, unpriced_sweeps: 0}
  end

  defp update_stuck_sweeps(state, summary) do
    unpriced_count =
      summary
      |> Map.get(:unpriced, %{})
      |> Map.values()
      |> Enum.sum()

    if unpriced_count > 0 do
      for _ <- 1..unpriced_count do
        BillingTelemetry.emit_missing_pricing("system", :replay)
      end
    end

    no_progress? =
      Map.get(summary, :selected_count, 0) > 0 and
        Map.get(summary, :charged_count, 0) + Map.get(summary, :expired_count, 0) +
          Map.get(summary, :waived_count, 0) == 0

    max_unpriced_attempts = Map.get(summary, :max_unpriced_attempts, 0)
    stuck_sweeps = if no_progress?, do: state.stuck_sweeps + 1, else: 0
    unpriced_sweeps = if unpriced_count > 0, do: state.unpriced_sweeps + 1, else: 0

    persistent_unpriced? =
      unpriced_count > 0 and state.stuck_sweep_threshold > 0 and
        max_unpriced_attempts >= state.stuck_sweep_threshold and
        rem(max_unpriced_attempts, state.stuck_sweep_threshold) == 0

    cond do
      stuck_sweeps >= state.stuck_sweep_threshold ->
        # Says why the last sweep made no progress: how many rows lack a price
        # and how many failed, and the commonest missing price and failure. The
        # quoted values stay one per field so the message keeps one shape.
        Logger.warning(
          "billing pending charge backlog made no progress" <>
            " sweeps=#{stuck_sweeps}" <>
            " selected=#{Map.get(summary, :selected_count, 0)}" <>
            " pending=#{Map.get(summary, :pending_count, 0)}" <>
            " backed_off=#{Map.get(summary, :backed_off_count, 0)}" <>
            " failed=#{Map.get(summary, :failed_count, 0)}" <>
            " top_unpriced=#{top(summary, :unpriced)}" <>
            " top_failed=#{top(summary, :failed_reasons)}"
        )

        %{state | stuck_sweeps: 0, unpriced_sweeps: 0}

      unpriced_sweeps >= state.stuck_sweep_threshold or persistent_unpriced? ->
        Logger.warning(
          "billing pending charges remain unpriced" <>
            " sweeps=#{unpriced_sweeps}" <>
            " unpriced=#{unpriced_count}" <>
            " selected=#{Map.get(summary, :selected_count, 0)}" <>
            " charged=#{Map.get(summary, :charged_count, 0)}" <>
            " pending=#{Map.get(summary, :pending_count, 0)}" <>
            " backed_off=#{Map.get(summary, :backed_off_count, 0)}" <>
            " failed=#{Map.get(summary, :failed_count, 0)}" <>
            " top_unpriced=#{top(summary, :unpriced)}" <>
            if(max_unpriced_attempts > 0,
              do: " max_unpriced_attempts=#{max_unpriced_attempts}",
              else: ""
            )
        )

        %{state | stuck_sweeps: stuck_sweeps, unpriced_sweeps: 0}

      true ->
        %{state | stuck_sweeps: stuck_sweeps, unpriced_sweeps: unpriced_sweeps}
    end
  end

  # The commonest key and its count, as `"name"/count`, or `"none"/0`.
  defp top(summary, key) do
    {name, count} =
      summary
      |> Map.get(key, %{})
      |> Enum.max_by(fn {name, count} -> {count, name} end, fn -> {"none", 0} end)

    inspect(to_string(name)) <> "/#{count}"
  end

  defp config(key, default) do
    :billing_core
    |> SystemsRuntime.get_env(:pending_charge_worker, [])
    |> Keyword.get(key, default)
  end
end
