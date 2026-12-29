defmodule SalixIM.Provider.LarkSuite.OutboxDrainer do
  @moduledoc """
  Moves Feishu and Lark mirror rows from `SalixStore.FeishuMirrorOutbox` into ClickHouse.

  One runs per Pod, on the same protocol as
  `SalixIM.SlackMessageMirror.OutboxDrainer`: claim the oldest batch, write it
  through `SalixIM.FeishuMessageMirror.write_batch/1`, delete on `:ok`, and
  otherwise defer the rows with a growing backoff. Nothing here discards a row.
  Two Pods take different rows (`SKIP LOCKED`), and a Pod that dies mid-batch
  leaves its rows to be claimed again when the lease expires.

  Bound: one batch of `batch_size` rows per tick per Pod, and an immediate
  next tick only while batches come back full.
  """

  require Logger

  alias SalixIM.PollerBackoff

  @default_drain_ms 2_000
  @default_lag_report_ms 30_000
  @default_batch_size 200
  @default_claim_ttl_ms 60_000
  @default_max_backoff_ms 300_000
  @default_error_backoff_max_ms 60_000
  @failure_backoff_ms 30_000

  def task_supervisor_name(region), do: region.drainer_tasks

  def init(opts, region) do
    SystemsClock.send_after(
      SystemsRuntime.Proc.self(),
      :tick,
      setting(opts, :start_delay_ms, 1_000, region)
    )

    {:ok,
     %{
       opts: opts,
       task: nil,
       consecutive_errors: 0,
       last_lag_reported_at_ms: nil,
       pending_lag_report_at_ms: nil
     }}
  end

  def handle_info(:tick, %{task: nil} = state, region) do
    now_ms = SystemsClock.monotonic_time(:millisecond)
    {report_lag?, pending_lag_report_at_ms} = lag_report_decision(state, now_ms, region)
    opts = Keyword.put(state.opts, :report_lag?, report_lag?)

    task =
      SystemsRuntime.TaskSupervisor.async_nolink(task_supervisor(state, region), fn ->
        drain_once(opts, region)
      end)

    {:noreply, %{state | task: task, pending_lag_report_at_ms: pending_lag_report_at_ms}}
  end

  def handle_info(:tick, state, _region), do: {:noreply, state}

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state, region) do
    SystemsRuntime.Proc.demonitor(ref, [:flush])

    {consecutive_errors, delay, last_lag_reported_at_ms} =
      case result do
        {:error, _reason} ->
          errors = state.consecutive_errors + 1
          {errors, error_delay(state.opts, errors, region), state.last_lag_reported_at_ms}

        :more ->
          {0, 0, state.pending_lag_report_at_ms || state.last_lag_reported_at_ms}

        :idle ->
          {0, setting(state.opts, :drain_ms, @default_drain_ms, region),
           state.pending_lag_report_at_ms || state.last_lag_reported_at_ms}
      end

    SystemsClock.send_after(SystemsRuntime.Proc.self(), :tick, delay)

    {:noreply,
     %{
       state
       | task: nil,
         consecutive_errors: consecutive_errors,
         last_lag_reported_at_ms: last_lag_reported_at_ms,
         pending_lag_report_at_ms: nil
     }}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state, region) do
    Logger.error("#{region.provider} mirror outbox drain crashed: #{inspect(reason)}")
    errors = state.consecutive_errors + 1
    delay = max(@failure_backoff_ms, error_delay(state.opts, errors, region))
    SystemsClock.send_after(SystemsRuntime.Proc.self(), :tick, delay)
    {:noreply, %{state | task: nil, consecutive_errors: errors, pending_lag_report_at_ms: nil}}
  end

  def handle_info(_message, state, _region), do: {:noreply, state}

  def drain_once(opts \\ [], region) do
    outbox = opts[:outbox] || region.outbox
    writer = opts[:writer] || region.message_store
    batch_size = setting(opts, :batch_size, @default_batch_size, region)

    if not writer.enabled?() do
      :idle
    else
      report_lag? = Keyword.get(opts, :report_lag?, true)

      case outbox.claim(batch_size, setting(opts, :claim_ttl_ms, @default_claim_ttl_ms, region)) do
        {:ok, []} ->
          if report_lag?, do: report_lag(outbox, region)
          :idle

        {:ok, entries} ->
          if report_lag?, do: report_lag(outbox, region)
          ids = Enum.map(entries, & &1.id)

          case writer.write_batch(Enum.map(entries, & &1.row)) do
            :ok ->
              # A failed delete leaves the rows to be written again after the
              # claim expires: a duplicate insert, not a loss.
              _ = outbox.delete(ids)
              emit(:drained, length(ids), region)
              if length(entries) >= batch_size, do: :more, else: :idle

            {:error, reason} ->
              attempts = entries |> Enum.map(& &1.attempts) |> Enum.max()
              _ = outbox.defer(ids, reason, backoff(attempts, opts, region))
              emit(:failed, length(ids), region)

              Logger.error(
                "#{region.provider} mirror outbox write failed, #{length(ids)} rows deferred: #{inspect(reason)}"
              )

              {:error, reason}
          end

        {:error, reason} ->
          Logger.error("#{region.provider} mirror outbox claim failed: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp backoff(attempts, opts, region) do
    base = setting(opts, :drain_ms, @default_drain_ms, region)

    min(
      base * Bitwise.bsl(1, min(attempts, 20)),
      setting(opts, :max_backoff_ms, @default_max_backoff_ms, region)
    )
  end

  defp lag_report_decision(%{last_lag_reported_at_ms: last_ms, opts: opts}, now_ms, region) do
    interval = setting(opts, :lag_report_ms, @default_lag_report_ms, region)

    if is_nil(last_ms) or now_ms - last_ms >= interval do
      {true, now_ms}
    else
      {false, nil}
    end
  end

  defp error_delay(opts, errors, region) do
    base =
      setting(
        opts,
        :error_backoff_base_ms,
        setting(opts, :drain_ms, @default_drain_ms, region),
        region
      )

    cap = setting(opts, :error_backoff_max_ms, @default_error_backoff_max_ms, region)
    PollerBackoff.delay_ms(errors, base, cap)
  end

  defp report_lag(outbox, region) do
    case outbox.oldest_pending_age_ms() do
      {:ok, age_ms} ->
        SystemsRuntime.Telemetry.execute(
          [:salix, region.mirror_event, :outbox, :lag],
          %{oldest_age_seconds: (age_ms || 0) / 1_000},
          %{}
        )

      {:error, _reason} ->
        :ok
    end
  rescue
    _exception -> :ok
  end

  # Labels stay finite and carry no tenant, app, chat or content.
  defp emit(outcome, count, region) do
    SystemsRuntime.Telemetry.execute(
      [:salix, region.mirror_event, :outbox, :batch],
      %{count: count},
      %{
        outcome: outcome
      }
    )

    :ok
  rescue
    _exception -> :ok
  end

  defp task_supervisor(state, region), do: state.opts[:task_supervisor] || region.drainer_tasks

  defp setting(opts, key, default, region) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> config(key, default, region)
    end
  end

  defp config(key, default, region) do
    :salix_im
    |> SystemsRuntime.get_env(region.drainer_env, [])
    |> Keyword.get(key, default)
  end
end
