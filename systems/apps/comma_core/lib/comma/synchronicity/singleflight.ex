defmodule Comma.Synchronicity.Singleflight do
  @moduledoc """
  Zero-dependency in-process request coalescing for idempotent Synchronicity
  control-plane calls (`enroll_device` and `provision_workspace`).

  The GenServer only tracks in-flight keys and process monitors in memory; all
  network and database I/O runs in the caller's own process. Waiters block in
  `SystemsClock.vreceive` bounded by a single absolute `deadline_ms` (so
  virtual-clock tests never deadlock when the clock owner joins as a waiter),
  and crashed or timed-out callers (including callers whose `:join` call times
  out while the coordinator is busy) are cleaned up immediately. `invalidate/2`
  detaches any currently active flight so subsequent callers start a fresh
  control-plane call while existing waiters still receive the previous leader's
  completion.
  """

  require SystemsClock
  use GenServer

  @default_takeovers 1
  @default_timeout_ms 25_000

  @type outcome :: {:ok, term()} | :retry

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, :ok, name: name)
  end

  @doc """
  Coalesces concurrent calls sharing `key` onto a single execution of `fun`.
  `fun` may be arity 0 (`(-> result)`) or arity 1 (`(remaining_ms -> result)`),
  receiving the caller's exact remaining budget in milliseconds. Accepts either
  a server name/pid or keyword options (`:server`, `:timeout_ms`, `:deadline_ms`).
  Runs `fun` directly if the coordinator is not running or on a re-entrant call
  from the same leader process.
  """
  @spec run(term(), (-> result) | (pos_integer() -> result), GenServer.server() | keyword()) ::
          result | {:error, {:retryable, :singleflight_timeout | :singleflight_leader_crashed}}
        when result: term()
  def run(key, fun, server_or_opts \\ __MODULE__)
      when is_function(fun, 0) or is_function(fun, 1) do
    {server, deadline_ms} = resolve_server_and_deadline(server_or_opts)
    do_run(server, key, fun, @default_takeovers, deadline_ms)
  end

  @doc """
  Detaches the currently active in-flight leader for `key` (if any) so callers
  arriving afterwards initiate a fresh execution instead of coalescing onto the
  previous leader's result. Waiters already attached to the detached leader
  still receive its result or takeover signal cleanly.
  """
  @spec invalidate(term(), GenServer.server()) :: :ok
  def invalidate(key, server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:invalidate, key})
    end
  end

  defp resolve_server_and_deadline(server_or_opts) do
    if is_list(server_or_opts) do
      server = Keyword.get(server_or_opts, :server, __MODULE__)

      deadline_ms =
        case Keyword.get(server_or_opts, :deadline_ms) do
          ms when is_integer(ms) ->
            ms

          _ ->
            timeout_ms = Keyword.get(server_or_opts, :timeout_ms, @default_timeout_ms)
            SystemsClock.monotonic_time(:millisecond) + timeout_ms
        end

      {server, deadline_ms}
    else
      {server_or_opts, SystemsClock.monotonic_time(:millisecond) + @default_timeout_ms}
    end
  end

  defp remaining_ms(deadline_ms) do
    deadline_ms - SystemsClock.monotonic_time(:millisecond)
  end

  defp do_run(server, key, fun, takeovers_left, deadline_ms) do
    rem_ms = remaining_ms(deadline_ms)

    if rem_ms <= 0 do
      {:error, {:retryable, :singleflight_timeout}}
    else
      case GenServer.whereis(server) do
        nil ->
          invoke_fun(fun, deadline_ms)

        pid ->
          server_mon = Process.monitor(pid)
          req_ref = make_ref()

          join_result =
            try do
              SystemsClock.call(pid, {:join, key, self(), req_ref}, rem_ms)
            catch
              :exit, {:timeout, _} -> :call_timeout
              :exit, _ -> :server_down
            end

          case join_result do
            :call_timeout ->
              Process.demonitor(server_mon, [:flush])
              GenServer.cast(pid, {:cancel_join, key, req_ref})
              {:error, {:retryable, :singleflight_timeout}}

            :server_down ->
              Process.demonitor(server_mon, [:flush])
              invoke_fun(fun, deadline_ms)

            :bypass ->
              Process.demonitor(server_mon, [:flush])
              invoke_fun(fun, deadline_ms)

            {:leader, leader_mon} ->
              Process.demonitor(server_mon, [:flush])
              run_as_leader(pid, leader_mon, fun, deadline_ms)

            {:wait, leader_mon, wait_ref} ->
              await_leader(
                server,
                pid,
                key,
                leader_mon,
                fun,
                server_mon,
                wait_ref,
                takeovers_left,
                deadline_ms
              )
          end
      end
    end
  end

  defp run_as_leader(pid, leader_mon, fun, deadline_ms) do
    try do
      result = invoke_fun(fun, deadline_ms)
      complete(pid, leader_mon, {:ok, result})
      result
    catch
      kind, reason ->
        stack = __STACKTRACE__
        complete(pid, leader_mon, :retry)
        :erlang.raise(kind, reason, stack)
    end
  end

  defp invoke_fun(fun, deadline_ms) do
    rem_ms = remaining_ms(deadline_ms)

    cond do
      rem_ms <= 0 -> {:error, {:retryable, :singleflight_timeout}}
      is_function(fun, 0) -> fun.()
      is_function(fun, 1) -> fun.(rem_ms)
    end
  end

  defp complete(pid, leader_mon, outcome) do
    GenServer.cast(pid, {:complete, leader_mon, outcome})
  end

  defp await_leader(
         server,
         server_pid,
         key,
         leader_mon,
         fun,
         server_mon,
         wait_ref,
         takeovers_left,
         deadline_ms
       ) do
    rem_ms = remaining_ms(deadline_ms)

    if rem_ms <= 0 do
      Process.demonitor(server_mon, [:flush])
      GenServer.cast(server_pid, {:cancel_wait, leader_mon, wait_ref})
      {:error, {:retryable, :singleflight_timeout}}
    else
      SystemsClock.vreceive do
        {__MODULE__, ^wait_ref, {:ok, result}} ->
          Process.demonitor(server_mon, [:flush])
          result

        {__MODULE__, ^wait_ref, :retry} ->
          Process.demonitor(server_mon, [:flush])

          cond do
            takeovers_left <= 0 ->
              {:error, {:retryable, :singleflight_leader_crashed}}

            remaining_ms(deadline_ms) <= 0 ->
              {:error, {:retryable, :singleflight_timeout}}

            true ->
              do_run(server, key, fun, takeovers_left - 1, deadline_ms)
          end

        {:DOWN, ^server_mon, :process, _pid, _reason} ->
          invoke_fun(fun, deadline_ms)
      after
        rem_ms ->
          Process.demonitor(server_mon, [:flush])
          GenServer.cast(server_pid, {:cancel_wait, leader_mon, wait_ref})
          {:error, {:retryable, :singleflight_timeout}}
      end
    end
  end

  # ---- GenServer callbacks (in-memory coordination only, zero I/O) ----

  @impl true
  def init(:ok) do
    {:ok, %{active: %{}, flights: %{}, waiter_mons: %{}}}
  end

  @impl true
  def handle_call({:join, key, caller_pid, req_ref}, _from, state) do
    case Map.get(state.active, key) do
      nil ->
        start_leader_flight(state, key, caller_pid, req_ref)

      leader_mon ->
        case Map.get(state.flights, leader_mon) do
          %{leader_pid: ^caller_pid} ->
            {:reply, :bypass, state}

          %{} = flight ->
            waiter_mon = Process.monitor(caller_pid)
            updated_waiters = Map.put(flight.waiters, req_ref, {caller_pid, waiter_mon})
            updated_flight = %{flight | waiters: updated_waiters}

            next_state = %{
              state
              | flights: Map.put(state.flights, leader_mon, updated_flight),
                waiter_mons: Map.put(state.waiter_mons, waiter_mon, {leader_mon, req_ref})
            }

            {:reply, {:wait, leader_mon, req_ref}, next_state}

          nil ->
            start_leader_flight(state, key, caller_pid, req_ref)
        end
    end
  end

  @impl true
  def handle_cast({:invalidate, key}, state) do
    {:noreply, %{state | active: Map.delete(state.active, key)}}
  end

  def handle_cast({:complete, leader_mon, outcome}, state) do
    {:noreply, finish_flight(state, leader_mon, outcome)}
  end

  def handle_cast({:cancel_wait, leader_mon, wait_ref}, state) do
    {:noreply, drop_waiter(state, leader_mon, wait_ref)}
  end

  def handle_cast({:cancel_join, key, req_ref}, state) do
    next_state =
      case find_flight_by_req_ref(state, key, req_ref) do
        {:leader, leader_mon} ->
          finish_flight(state, leader_mon, :retry)

        {:waiter, leader_mon} ->
          drop_waiter(state, leader_mon, req_ref)

        :none ->
          state
      end

    {:noreply, next_state}
  end

  @impl true
  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    cond do
      Map.has_key?(state.flights, mon) ->
        {:noreply, finish_flight(state, mon, :retry)}

      Map.has_key?(state.waiter_mons, mon) ->
        {{leader_mon, wait_ref}, next_waiter_mons} = Map.pop!(state.waiter_mons, mon)
        next_flights = remove_waiter_ref(state.flights, leader_mon, wait_ref)
        {:noreply, %{state | flights: next_flights, waiter_mons: next_waiter_mons}}

      true ->
        {:noreply, state}
    end
  end

  defp start_leader_flight(state, key, caller_pid, req_ref) do
    mon = Process.monitor(caller_pid)

    flight = %{
      key: key,
      leader_pid: caller_pid,
      leader_mon: mon,
      leader_req_ref: req_ref,
      waiters: %{}
    }

    next_state = %{
      state
      | active: Map.put(state.active, key, mon),
        flights: Map.put(state.flights, mon, flight)
    }

    {:reply, {:leader, mon}, next_state}
  end

  defp finish_flight(state, leader_mon, outcome) do
    case Map.pop(state.flights, leader_mon) do
      {%{key: key, waiters: waiters}, next_flights} ->
        Process.demonitor(leader_mon, [:flush])
        next_waiter_mons = broadcast_and_cleanup(waiters, state.waiter_mons, outcome)

        next_active =
          if Map.get(state.active, key) == leader_mon,
            do: Map.delete(state.active, key),
            else: state.active

        %{
          state
          | active: next_active,
            flights: next_flights,
            waiter_mons: next_waiter_mons
        }

      {nil, _} ->
        state
    end
  end

  defp find_flight_by_req_ref(state, key, req_ref) do
    with leader_mon when is_reference(leader_mon) <- Map.get(state.active, key),
         %{} = flight <- Map.get(state.flights, leader_mon) do
      cond do
        flight.leader_req_ref == req_ref -> {:leader, leader_mon}
        Map.has_key?(flight.waiters, req_ref) -> {:waiter, leader_mon}
        true -> scan_flights_by_req_ref(state.flights, req_ref)
      end
    else
      _ -> scan_flights_by_req_ref(state.flights, req_ref)
    end
  end

  defp scan_flights_by_req_ref(flights, req_ref) do
    Enum.find_value(flights, :none, fn {leader_mon, flight} ->
      cond do
        flight.leader_req_ref == req_ref -> {:leader, leader_mon}
        Map.has_key?(flight.waiters, req_ref) -> {:waiter, leader_mon}
        true -> nil
      end
    end)
  end

  defp drop_waiter(state, leader_mon, wait_ref) do
    case Map.get(state.flights, leader_mon) do
      %{waiters: waiters} = flight ->
        case Map.pop(waiters, wait_ref) do
          {nil, _} ->
            state

          {{_waiter_pid, waiter_mon}, next_waiters} ->
            Process.demonitor(waiter_mon, [:flush])

            %{
              state
              | flights: Map.put(state.flights, leader_mon, %{flight | waiters: next_waiters}),
                waiter_mons: Map.delete(state.waiter_mons, waiter_mon)
            }
        end

      nil ->
        state
    end
  end

  defp remove_waiter_ref(flights, leader_mon, wait_ref) do
    case Map.get(flights, leader_mon) do
      %{waiters: waiters} = flight ->
        Map.put(flights, leader_mon, %{flight | waiters: Map.delete(waiters, wait_ref)})

      nil ->
        flights
    end
  end

  defp broadcast_and_cleanup(waiters, waiter_mons, outcome) do
    Enum.reduce(waiters, waiter_mons, fn {wait_ref, {waiter_pid, waiter_mon}}, mons_acc ->
      Process.demonitor(waiter_mon, [:flush])
      send(waiter_pid, {__MODULE__, wait_ref, outcome})
      Map.delete(mons_acc, waiter_mon)
    end)
  end
end
