defmodule SalixIM.QQMessageRecord.OutboxDrainer do
  @moduledoc """
  Moves the rows of the QQ group message record from
  `SalixStore.QQMirrorOutbox` into ClickHouse.

  One runs per Pod: claim the oldest batch, write it through
  `SalixIM.QQMessageRecord.write_batch/1`, delete on `:ok`, and otherwise
  defer the rows with a growing backoff. Nothing here discards a row. Two Pods
  take different rows (`SKIP LOCKED`), and a Pod that dies mid-batch leaves
  its rows to be claimed again when the lease expires.

  Bound: one batch of `batch_size` rows per tick per Pod, and an immediate
  next tick only while batches come back full.
  """

  use SystemsRuntime.Server

  require Logger

  alias SalixIM.{PollerBackoff, QQMessageRecord}
  alias SalixStore.QQMirrorOutbox

  @default_drain_ms 2_000
  @default_lag_report_ms 30_000
  @default_batch_size 200
  @default_claim_ttl_ms 60_000
  @default_max_backoff_ms 300_000
  @default_error_backoff_max_ms 60_000
  @failure_backoff_ms 30_000

  @task_supervisor __MODULE__.Tasks

  def child_spec(opts) do
    %{id: opts[:name] || __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> SystemsRuntime.Server.start_link(__MODULE__, opts)
      name -> SystemsRuntime.Server.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "Name of the supervisor that owns the drain tasks."
  @spec task_supervisor_name() :: atom()
  def task_supervisor_name, do: @task_supervisor

  @impl true
  def init(opts) do
    SystemsClock.send_after(
      SystemsRuntime.Proc.self(),
      :tick,
      setting(opts, :start_delay_ms, 1_000)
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

  @impl true
  def handle_info(:tick, %{task: nil} = state) do
    now_ms = SystemsClock.monotonic_time(:millisecond)
    {report_lag?, pending_lag_report_at_ms} = lag_report_decision(state, now_ms)
    opts = Keyword.put(state.opts, :report_lag?, report_lag?)

    task =
      SystemsRuntime.TaskSupervisor.async_nolink(task_supervisor(state), fn ->
        drain_once(opts)
      end)

    {:noreply, %{state | task: task, pending_lag_report_at_ms: pending_lag_report_at_ms}}
  end

  def handle_info(:tick, state), do: {:noreply, state}

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    SystemsRuntime.Proc.demonitor(ref, [:flush])

    {consecutive_errors, delay, last_lag_reported_at_ms} =
      case result do
        {:error, _reason} ->
          errors = state.consecutive_errors + 1
          {errors, error_delay(state.opts, errors), state.last_lag_reported_at_ms}

        :more ->
          {0, 0, state.pending_lag_report_at_ms || state.last_lag_reported_at_ms}

        :idle ->
          {0, setting(state.opts, :drain_ms, @default_drain_ms),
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

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    Logger.error("qq message record outbox drain crashed: #{inspect(reason)}")
    errors = state.consecutive_errors + 1
    delay = max(@failure_backoff_ms, error_delay(state.opts, errors))
    SystemsClock.send_after(SystemsRuntime.Proc.self(), :tick, delay)
    {:noreply, %{state | task: nil, consecutive_errors: errors, pending_lag_report_at_ms: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @doc """
  Claims and writes one batch. `:more` when the batch was full, `:idle` when
  nothing was claimable, `{:error, reason}` when the rows were deferred.
  """
  @spec drain_once(keyword()) :: :more | :idle | {:error, term()}
  def drain_once(opts \\ []) do
    outbox = opts[:outbox] || QQMirrorOutbox
    writer = opts[:writer] || QQMessageRecord
    batch_size = setting(opts, :batch_size, @default_batch_size)

    if not writer.enabled?() do
      :idle
    else
      report_lag? = Keyword.get(opts, :report_lag?, true)

      case outbox.claim(batch_size, setting(opts, :claim_ttl_ms, @default_claim_ttl_ms)) do
        {:ok, []} ->
          if report_lag?, do: report_lag(outbox)
          :idle

        {:ok, entries} ->
          if report_lag?, do: report_lag(outbox)
          ids = Enum.map(entries, & &1.id)

          case writer.write_batch(Enum.map(entries, & &1.row)) do
            :ok ->
              # A failed delete leaves the rows to be written again after the
              # claim expires: a duplicate insert, not a loss.
              _ = outbox.delete(ids)
              emit(:drained, length(ids))
              if length(entries) >= batch_size, do: :more, else: :idle

            {:error, reason} ->
              attempts = entries |> Enum.map(& &1.attempts) |> Enum.max()
              _ = outbox.defer(ids, reason, backoff(attempts, opts))
              emit(:failed, length(ids))

              Logger.error(
                "qq message record outbox write failed, #{length(ids)} rows deferred: #{inspect(reason)}"
              )

              {:error, reason}
          end

        {:error, reason} ->
          Logger.error("qq message record outbox claim failed: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp backoff(attempts, opts) do
    base = setting(opts, :drain_ms, @default_drain_ms)

    min(
      base * Bitwise.bsl(1, min(attempts, 20)),
      setting(opts, :max_backoff_ms, @default_max_backoff_ms)
    )
  end

  defp lag_report_decision(%{last_lag_reported_at_ms: last_ms, opts: opts}, now_ms) do
    interval = setting(opts, :lag_report_ms, @default_lag_report_ms)

    if is_nil(last_ms) or now_ms - last_ms >= interval do
      {true, now_ms}
    else
      {false, nil}
    end
  end

  defp error_delay(opts, errors) do
    base = setting(opts, :error_backoff_base_ms, setting(opts, :drain_ms, @default_drain_ms))
    cap = setting(opts, :error_backoff_max_ms, @default_error_backoff_max_ms)
    PollerBackoff.delay_ms(errors, base, cap)
  end

  defp report_lag(outbox) do
    case outbox.oldest_pending_age_ms() do
      {:ok, age_ms} ->
        SystemsRuntime.Telemetry.execute(
          [:salix, :qq_mirror, :outbox, :lag],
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
  defp emit(outcome, count) do
    SystemsRuntime.Telemetry.execute(
      [:salix, :qq_mirror, :outbox, :batch],
      %{count: count},
      %{
        outcome: outcome
      }
    )

    :ok
  rescue
    _exception -> :ok
  end

  defp task_supervisor(state), do: state.opts[:task_supervisor] || @task_supervisor

  defp setting(opts, key, default) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> config(key, default)
    end
  end

  defp config(key, default) do
    :salix_im
    |> SystemsRuntime.get_env(:qq_message_record_outbox_drainer, [])
    |> Keyword.get(key, default)
  end
end
