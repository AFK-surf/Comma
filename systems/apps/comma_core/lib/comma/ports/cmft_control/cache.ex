defmodule Comma.Ports.CmftControl.Cache do
  @moduledoc """
  ETS-backed single-flight cache and cluster-wide mode-change subscriber for
  `Comma.Ports.CmftControl`.

  - All ETS writes are serialized inside this GenServer (`:protected` ETS table
    with `read_concurrency: true`), so hot-path reads take <1ms without
    `:persistent_term.put` global GC churn.
  - Maintains a monotonic `gen` counter incremented on every
    `apply_mode_change/2` (via synchronous `GenServer.call` / cross-node
    `:erpc.multicall` and PubSub `Events.cmft_mode_topic/0`). Any in-flight
    refresh whose `started_gen != state.gen` is discarded on arrival and
    re-scheduled so a stale snapshot can never overwrite a newer mode switch.
  - Refreshes are single-flight (at most one concurrent BFT query) with bounded
    hot-path waiter deadlines (default 300ms, armed on the caller process so
    this node-wide service holds no per-request timers). On timeout or failure,
    the cache never invalidates; instead it extends any existing snapshot by a
    backoff window (default 2000ms) so non-CMFT Routers stay <1ms on `:cloud`
    while `last_known_cmft_groups` members continue to fail closed.
  """

  require SystemsRuntime.Proc
  use SystemsRuntime.Server

  alias SalixStore.Stations.Events

  @table :cmft_control_cache
  @default_backoff_ms 2_000
  @subscribe_retry_ms 1_000

  def start_link(opts \\ []) do
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def table_ready?, do: :ets.whereis(@table) != :undefined

  def get_groups(now_ms) do
    if table_ready?() do
      case :ets.lookup(@table, :cmft_groups) do
        [{:cmft_groups, expires_at, %MapSet{} = set}] when now_ms < expires_at ->
          {:hit, set}

        _ ->
          :miss
      end
    else
      :miss
    end
  end

  def last_known_member?(group_id) when is_binary(group_id) do
    if table_ready?() do
      case :ets.lookup(@table, :last_known_cmft_groups) do
        [{:last_known_cmft_groups, %MapSet{} = set}] -> MapSet.member?(set, group_id)
        _ -> false
      end
    else
      false
    end
  end

  @doc """
  The workspace mode (`cmft_workspace_mode`) this node last resolved for a
  CMFT group: `{:ok, mode}` (`nil` without a bound workspace), or `:miss`.
  """
  def workspace_mode(group_id) when is_binary(group_id) do
    if table_ready?() do
      case :ets.lookup(@table, {:workspace_mode, group_id}) do
        [{_key, mode}] -> {:ok, mode}
        [] -> :miss
      end
    else
      :miss
    end
  end

  @doc """
  Records the workspace mode a resolution of the group returned. One entry
  per CMFT group; written only when it changes.
  """
  def note_workspace_mode(group_id, mode) when is_binary(group_id) do
    if workspace_mode(group_id) != {:ok, mode},
      do: call_server({:note_workspace_mode, group_id, mode}, 5_000, :ok),
      else: :ok
  end

  def get_peer(now_ms) do
    if table_ready?() do
      case :ets.lookup(@table, :bft_peer) do
        [{:bft_peer, expires_at, peer}] when now_ms < expires_at -> {:hit, peer}
        _ -> :miss
      end
    else
      :miss
    end
  end

  @doc """
  Serializes an immediate mode transition (`"cloud" | "cmft"`) inside the cache
  GenServer, incrementing monotonic `gen` and updating both `:cmft_groups` and
  `:last_known_cmft_groups`.
  """
  def apply_mode_change(group_id, mode) when is_binary(group_id) and mode in ["cloud", "cmft"] do
    call_server({:apply_mode_change, group_id, mode}, 5_000, :ok)
  end

  @doc """
  Single-flight refresh with bounded caller deadline `hot_timeout_ms`.
  The wait timer lives on the caller process (never on the cache GenServer) so
  a cancelled or dying caller never leaves a timer on the node-wide service.
  """
  def ensure_fresh(fetch_fn, ttl_ms, hot_timeout_ms)
      when is_function(fetch_fn, 0) and is_integer(ttl_ms) and is_integer(hot_timeout_ms) do
    caller = SystemsRuntime.Proc.self()
    waiter_ref = SystemsRuntime.Proc.make_ref()

    case call_server(
           {:join_refresh, fetch_fn, ttl_ms, hot_timeout_ms, caller, waiter_ref},
           5_000,
           {:error, :cft_unavailable}
         ) do
      {:waiting, ^waiter_ref} ->
        timer_ref =
          SystemsClock.send_after(caller, {:cmft_waiter_timeout, waiter_ref}, hot_timeout_ms)

        SystemsRuntime.Proc.receive do
          {:cmft_refresh_reply, ^waiter_ref, reply} ->
            if SystemsClock.cancel_timer(timer_ref) == false do
              SystemsRuntime.Proc.receive do
                {:cmft_waiter_timeout, ^waiter_ref} -> :ok
              end
            end

            reply

          {:cmft_waiter_timeout, ^waiter_ref} ->
            case call_server({:waiter_timed_out, waiter_ref}, 5_000, {:error, :timeout}) do
              :already_replied ->
                SystemsRuntime.Proc.receive do
                  {:cmft_refresh_reply, ^waiter_ref, reply} -> reply
                end

              reply ->
                reply
            end
        end

      other ->
        other
    end
  end

  def put_groups(expires_at, %MapSet{} = set) do
    call_server({:put_groups, expires_at, set}, 5_000, :ok)
  end

  def put_peer(expires_at, peer) do
    call_server({:put_peer, expires_at, peer}, 5_000, :ok)
  end

  def invalidate_peer do
    call_server(:invalidate_peer, 5_000, :ok)
  end

  def invalidate do
    call_server(:invalidate, 5_000, :ok)
  end

  def reset_all do
    call_server(:reset_all, 5_000, :ok)
  end

  defp call_server(message, timeout, fallback) do
    if SystemsRuntime.Proc.whereis(__MODULE__) != nil do
      SystemsRuntime.Server.call(__MODULE__, message, timeout)
    else
      fallback
    end
  catch
    :exit, _ -> fallback
  end

  # ── GenServer callbacks ────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    end

    subscribed? = subscribe_cmft_mode()

    if not subscribed? and subscribe_retry_enabled?() do
      SystemsClock.send_after(SystemsRuntime.Proc.self(), :retry_subscribe, @subscribe_retry_ms)
    end

    {:ok,
     %{
       gen: 0,
       refreshing?: false,
       refresh_ref: nil,
       refresh_pid: nil,
       refresh_monitor: nil,
       refresh_started_gen: nil,
       refresh_fetch_fn: nil,
       refresh_ttl_ms: 5_000,
       refresh_waiters: [],
       needs_refresh?: false,
       backoff_until_ms: nil,
       subscribed?: subscribed?
     }}
  end

  @impl true
  def handle_call({:apply_mode_change, group_id, mode}, _from, state) do
    state = ensure_subscribed(state)
    {:reply, :ok, do_apply_mode_change(state, group_id, mode)}
  end

  def handle_call({:put_groups, expires_at, %MapSet{} = set}, _from, state) do
    write_groups(expires_at, set)
    {:reply, :ok, %{state | gen: state.gen + 1, backoff_until_ms: nil}}
  end

  def handle_call({:put_peer, expires_at, peer}, _from, state) do
    if table_ready?(), do: :ets.insert(@table, {:bft_peer, expires_at, peer})
    {:reply, :ok, state}
  end

  def handle_call({:note_workspace_mode, group_id, mode}, _from, state) do
    if table_ready?(), do: :ets.insert(@table, {{:workspace_mode, group_id}, mode})
    {:reply, :ok, state}
  end

  def handle_call(:invalidate_peer, _from, state) do
    if table_ready?(), do: :ets.delete(@table, :bft_peer)
    {:reply, :ok, state}
  end

  def handle_call(:invalidate, _from, state) do
    if table_ready?() do
      :ets.delete(@table, :cmft_groups)
      :ets.delete(@table, :bft_peer)
    end

    state = cancel_refresh(state, {:error, :cft_unavailable})
    {:reply, :ok, %{state | gen: state.gen + 1, backoff_until_ms: nil, needs_refresh?: false}}
  end

  def handle_call(:reset_all, _from, state) do
    if table_ready?() do
      :ets.delete_all_objects(@table)
    end

    state = cancel_refresh(state, {:error, :cft_unavailable})
    {:reply, :ok, %{state | gen: state.gen + 1, backoff_until_ms: nil, needs_refresh?: false}}
  end

  def handle_call(
        {:join_refresh, fetch_fn, ttl_ms, hot_timeout_ms, caller, waiter_ref},
        _from,
        state
      ) do
    state = ensure_subscribed(state)
    now = SystemsClock.monotonic_time(:millisecond)

    cond do
      ttl_ms > 0 and match?({:hit, _}, get_groups(now)) ->
        {:hit, set} = get_groups(now)
        {:reply, {:ok, set}, state}

      in_backoff?(state.backoff_until_ms, now) ->
        case lookup_stale_groups() do
          {:ok, set} ->
            extend_groups_ttl(state.backoff_until_ms, set)
            {:reply, {:ok, set}, state}

          :none ->
            {:reply, {:error, :cft_unavailable}, state}
        end

      hot_timeout_ms <= 0 ->
        {reply, state} = enter_backoff(state, now, {:error, :cft_unavailable})
        {:reply, reply, state}

      true ->
        case ensure_refresh_running(state, fetch_fn, ttl_ms) do
          {:ok, state} ->
            waiter = %{ref: waiter_ref, pid: caller}

            {:reply, {:waiting, waiter_ref},
             %{state | refresh_waiters: [waiter | state.refresh_waiters]}}

          {:error, reason, state} ->
            {reply, state} = enter_backoff(state, now, {:error, reason})
            {:reply, reply, state}
        end
    end
  end

  def handle_call({:waiter_timed_out, waiter_ref}, _from, state) do
    case pop_waiter(state.refresh_waiters, waiter_ref) do
      {nil, _rest} ->
        {:reply, :already_replied, state}

      {_waiter, rest} ->
        now = SystemsClock.monotonic_time(:millisecond)
        {reply, state} = enter_backoff(%{state | refresh_waiters: rest}, now, {:error, :timeout})
        {:reply, reply, state}
    end
  end

  @impl true
  def handle_info({:cmft_mode_changed, group_id, mode}, state)
      when is_binary(group_id) and mode in ["cloud", "cmft"] do
    {:noreply, do_apply_mode_change(state, group_id, mode)}
  end

  def handle_info(:retry_subscribe, %{subscribed?: true} = state), do: {:noreply, state}

  def handle_info(:retry_subscribe, state) do
    if subscribe_cmft_mode() do
      {:noreply, %{state | subscribed?: true}}
    else
      if subscribe_retry_enabled?() do
        SystemsClock.send_after(SystemsRuntime.Proc.self(), :retry_subscribe, @subscribe_retry_ms)
      end

      {:noreply, state}
    end
  end

  def handle_info(
        {:cmft_refresh_done, ref, started_gen, ttl_ms, result},
        %{refresh_ref: ref} = state
      ) do
    if is_reference(state.refresh_monitor) do
      Process.demonitor(state.refresh_monitor, [:flush])
    end

    now = SystemsClock.monotonic_time(:millisecond)

    state = %{
      state
      | refreshing?: false,
        refresh_ref: nil,
        refresh_pid: nil,
        refresh_monitor: nil,
        refresh_started_gen: nil
    }

    case result do
      {:ok, %MapSet{} = group_set} ->
        if started_gen == state.gen do
          if ttl_ms > 0 do
            write_groups(now + ttl_ms, group_set)
          else
            write_last_known(group_set)
          end

          reply_all_waiters(state.refresh_waiters, {:ok, group_set})
          {:noreply, %{state | refresh_waiters: [], backoff_until_ms: nil, needs_refresh?: false}}
        else
          # A mode switch happened while this refresh was in flight: discard the
          # stale snapshot so it never overwrites ETS, and schedule a fresh fetch.
          state = %{state | needs_refresh?: false}

          case start_refresh(state, state.refresh_fetch_fn, ttl_ms) do
            {:ok, next_state} ->
              {:noreply, next_state}

            {:error, _reason, next_state} ->
              {:noreply, next_state}
          end
        end

      {:error, reason} ->
        {reply, state} = enter_backoff(state, now, {:error, reason})
        reply_all_waiters(state.refresh_waiters, reply)
        {:noreply, %{state | refresh_waiters: [], needs_refresh?: false}}

      _other ->
        {reply, state} = enter_backoff(state, now, {:error, :cft_unavailable})
        reply_all_waiters(state.refresh_waiters, reply)
        {:noreply, %{state | refresh_waiters: [], needs_refresh?: false}}
    end
  end

  def handle_info({:cmft_refresh_done, _stale_ref, _gen, _ttl, _result}, state) do
    {:noreply, state}
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, %{refresh_monitor: mon} = state) do
    now = SystemsClock.monotonic_time(:millisecond)

    state = %{
      state
      | refreshing?: false,
        refresh_ref: nil,
        refresh_pid: nil,
        refresh_monitor: nil,
        refresh_started_gen: nil
    }

    {reply, state} = enter_backoff(state, now, {:error, :cft_unavailable})
    reply_all_waiters(state.refresh_waiters, reply)
    {:noreply, %{state | refresh_waiters: [], needs_refresh?: false}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # ── Internal helpers ───────────────────────────────────────────────────

  defp do_apply_mode_change(state, group_id, mode) do
    if table_ready?() do
      update_set = fn set ->
        if mode == "cmft", do: MapSet.put(set, group_id), else: MapSet.delete(set, group_id)
      end

      case :ets.lookup(@table, :cmft_groups) do
        [{:cmft_groups, expires_at, %MapSet{} = set}] ->
          :ets.insert(@table, {:cmft_groups, expires_at, update_set.(set)})

        _ ->
          :ok
      end

      prev_known =
        case :ets.lookup(@table, :last_known_cmft_groups) do
          [{:last_known_cmft_groups, %MapSet{} = set}] -> set
          _ -> MapSet.new()
        end

      :ets.insert(@table, {:last_known_cmft_groups, update_set.(prev_known)})
    end

    %{state | gen: state.gen + 1, needs_refresh?: state.needs_refresh? or state.refreshing?}
  end

  defp ensure_refresh_running(%{refreshing?: true} = state, _fetch_fn, _ttl_ms),
    do: {:ok, state}

  defp ensure_refresh_running(state, fetch_fn, ttl_ms),
    do: start_refresh(state, fetch_fn, ttl_ms)

  defp start_refresh(state, fetch_fn, ttl_ms) when is_function(fetch_fn, 0) do
    case SystemsRuntime.Proc.whereis(Comma.TaskSupervisor) do
      sup when is_pid(sup) ->
        cache_pid = SystemsRuntime.Proc.self()
        ref = SystemsRuntime.Proc.make_ref()
        started_gen = state.gen

        runner = fn ->
          result =
            try do
              fetch_fn.()
            rescue
              _ -> {:error, :cft_unavailable}
            catch
              _, _ -> {:error, :cft_unavailable}
            end

          send(cache_pid, {:cmft_refresh_done, ref, started_gen, ttl_ms, result})
        end

        case SystemsRuntime.TaskSupervisor.start_child(Comma.TaskSupervisor, runner) do
          {:ok, pid} ->
            mon = Process.monitor(pid)

            {:ok,
             %{
               state
               | refreshing?: true,
                 refresh_ref: ref,
                 refresh_pid: pid,
                 refresh_monitor: mon,
                 refresh_started_gen: started_gen,
                 refresh_fetch_fn: fetch_fn,
                 refresh_ttl_ms: ttl_ms
             }}

          {:error, reason} ->
            {:error, reason, state}
        end

      _ ->
        {:error, :cft_unavailable, state}
    end
  end

  defp start_refresh(state, _fetch_fn, _ttl_ms), do: {:error, :cft_unavailable, state}

  defp cancel_refresh(state, reply) do
    if is_reference(state.refresh_monitor) do
      Process.demonitor(state.refresh_monitor, [:flush])
    end

    if is_pid(state.refresh_pid) and SystemsRuntime.Proc.whereis(Comma.TaskSupervisor) != nil do
      _ = SystemsRuntime.TaskSupervisor.terminate_child(Comma.TaskSupervisor, state.refresh_pid)
    end

    reply_all_waiters(state.refresh_waiters, reply)

    %{
      state
      | refreshing?: false,
        refresh_ref: nil,
        refresh_pid: nil,
        refresh_monitor: nil,
        refresh_started_gen: nil,
        refresh_waiters: []
    }
  end

  defp enter_backoff(state, now, error_reply) do
    target = now + backoff_ms()

    backoff_until =
      if is_integer(state.backoff_until_ms),
        do: max(state.backoff_until_ms, target),
        else: target

    next_state = %{state | backoff_until_ms: backoff_until}

    case lookup_stale_groups() do
      {:ok, set} ->
        extend_groups_ttl(backoff_until, set)
        {{:ok, set}, next_state}

      :none ->
        {error_reply, next_state}
    end
  end

  defp in_backoff?(backoff_until_ms, now) when is_integer(backoff_until_ms),
    do: now < backoff_until_ms

  defp in_backoff?(_, _now), do: false

  defp lookup_stale_groups do
    if table_ready?() do
      case :ets.lookup(@table, :cmft_groups) do
        [{:cmft_groups, _expires_at, %MapSet{} = set}] -> {:ok, set}
        _ -> :none
      end
    else
      :none
    end
  end

  defp extend_groups_ttl(expires_at, %MapSet{} = set) do
    if table_ready?() do
      :ets.insert(@table, {:cmft_groups, expires_at, set})
    end
  end

  defp write_groups(expires_at, %MapSet{} = set) do
    if table_ready?() do
      :ets.insert(@table, {:cmft_groups, expires_at, set})
      :ets.insert(@table, {:last_known_cmft_groups, set})
    end
  end

  defp write_last_known(%MapSet{} = set) do
    if table_ready?() do
      :ets.insert(@table, {:last_known_cmft_groups, set})
    end
  end

  defp reply_all_waiters(waiters, reply) do
    Enum.each(waiters, fn %{pid: pid, ref: ref} ->
      SystemsRuntime.Proc.send(pid, {:cmft_refresh_reply, ref, reply})
    end)
  end

  defp pop_waiter(waiters, target_ref) do
    case Enum.split_with(waiters, &(&1.ref == target_ref)) do
      {[waiter], rest} -> {waiter, rest}
      {[], rest} -> {nil, rest}
    end
  end

  defp backoff_ms do
    SystemsRuntime.get_env(:comma_core, :cmft_cache_backoff_ms, @default_backoff_ms)
  end

  defp subscribe_retry_enabled? do
    SystemsRuntime.get_env(:comma_core, :cmft_cache_subscribe_retry, true) == true
  end

  defp ensure_subscribed(%{subscribed?: true} = state), do: state

  defp ensure_subscribed(state) do
    if subscribe_cmft_mode() do
      %{state | subscribed?: true}
    else
      state
    end
  end

  defp subscribe_cmft_mode do
    if SystemsRuntime.Proc.whereis(Events.pubsub()) != nil do
      Events.subscribe(Events.cmft_mode_topic()) == :ok
    else
      false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end
end
