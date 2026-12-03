defmodule SalixIM.Provider.LarkSuite.BackfillRunner do
  @moduledoc """
  Schedules Feishu and Lark mirror backfill passes.

  The same shape as `SalixIM.SlackMessageMirror.BackfillRunner`, and like it
  this process holds no correctness: which installation is being walked, when
  it is next due, and how far each container got are rows in
  `SalixStore.FeishuMirrorBackfillLedger`. Killing it, or running it on every
  Pod, changes throughput and nothing else.

    * **Discovery** pages every active Feishu connect and records it as an
      installation to walk.
    * **Work** leases the installation that has been due the longest and runs
      one `Backfill` pass. `:more` makes it due again at once, `:idle` defers it
      by `pass_interval_ms`, a failure by a fixed backoff.

  Bound per Pod: one discovery Task, one claim Task, and at most
  `max_concurrent_passes` pass Tasks. Empty claims arm one work timer for
  `work_idle_ms`. Discovery and pass completion share that timer. Stale timer
  deliveries cannot start claims. Work that wakes while a claim runs makes
  one more claim if that one comes back empty. Discovery keeps its separate page cadence.

  Each pass makes one Feishu request per `pace_ms` on its own app.
  """

  require Logger

  alias SalixIM.{LarkSuiteInboundGate, ProviderConnects}
  alias SalixStore.ReadScope

  @default_pace_ms 500
  @default_lease_ttl_ms 120_000
  @default_work_idle_ms 30_000
  @default_pass_interval_ms 3_600_000
  @default_discover_interval_ms 3_600_000
  @default_max_concurrent_passes 2
  @default_connect_page 100
  @failure_backoff_ms 60_000

  def task_supervisor_name(region), do: region.backfill_tasks

  def init(opts, region) do
    state = %{
      opts: opts,
      passes: %{},
      claim_task: nil,
      claim_again: false,
      work_timer: nil,
      discover_task: nil,
      discover_cursor: nil
    }

    delay = setting(opts, :start_delay_ms, 0, region)
    SystemsClock.send_after(SystemsRuntime.Proc.self(), :discover_tick, delay)
    {:ok, schedule_work(state, delay)}
  end

  # One pump owns claims and wakeups. Empty claims never start pass tasks.
  def handle_info({:timeout, ref, :work_tick}, %{work_timer: {ref, _}} = state, region) do
    {:noreply, pump(%{state | work_timer: nil}, region)}
  end

  def handle_info(:work_tick, state, region) do
    {:noreply, state |> cancel_work() |> pump(region)}
  end

  def handle_info(:discover_tick, %{discover_task: nil} = state, region) do
    cursor = state.discover_cursor
    opts = state.opts

    task =
      SystemsRuntime.TaskSupervisor.async_nolink(task_supervisor(state, region), fn ->
        discover_once(cursor, opts, region)
      end)

    {:noreply, %{state | discover_task: task}}
  end

  def handle_info(:discover_tick, state, _region), do: {:noreply, state}

  def handle_info({ref, result}, %{discover_task: %Task{ref: ref}} = state, region) do
    SystemsRuntime.Proc.demonitor(ref, [:flush])
    {cursor, delay} = discover_next(state, result, region)
    SystemsClock.send_after(SystemsRuntime.Proc.self(), :discover_tick, delay)
    {:noreply, schedule_work(%{state | discover_task: nil, discover_cursor: cursor}, 0)}
  end

  def handle_info({ref, result}, %{claim_task: %Task{ref: ref}} = state, region) do
    SystemsRuntime.Proc.demonitor(ref, [:flush])
    state = %{state | claim_task: nil}

    case result do
      {:ok, claimed} ->
        task =
          SystemsRuntime.TaskSupervisor.async_nolink(task_supervisor(state, region), fn ->
            run_claimed(claimed, state.opts, region)
          end)

        state = %{state | passes: Map.put(state.passes, task.ref, task)}
        {:noreply, pump(state, region)}

      # Work woke while this claim ran (a discovery that recorded new
      # installations, a pass that finished): the claim may have read the
      # ledger before that, so claim once more.
      :empty when state.claim_again ->
        {:noreply, pump(state, region)}

      :empty ->
        {:noreply,
         schedule_work(state, setting(state.opts, :work_idle_ms, @default_work_idle_ms, region))}

      {:error, _reason} ->
        {:noreply, schedule_work(state, @failure_backoff_ms)}
    end
  end

  def handle_info({ref, _result}, state, _region) when is_map_key(state.passes, ref) do
    SystemsRuntime.Proc.demonitor(ref, [:flush])
    # Each installation's durable due time includes its error backoff.
    {:noreply, schedule_work(%{state | passes: Map.delete(state.passes, ref)}, 0)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{discover_task: %Task{ref: ref}} = state,
        region
      ) do
    Logger.warning("#{region.backfill_log} discovery crashed: #{inspect(reason)}")
    SystemsClock.send_after(SystemsRuntime.Proc.self(), :discover_tick, @failure_backoff_ms)
    {:noreply, %{state | discover_task: nil, discover_cursor: nil}}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{claim_task: %Task{ref: ref}} = state,
        region
      ) do
    Logger.warning("#{region.backfill_log} claim crashed: #{inspect(reason)}")
    {:noreply, schedule_work(%{state | claim_task: nil}, @failure_backoff_ms)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state, region)
      when is_map_key(state.passes, ref) do
    Logger.warning("#{region.backfill_log} pass crashed: #{inspect(reason)}")
    {:noreply, schedule_work(%{state | passes: Map.delete(state.passes, ref)}, 0)}
  end

  def handle_info(_message, state, _region), do: {:noreply, state}

  def run_once(opts \\ [], region) do
    case claim_once(opts, region) do
      {:ok, claimed} -> run_claimed(claimed, opts, region)
      result -> result
    end
  end

  defp claim_once(opts, region) do
    if region.message_store.enabled?(),
      do:
        ledger(opts, region).claim_due_connect(
          setting(opts, :lease_ttl_ms, @default_lease_ttl_ms, region)
        ),
      else: :empty
  end

  defp pump(state, region) do
    slots = setting(state.opts, :max_concurrent_passes, @default_max_concurrent_passes, region)

    cond do
      state.claim_task != nil ->
        %{state | claim_again: true}

      map_size(state.passes) < slots ->
        task =
          SystemsRuntime.TaskSupervisor.async_nolink(task_supervisor(state, region), fn ->
            claim_once(state.opts, region)
          end)

        %{state | claim_task: task, claim_again: false}

      true ->
        state
    end
  end

  defp schedule_work(state, delay) do
    due = SystemsClock.monotonic_time(:millisecond) + delay

    case state.work_timer do
      {_ref, earlier} when earlier <= due ->
        state

      _ ->
        state = cancel_work(state)
        ref = SystemsClock.start_timer(delay, SystemsRuntime.Proc.self(), :work_tick)
        %{state | work_timer: {ref, due}}
    end
  end

  defp cancel_work(%{work_timer: nil} = state), do: state

  defp cancel_work(%{work_timer: {ref, _}} = state) do
    SystemsClock.cancel_timer(ref)
    %{state | work_timer: nil}
  end

  defp run_claimed(claimed, opts, region) do
    ledger = ledger(opts, region)
    connect_id = claimed["connect_id"]

    case connect_for(claimed, opts, region) do
      {:ok, connect} ->
        connect |> pass(opts, region) |> settle(ledger, connect_id, opts, region)

      {:error, :unreachable} ->
        # Deleted, disabled, or no longer a connected Feishu app. Discovery
        # puts it back if it returns; its watermarks are untouched.
        _ = ledger.delete_connect(connect_id)
        {:ok, :idle}

      {:error, reason} ->
        _ = ledger.finish_connect(connect_id, @failure_backoff_ms, reason)
        emit(:error, region)
        {:error, reason}
    end
  end

  defp pass(connect, opts, region) do
    region.backfill.run_pass(connect,
      pace_ms: setting(opts, :pace_ms, @default_pace_ms, region),
      page_budget: setting(opts, :page_budget, nil, region),
      ledger: ledger(opts, region),
      reader: opts[:reader],
      writer: opts[:writer],
      sleep: opts[:sleep]
    )
  end

  defp settle(result, ledger, connect_id, opts, region) do
    {outcome, delay, error} =
      case result do
        {:ok, :more} ->
          {:more, 0, nil}

        {:ok, :idle} ->
          {:idle, setting(opts, :pass_interval_ms, @default_pass_interval_ms, region), nil}

        {:ok, :retry} ->
          {:retry, @failure_backoff_ms, nil}

        {:error, reason} ->
          {:error, @failure_backoff_ms, reason}
      end

    emit(outcome, region)
    _ = ledger.finish_connect(connect_id, delay, error)
    result
  end

  defp connect_for(claimed, opts, region) do
    connects = opts[:connects] || ProviderConnects

    case connects.get_active_connect_by_id(
           claimed["group_id"],
           claimed["connect_id"],
           region.provider
         ) do
      {:ok, connect} ->
        if connect["tenant_id"] == claimed["tenant_id"] and connect["status"] == "connected" and
             valid_credentials?(connect, region),
           do: admitted(connect),
           else: {:error, :unreachable}

      {:error, :not_found} ->
        {:error, :unreachable}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A connect whose Group admits nothing (`SalixIM.LarkSuiteInboundGate`) has
  # no history to walk: like a deleted one, its ledger row goes.
  defp admitted(connect) do
    case LarkSuiteInboundGate.admit_connect(connect) do
      :allow -> {:ok, connect}
      {:deny, _reason} -> {:error, :unreachable}
      {:error, _reason} = error -> error
    end
  end

  def discover_once(cursor, opts \\ [], region) do
    if not region.message_store.enabled?() do
      {:ok, %{next_cursor: cursor, scan_complete: true}}
    else
      connects = opts[:connects] || ProviderConnects

      with {:ok, page} <-
             apply(connects, region.list_backfill_connects, [
               setting(opts, :connect_page, @default_connect_page, region),
               cursor
             ]),
           :ok <-
             ledger(opts, region).upsert_connects(
               page.candidates
               |> discoverable()
               |> Enum.map(&Map.take(&1, ~w(connect_id tenant_id group_id)))
             ) do
        {:ok, %{next_cursor: page.next_cursor, scan_complete: page.scan_complete}}
      end
    end
  end

  # Only a connect its Group admits is recorded. One whose Group cannot be
  # read now is left out, and the next discovery pass looks again. Connects
  # of one Group on the page share one Group read.
  defp discoverable(connects) do
    ReadScope.run(fn ->
      Enum.filter(connects, &(LarkSuiteInboundGate.admit_connect(&1) == :allow))
    end)
  end

  defp valid_credentials?(connect, region) do
    fields = if region.provider == "lark", do: ~w(app_id app_secret), else: ~w(app_id)
    Enum.all?(fields, &(is_binary(connect[&1]) and connect[&1] != ""))
  end

  defp discover_next(state, {:ok, %{scan_complete: true}}, region),
    do: {nil, setting(state.opts, :discover_interval_ms, @default_discover_interval_ms, region)}

  defp discover_next(_state, {:ok, %{next_cursor: cursor}}, _region), do: {cursor, 0}
  defp discover_next(_state, _error, _region), do: {nil, @failure_backoff_ms}

  defp ledger(opts, region), do: opts[:ledger] || region.ledger

  defp task_supervisor(state, region), do: state.opts[:task_supervisor] || region.backfill_tasks

  # Labels stay finite and carry no tenant, app, chat or content.
  defp emit(outcome, region) do
    SystemsRuntime.Telemetry.execute(
      [:salix, region.mirror_event, :backfill, :pass],
      %{count: 1},
      %{
        outcome: outcome
      }
    )

    :ok
  rescue
    _exception -> :ok
  end

  defp setting(opts, key, default, region) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> config(key, default, region)
    end
  end

  defp config(key, default, region) do
    :salix_im
    |> SystemsRuntime.get_env(region.backfill_env, [])
    |> Keyword.get(key, default)
  end
end
