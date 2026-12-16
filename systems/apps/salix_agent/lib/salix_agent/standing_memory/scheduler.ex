defmodule SalixAgent.StandingMemory.Scheduler do
  @moduledoc """
  Debounced, supervised, bounded-concurrency scheduler for async Standing
  Memory consolidation (`SalixAgent.StandingMemory.Consolidator`).

  Features:
    * 45 s debounce (`:standing_memory_debounce_ms`, configurable for deterministic tests).
    * 5 min max backlog flush (`:standing_memory_max_backlog_ms`) so continuous
      high-frequency input cannot starve consolidation indefinitely.
    * Persists durable monotonic `pending_target_seq` in `condensed_workspaces`;
      tracks failed persists in-memory and retries persistence on subsequent
      schedules/retries.
    * Startup & paginated recovery (`list_pending_consolidations/2` ordered by
      `group_id ASC`): waits for `StandingMemoryPort.configured?()` before
      draining so cold boots never drop work as ineligible, and pages through
      all groups/sessions cleanly via stable composite cursors.
    * Explicitly separates permanent terminal outcomes from retryable errors:
      any retryable `{:error, reason}`, `:rate_limited`, task timeout, or
      abnormal `:DOWN` preserves `max(settled_through_seq)` and reschedules
      with bounded backoff.
    * Runs each consolidation under an owned `Task.Supervisor` with a strict
      outer timeout (`:standing_memory_task_timeout_ms`, default 30 s).
  """

  use SystemsRuntime.Server
  require Logger

  alias SalixAgent.StandingMemory.Consolidator
  alias SalixAgent.StandingMemoryPort
  alias SalixStore.{CondensedWorkspaces, Ids}

  @default_debounce_ms 45_000
  @default_max_backlog_ms 300_000
  @default_max_concurrent 4
  @default_task_timeout_ms 30_000
  @default_retry_backoffs_ms [5_000, 15_000, 60_000]
  @default_recovery_retry_ms 2_000
  @default_recovery_page_delay_ms 50
  @default_recovery_limit 64

  def start_link(opts \\ []) do
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Schedules debounced consolidation for `(agent_id, session_id)`."
  @spec schedule(String.t(), String.t(), keyword()) :: :ok
  def schedule(agent_id, session_id, opts \\ [])
      when is_binary(agent_id) and is_binary(session_id) do
    if SystemsRuntime.Proc.whereis(__MODULE__) do
      SystemsRuntime.Server.cast(__MODULE__, {:schedule, {agent_id, session_id}, opts})
    end

    :ok
  end

  @doc "Immediately promotes any pending or durable `(agent_id, session_id)` work to the ready queue."
  @spec flush(String.t(), String.t(), keyword()) :: :ok
  def flush(agent_id, session_id, opts \\ [])
      when is_binary(agent_id) and is_binary(session_id) do
    if SystemsRuntime.Proc.whereis(__MODULE__) do
      SystemsRuntime.Server.cast(__MODULE__, {:flush, {agent_id, session_id}, opts})
    end

    :ok
  end

  @doc false
  def reset_state do
    if SystemsRuntime.Proc.whereis(__MODULE__) do
      SystemsRuntime.Server.call(__MODULE__, :reset_state)
    else
      :ok
    end
  end

  @doc false
  def stats do
    if SystemsRuntime.Proc.whereis(__MODULE__) do
      SystemsRuntime.Server.call(__MODULE__, :stats)
    else
      %{}
    end
  end

  @impl true
  def init(_opts) do
    {:ok, task_sup} = Task.Supervisor.start_link()
    {:ok, empty_state(task_sup), {:continue, :recover_pending}}
  end

  @impl true
  def handle_continue(:recover_pending, state) do
    {:noreply, recover_durable_pending(state, nil)}
  end

  @impl true
  def handle_call(:reset_state, _from, state) do
    if state.recovery_timer, do: SystemsClock.cancel_timer(state.recovery_timer)

    Enum.each(state.pending, fn {_key, entry} ->
      if entry.timer, do: SystemsClock.cancel_timer(entry.timer)
    end)

    Enum.each(state.active, fn {pid, %{ref: ref, timeout_timer: t}} ->
      if t, do: SystemsClock.cancel_timer(t)
      SystemsRuntime.Proc.demonitor(ref, [:flush])
      _ = Task.Supervisor.terminate_child(state.task_sup, pid)
    end)

    {:reply, :ok, empty_state(state.task_sup)}
  end

  def handle_call(:stats, _from, state) do
    {:reply,
     %{
       pending: map_size(state.pending),
       ready: map_size(state.ready_opts),
       active: map_size(state.active),
       inflight_next: map_size(state.inflight_next),
       unpersisted: map_size(state.unpersisted_targets)
     }, state}
  end

  @impl true
  def handle_cast({:schedule, {agent_id, session_id} = key, opts}, state) do
    if SystemsRuntime.get_env(:salix_agent, :standing_memory_enabled, true) != true do
      {:noreply, state}
    else
      state = persist_pending_target(state, agent_id, session_id, opts)

      cond do
        MapSet.member?(state.active_keys, key) ->
          merged = merge_inflight_next(Map.get(state.inflight_next, key), opts, nil)
          {:noreply, %{state | inflight_next: Map.put(state.inflight_next, key, merged)}}

        Map.has_key?(state.ready_opts, key) ->
          merged = merge_opts(Map.get(state.ready_opts, key), opts)

          {:noreply,
           %{state | ready_opts: Map.put(state.ready_opts, key, merged)} |> start_ready()}

        true ->
          {:noreply, schedule_pending(state, key, opts)}
      end
    end
  end

  @impl true
  def handle_cast({:flush, {agent_id, session_id} = key, opts}, state) do
    if SystemsRuntime.get_env(:salix_agent, :standing_memory_enabled, true) != true do
      {:noreply, state}
    else
      state = persist_pending_target(state, agent_id, session_id, opts)

      cond do
        MapSet.member?(state.active_keys, key) ->
          if Keyword.has_key?(opts, :settled_through_seq) do
            merged = merge_inflight_next(Map.get(state.inflight_next, key), opts, nil)
            {:noreply, %{state | inflight_next: Map.put(state.inflight_next, key, merged)}}
          else
            {:noreply, state}
          end

        Map.has_key?(state.unpersisted_targets, key) ->
          # Target persistence failed: do NOT dispatch Consolidator yet;
          # reschedule backoff retry preserving the unpersisted target.
          unpersisted_seq = Map.get(state.unpersisted_targets, key)
          merged = merge_opts(opts, settled_through_seq: unpersisted_seq)
          now = SystemsClock.monotonic_time(:millisecond)
          {:noreply, schedule_after_merged(state, key, merged, now, retry_backoff_ms(1))}

        Map.has_key?(state.pending, key) ->
          {entry, remaining_pending} = Map.pop(state.pending, key)
          if entry && entry.timer, do: SystemsClock.cancel_timer(entry.timer)
          merged = merge_opts(entry && entry.opts, opts)

          state =
            %{state | pending: remaining_pending}
            |> enqueue_ready(key, merged)
            |> start_ready()

          {:noreply, state}

        Map.has_key?(state.ready_opts, key) ->
          merged = merge_opts(Map.get(state.ready_opts, key), opts)

          {:noreply,
           %{state | ready_opts: Map.put(state.ready_opts, key, merged)} |> start_ready()}

        true ->
          case durable_pending_target(agent_id, session_id, opts) do
            {:pending, target_seq} ->
              merged = merge_opts(opts, settled_through_seq: target_seq)
              {:noreply, state |> enqueue_ready(key, merged) |> start_ready()}

            :none ->
              case Map.get(state.unpersisted_targets, key) do
                unpersisted_seq when is_integer(unpersisted_seq) and unpersisted_seq > 0 ->
                  merged = merge_opts(opts, settled_through_seq: unpersisted_seq)
                  now = SystemsClock.monotonic_time(:millisecond)
                  {:noreply, schedule_after_merged(state, key, merged, now, retry_backoff_ms(1))}

                _ ->
                  {:noreply, state}
              end
          end
      end
    end
  end

  @impl true
  def handle_info({:recover_pending, cursor, token}, state) do
    if state.recovery_token == token do
      state = %{state | recovery_timer: nil, recovery_token: nil}
      {:noreply, recover_durable_pending(state, cursor)}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:due, {agent_id, session_id} = key, token}, state) do
    case Map.get(state.pending, key) do
      %{token: ^token, opts: opts} ->
        state = %{state | pending: Map.delete(state.pending, key)}

        if Map.has_key?(state.unpersisted_targets, key) do
          state = persist_pending_target(state, agent_id, session_id, opts)

          if Map.has_key?(state.unpersisted_targets, key) do
            # Persist still failed: do NOT dispatch Consolidator; re-arm backoff timer.
            attempt = (Keyword.get(opts, :persist_retry_attempt) || 0) + 1
            unpersisted_seq = Map.get(state.unpersisted_targets, key)

            retry_opts =
              opts
              |> Keyword.put(:persist_retry_attempt, attempt)
              |> merge_opts(settled_through_seq: unpersisted_seq)

            now = SystemsClock.monotonic_time(:millisecond)

            {:noreply,
             schedule_after_merged(state, key, retry_opts, now, retry_backoff_ms(attempt))}
          else
            clean_opts = Keyword.delete(opts, :persist_retry_attempt)
            {:noreply, state |> enqueue_ready(key, clean_opts) |> start_ready()}
          end
        else
          {:noreply, state |> enqueue_ready(key, opts) |> start_ready()}
        end

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:consolidator_result, key, {:ok, {:continue, _mem, target_seq}}, opts}, state) do
    next_opts =
      opts |> Keyword.delete(:retry_attempt) |> merge_opts(settled_through_seq: target_seq)

    merged = merge_inflight_next(Map.get(state.inflight_next, key), next_opts, nil)
    {:noreply, %{state | inflight_next: Map.put(state.inflight_next, key, merged)}}
  end

  def handle_info(
        {:consolidator_result, key, {:ok, {:rate_limited, retry_after_ms, target_seq}}, opts},
        state
      ) do
    next_opts = merge_opts(opts, settled_through_seq: target_seq)

    merged =
      merge_inflight_next(Map.get(state.inflight_next, key), next_opts, max(1, retry_after_ms))

    {:noreply, %{state | inflight_next: Map.put(state.inflight_next, key, merged)}}
  end

  # Permanent terminal outcomes: clear unpersisted target ONLY when storage-confirmed
  # `max(scanned_through_seq, cutoff_seq) >= unpersisted_seq`.
  def handle_info(
        {:consolidator_result, {_agent_id, session_id} = key, {:ok, %{} = memory}, opts},
        state
      ) do
    cursor = Map.get(memory.cursors || %{}, session_id) || %{}
    confirmed_seq = max(cursor["scanned_through_seq"] || 0, cursor["cutoff_seq"] || 0)
    {:noreply, reconcile_unpersisted(state, key, confirmed_seq, opts)}
  end

  def handle_info(
        {:consolidator_result, {agent_id, session_id} = key, {:ok, status}, opts},
        state
      )
      when status in [:up_to_date, :overflow_skipped] do
    if Map.has_key?(state.unpersisted_targets, key) do
      case confirmed_durable_seq(agent_id, session_id, opts) do
        {:ok, confirmed_seq} ->
          {:noreply, reconcile_unpersisted(state, key, confirmed_seq, opts)}

        :error ->
          unpersisted_seq = Map.get(state.unpersisted_targets, key)
          next_opts = merge_opts(opts, settled_through_seq: unpersisted_seq)
          attempt = (Keyword.get(opts, :retry_attempt) || 0) + 1
          retry_opts = Keyword.put(next_opts, :retry_attempt, attempt)

          merged =
            merge_inflight_next(
              Map.get(state.inflight_next, key),
              retry_opts,
              retry_backoff_ms(attempt)
            )

          {:noreply, %{state | inflight_next: Map.put(state.inflight_next, key, merged)}}
      end
    else
      {:noreply, state}
    end
  end

  # `:cas_conflict_deferred` preserves any unpersisted target for backoff retry;
  # when the target is already durably persisted, honor RFD §5.2's single-retry cap
  # and stop here until the next trigger instead of looping infinitely.
  def handle_info({:consolidator_result, key, {:ok, :cas_conflict_deferred}, opts}, state) do
    case Map.get(state.unpersisted_targets, key) do
      unpersisted_seq when is_integer(unpersisted_seq) and unpersisted_seq > 0 ->
        attempt = (Keyword.get(opts, :retry_attempt) || 0) + 1

        retry_opts =
          opts
          |> merge_opts(settled_through_seq: unpersisted_seq)
          |> Keyword.put(:retry_attempt, attempt)

        merged =
          merge_inflight_next(
            Map.get(state.inflight_next, key),
            retry_opts,
            retry_backoff_ms(attempt)
          )

        {:noreply, %{state | inflight_next: Map.put(state.inflight_next, key, merged)}}

      _ ->
        {:noreply, state}
    end
  end

  # Confirmed readable permanent terminal states: only clear `unpersisted_targets[key]`
  # if the finished task's target seq covered it (never drop a newer, larger unpersisted target).
  def handle_info({:consolidator_result, key, {:ok, status}, opts}, state)
      when status in [:ineligible, :disabled, :not_found] do
    task_seq = Keyword.get(opts, :settled_through_seq) || 0
    {:noreply, reconcile_unpersisted(state, key, task_seq, opts)}
  end

  def handle_info({:consolidator_result, key, {:error, :session_missing}, opts}, state) do
    task_seq = Keyword.get(opts, :settled_through_seq) || 0
    {:noreply, reconcile_unpersisted(state, key, task_seq, opts)}
  end

  # Any other `{:error, reason}` is retryable: preserve `max(target_seq)` and reschedule with bounded backoff.
  def handle_info({:consolidator_result, key, {:error, _reason}, opts}, state) do
    attempt = (Keyword.get(opts, :retry_attempt) || 0) + 1
    backoff_ms = retry_backoff_ms(attempt)
    retry_opts = Keyword.put(opts, :retry_attempt, attempt)
    merged = merge_inflight_next(Map.get(state.inflight_next, key), retry_opts, backoff_ms)
    {:noreply, %{state | inflight_next: Map.put(state.inflight_next, key, merged)}}
  end

  def handle_info({:consolidator_result, _key, _res, _opts}, state) do
    {:noreply, state}
  end

  @impl true
  def handle_info({:task_timeout, pid, key}, state) do
    case Map.pop(state.active, pid) do
      {nil, _active} ->
        {:noreply, state}

      {%{ref: ref, key: ^key, opts: active_opts}, remaining_active} ->
        Logger.warning("standing memory consolidation timed out key=#{inspect(key)}")
        SystemsRuntime.Proc.demonitor(ref, [:flush])
        _ = Task.Supervisor.terminate_child(state.task_sup, pid)

        attempt = (Keyword.get(active_opts, :retry_attempt) || 0) + 1
        retry_opts = Keyword.put(active_opts, :retry_attempt, attempt)

        merged_next =
          merge_inflight_next(
            Map.get(state.inflight_next, key),
            retry_opts,
            retry_backoff_ms(attempt)
          )

        state =
          %{
            state
            | active: remaining_active,
              active_keys: MapSet.delete(state.active_keys, key),
              inflight_next: Map.put(state.inflight_next, key, merged_next)
          }
          |> drain_inflight_next(key)
          |> start_ready()

        {:noreply, state}

      {_other, _active} ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case Map.pop(state.active, pid) do
      {nil, _active} ->
        {:noreply, state}

      {%{ref: ^ref, key: key, opts: active_opts, timeout_timer: timeout_timer}, remaining_active} ->
        if timeout_timer, do: SystemsClock.cancel_timer(timeout_timer)
        SystemsRuntime.Proc.demonitor(ref, [:flush])

        inflight_next =
          if reason != :normal do
            attempt = (Keyword.get(active_opts, :retry_attempt) || 0) + 1
            retry_opts = Keyword.put(active_opts, :retry_attempt, attempt)

            merged =
              merge_inflight_next(
                Map.get(state.inflight_next, key),
                retry_opts,
                retry_backoff_ms(attempt)
              )

            Map.put(state.inflight_next, key, merged)
          else
            state.inflight_next
          end

        state =
          %{
            state
            | active: remaining_active,
              active_keys: MapSet.delete(state.active_keys, key),
              inflight_next: inflight_next
          }
          |> drain_inflight_next(key)
          |> start_ready()

        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ---- internal ----

  defp empty_state(task_sup) do
    %{
      task_sup: task_sup,
      pending: %{},
      ready: :queue.new(),
      ready_opts: %{},
      active: %{},
      active_keys: MapSet.new(),
      inflight_next: %{},
      unpersisted_targets: %{},
      recovery_timer: nil,
      recovery_token: nil
    }
  end

  defp clear_unpersisted(state, key, covered_seq) when is_integer(covered_seq) do
    case Map.get(state.unpersisted_targets, key) do
      unpersisted_seq when is_integer(unpersisted_seq) and unpersisted_seq > covered_seq ->
        state

      _ ->
        %{state | unpersisted_targets: Map.delete(state.unpersisted_targets, key)}
    end
  end

  defp reconcile_unpersisted(state, key, covered_seq, opts) do
    case Map.get(state.unpersisted_targets, key) do
      unpersisted_seq when is_integer(unpersisted_seq) and unpersisted_seq > covered_seq ->
        # A newer, larger target failed to persist while the older run was active:
        # preserve it and schedule a backoff retry to persist & consolidate it.
        next_opts = merge_opts(opts, settled_through_seq: unpersisted_seq)

        merged =
          merge_inflight_next(
            Map.get(state.inflight_next, key),
            next_opts,
            retry_backoff_ms(1)
          )

        %{state | inflight_next: Map.put(state.inflight_next, key, merged)}

      _ ->
        clear_unpersisted(state, key, covered_seq)
    end
  end

  defp drain_inflight_next(state, key) do
    case Map.pop(state.inflight_next, key) do
      {nil, _} ->
        state

      {%{opts: next_opts, retry_after_ms: retry_ms}, remaining_next}
      when is_integer(retry_ms) and retry_ms > 0 ->
        now = SystemsClock.monotonic_time(:millisecond)

        %{state | inflight_next: remaining_next}
        |> schedule_after_merged(key, next_opts, now, retry_ms)

      {%{opts: next_opts}, remaining_next} ->
        %{state | inflight_next: remaining_next}
        |> enqueue_ready(key, next_opts)
    end
  end

  defp merge_inflight_next(nil, opts, retry_after_ms) do
    %{opts: List.wrap(opts), retry_after_ms: retry_after_ms}
  end

  defp merge_inflight_next(%{opts: old_opts, retry_after_ms: old_retry}, opts, retry_after_ms) do
    merged_retry =
      case {old_retry, retry_after_ms} do
        {a, b} when is_integer(a) and is_integer(b) -> max(a, b)
        {a, nil} when is_integer(a) -> a
        {nil, b} when is_integer(b) -> b
        _ -> nil
      end

    %{opts: merge_opts(old_opts, opts), retry_after_ms: merged_retry}
  end

  defp schedule_pending(state, key, opts) do
    now = SystemsClock.monotonic_time(:millisecond)
    debounce = debounce_ms()
    max_backlog = max_backlog_ms()

    entry = Map.get(state.pending, key)
    first_at = if entry, do: entry.first_at, else: now
    merged_opts = merge_opts(entry && entry.opts, opts)
    if entry && entry.timer, do: SystemsClock.cancel_timer(entry.timer)

    elapsed = max(0, now - first_at)
    remaining_backlog = max(0, max_backlog - elapsed)
    delay = min(debounce, remaining_backlog)

    if delay == 0 do
      %{state | pending: Map.delete(state.pending, key)}
      |> enqueue_ready(key, merged_opts)
      |> start_ready()
    else
      schedule_after_merged(state, key, merged_opts, first_at, delay)
    end
  end

  defp schedule_after_merged(state, key, opts, first_at, delay_ms) do
    existing = Map.get(state.pending, key)
    if existing && existing.timer, do: SystemsClock.cancel_timer(existing.timer)
    merged_opts = merge_opts(existing && existing.opts, opts)
    effective_first_at = if existing, do: min(existing.first_at, first_at), else: first_at

    token = make_ref()
    timer = SystemsClock.send_after(SystemsRuntime.Proc.self(), {:due, key, token}, delay_ms)

    next_entry = %{
      first_at: effective_first_at,
      opts: merged_opts,
      token: token,
      timer: timer
    }

    %{state | pending: Map.put(state.pending, key, next_entry)}
  end

  defp enqueue_ready(state, key, opts) do
    if Map.has_key?(state.ready_opts, key) do
      merged = merge_opts(Map.get(state.ready_opts, key), opts)
      %{state | ready_opts: Map.put(state.ready_opts, key, merged)}
    else
      %{
        state
        | ready: :queue.in(key, state.ready),
          ready_opts: Map.put(state.ready_opts, key, opts)
      }
    end
  end

  defp start_ready(state) do
    if map_size(state.active) >= max_concurrent() do
      state
    else
      case :queue.out(state.ready) do
        {:empty, _} ->
          state

        {{:value, {agent_id, session_id} = key}, rest} ->
          {opts, remaining_ready_opts} = Map.pop(state.ready_opts, key, [])
          state = %{state | ready: rest, ready_opts: remaining_ready_opts}

          cond do
            MapSet.member?(state.active_keys, key) ->
              merged = merge_inflight_next(Map.get(state.inflight_next, key), opts, nil)
              start_ready(%{state | inflight_next: Map.put(state.inflight_next, key, merged)})

            Map.has_key?(state.unpersisted_targets, key) ->
              # Never dispatch Consolidator while target persistence is still failing.
              state = persist_pending_target(state, agent_id, session_id, opts)

              if Map.has_key?(state.unpersisted_targets, key) do
                attempt = (Keyword.get(opts, :persist_retry_attempt) || 0) + 1
                unpersisted_seq = Map.get(state.unpersisted_targets, key)

                retry_opts =
                  opts
                  |> Keyword.put(:persist_retry_attempt, attempt)
                  |> merge_opts(settled_through_seq: unpersisted_seq)

                now = SystemsClock.monotonic_time(:millisecond)

                state
                |> schedule_after_merged(key, retry_opts, now, retry_backoff_ms(attempt))
                |> start_ready()
              else
                clean_opts = Keyword.delete(opts, :persist_retry_attempt)
                dispatch_consolidator(state, key, clean_opts)
              end

            true ->
              dispatch_consolidator(state, key, opts)
          end
      end
    end
  end

  defp dispatch_consolidator(state, {agent_id, session_id} = key, opts) do
    scheduler_pid = SystemsRuntime.Proc.self()

    {:ok, pid} =
      Task.Supervisor.start_child(state.task_sup, fn ->
        result =
          try do
            Consolidator.consolidate(agent_id, session_id, opts)
          rescue
            e ->
              Logger.warning("standing memory consolidation crashed: #{inspect(e)}")
              {:error, e}
          catch
            kind, reason ->
              Logger.warning("standing memory consolidation exited: #{inspect({kind, reason})}")

              {:error, {kind, reason}}
          end

        SystemsRuntime.Proc.send(
          scheduler_pid,
          {:consolidator_result, key, result, opts}
        )
      end)

    ref = SystemsRuntime.Proc.monitor(pid)

    timeout_timer =
      SystemsClock.send_after(
        scheduler_pid,
        {:task_timeout, pid, key},
        task_timeout_ms()
      )

    state = %{
      state
      | active:
          Map.put(state.active, pid, %{
            ref: ref,
            key: key,
            opts: opts,
            timeout_timer: timeout_timer
          }),
        active_keys: MapSet.put(state.active_keys, key)
    }

    start_ready(state)
  end

  defp recover_durable_pending(state, cursor) do
    if not StandingMemoryPort.configured?() do
      # Cold start before `comma_web` registers StandingMemoryPort: wait and retry.
      schedule_recovery(state, cursor, recovery_retry_ms())
    else
      case CondensedWorkspaces.list_pending_consolidations(cursor, recovery_limit()) do
        {:ok, entries, next_cursor} ->
          state =
            entries
            |> Enum.reduce(state, fn entry, acc ->
              key = {entry.agent_id, entry.session_id}

              opts = [
                group_id: entry.group_id,
                settled_through_seq: entry.pending_target_seq
              ]

              if MapSet.member?(acc.active_keys, key) do
                merged = merge_inflight_next(Map.get(acc.inflight_next, key), opts, nil)
                %{acc | inflight_next: Map.put(acc.inflight_next, key, merged)}
              else
                enqueue_ready(acc, key, opts)
              end
            end)
            |> start_ready()

          if is_map(next_cursor) do
            schedule_recovery(state, next_cursor, recovery_page_delay_ms())
          else
            state
          end

        {:error, _reason} ->
          schedule_recovery(state, cursor, retry_backoff_ms(1))
      end
    end
  rescue
    _ -> schedule_recovery(state, cursor, retry_backoff_ms(1))
  catch
    :exit, _ -> schedule_recovery(state, cursor, retry_backoff_ms(1))
  end

  defp schedule_recovery(state, cursor, delay_ms) do
    if state.recovery_timer, do: SystemsClock.cancel_timer(state.recovery_timer)
    token = make_ref()

    timer =
      SystemsClock.send_after(
        SystemsRuntime.Proc.self(),
        {:recover_pending, cursor, token},
        max(1, delay_ms)
      )

    %{state | recovery_timer: timer, recovery_token: token}
  end

  defp persist_pending_target(state, agent_id, session_id, opts) do
    key = {agent_id, session_id}
    prev_unpersisted = Map.get(state.unpersisted_targets, key, 0)
    incoming = Keyword.get(opts, :settled_through_seq) || 0
    target = max(prev_unpersisted, incoming)

    if is_integer(target) and target > 0 do
      group_id = Keyword.get(opts, :group_id) || safe_group_id(agent_id)

      if is_binary(group_id) and group_id != "" do
        case standing_memory_store().record_pending_target(group_id, agent_id, session_id, target) do
          {:ok, _} ->
            clear_unpersisted(state, key, target)

          {:error, reason} ->
            Logger.warning(
              "standing memory record_pending_target failed agent=#{agent_id} session=#{session_id} reason=#{inspect(reason)}"
            )

            %{state | unpersisted_targets: Map.put(state.unpersisted_targets, key, target)}
        end
      else
        state
      end
    else
      state
    end
  rescue
    e ->
      Logger.warning(
        "standing memory record_pending_target crashed agent=#{agent_id} session=#{session_id} error=#{inspect(e)}"
      )

      target =
        max(
          Map.get(state.unpersisted_targets, {agent_id, session_id}, 0),
          Keyword.get(opts, :settled_through_seq) || 0
        )

      if target > 0 do
        %{
          state
          | unpersisted_targets:
              Map.put(state.unpersisted_targets, {agent_id, session_id}, target)
        }
      else
        state
      end
  end

  defp confirmed_durable_seq(agent_id, session_id, opts) do
    group_id = Keyword.get(opts, :group_id) || safe_group_id(agent_id)

    with true <- is_binary(group_id) and group_id != "",
         {:ok, memory} <- standing_memory_store().get_standing_memory(group_id, agent_id) do
      cursor = Map.get(memory.cursors || %{}, session_id) || %{}
      scanned = cursor["scanned_through_seq"] || 0
      cutoff = max(cursor["cutoff_seq"] || 0, cursor["clear_seq"] || 0)
      {:ok, max(scanned, cutoff)}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp durable_pending_target(agent_id, session_id, opts) do
    group_id = Keyword.get(opts, :group_id) || safe_group_id(agent_id)

    with true <- is_binary(group_id) and group_id != "",
         {:ok, memory} <- standing_memory_store().get_standing_memory(group_id, agent_id) do
      cursor = Map.get(memory.cursors || %{}, session_id) || %{}
      scanned = cursor["scanned_through_seq"] || 0
      cutoff = max(cursor["cutoff_seq"] || 0, cursor["clear_seq"] || 0)
      pending = cursor["pending_target_seq"] || 0

      if pending > max(scanned, cutoff) do
        {:pending, pending}
      else
        :none
      end
    else
      _ -> :none
    end
  rescue
    _ -> :none
  end

  defp merge_opts(nil, new_opts), do: List.wrap(new_opts)
  defp merge_opts(old_opts, nil), do: List.wrap(old_opts)

  defp merge_opts(old_opts, new_opts) do
    old_seq = Keyword.get(old_opts, :settled_through_seq)
    new_seq = Keyword.get(new_opts, :settled_through_seq)
    merged = Keyword.merge(old_opts, new_opts)

    case {old_seq, new_seq} do
      {a, b} when is_integer(a) and is_integer(b) ->
        Keyword.put(merged, :settled_through_seq, max(a, b))

      {a, nil} when is_integer(a) ->
        Keyword.put(merged, :settled_through_seq, a)

      _ ->
        merged
    end
  end

  defp safe_group_id(agent_id) do
    Ids.group_id_from_agent!(agent_id)
  rescue
    _ -> nil
  end

  defp debounce_ms,
    do: SystemsRuntime.get_env(:salix_agent, :standing_memory_debounce_ms, @default_debounce_ms)

  defp max_backlog_ms,
    do:
      SystemsRuntime.get_env(
        :salix_agent,
        :standing_memory_max_backlog_ms,
        @default_max_backlog_ms
      )

  defp max_concurrent,
    do:
      SystemsRuntime.get_env(
        :salix_agent,
        :standing_memory_max_concurrent,
        @default_max_concurrent
      )

  defp task_timeout_ms,
    do:
      SystemsRuntime.get_env(
        :salix_agent,
        :standing_memory_task_timeout_ms,
        @default_task_timeout_ms
      )

  defp retry_backoff_ms(attempt) do
    case SystemsRuntime.get_env(:salix_agent, :standing_memory_retry_backoff_ms) do
      ms when is_integer(ms) and ms > 0 ->
        ms

      _ ->
        idx = min(max(attempt - 1, 0), length(@default_retry_backoffs_ms) - 1)
        Enum.at(@default_retry_backoffs_ms, idx)
    end
  end

  defp recovery_retry_ms,
    do:
      SystemsRuntime.get_env(
        :salix_agent,
        :standing_memory_recovery_retry_ms,
        @default_recovery_retry_ms
      )

  defp recovery_page_delay_ms,
    do:
      SystemsRuntime.get_env(
        :salix_agent,
        :standing_memory_recovery_page_delay_ms,
        @default_recovery_page_delay_ms
      )

  defp standing_memory_store do
    SystemsRuntime.get_env(
      :salix_agent,
      :standing_memory_store_mod,
      CondensedWorkspaces
    )
  end

  defp recovery_limit,
    do:
      SystemsRuntime.get_env(
        :salix_agent,
        :standing_memory_recovery_limit,
        @default_recovery_limit
      )
end
