defmodule SalixAgent.DirectScreenComputerUse do
  @moduledoc """
  Node-local exclusive lease tracker for `direct-screen` (physical-screen)
  Computer Use sessions owned by `InternalSessionActor` rounds.

  The application-owned ETS table holds:
  - `{{:tracked, agent_id, session_id}, %{active_leases: %{id => target}, pending_activations: %{id => target}}}`
    for O(1) quiescent checks and pre-call lease-ID snapshots (ordinary chats
    never touch this GenServer or scan ETS);
  - `{{:lease, lease_id}, persisted}` so a GenServer restart recovers active
    and closing leases (including live `in_flight` callers) without losing
    their original UUID `session_scope`;
  - `{{:pending_release, lease_id}, actor_pid}` bound to exact pre-captured
    lease IDs so shutdown/downtime release intents never touch future
    generations.

  Each pending activation pre-mints its own independent UUID (`next_lease_id`)
  before reconciling retired leases and reuses that exact UUID if minted, so
  concurrent `end` / `release_session` calls captured during reconcile always
  target the right generation without ever borrowing an old owner's ID.

  Capacity admission is isolated strictly per `{agent_id, target}` across all
  non-finalized leases (`:active`, `:closing`, `:pending_reconcile`, capped at
  `@max_leases_per_device` with zero silent eviction. A LiveControlSession
  requires exclusive use across all agents on this node).
  """

  use SystemsRuntime.Server
  require SystemsRuntime.Proc

  alias SalixAgent.InternalSessionActor

  @table __MODULE__
  @default_retry_backoff_ms [250, 1_000, 3_000, 10_000]
  @max_leases_per_device 8

  @type target :: %{device_id: String.t(), environment_id: String.t()}
  @type call_kind :: :activating | :end | :passive
  @type call_outcome :: :acquired | :not_started | :unknown | :ended
  @type lease_token :: {String.t(), reference()}

  @spec create_table() :: :ok
  def create_table do
    if SystemsRuntime.ETS.whereis(@table) == :undefined do
      _ =
        SystemsRuntime.ETS.new(@table, [
          :named_table,
          :public,
          :set,
          read_concurrency: true
        ])
    end

    :ok
  end

  def start_link(opts \\ []),
    do: SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)

  @spec session_tracked?(String.t(), String.t()) :: boolean()
  def session_tracked?(agent_id, session_id)
      when is_binary(agent_id) and agent_id != "" and is_binary(session_id) and session_id != "" do
    table_ready?() and SystemsRuntime.ETS.member(@table, {:tracked, agent_id, session_id})
  end

  def session_tracked?(_agent_id, _session_id), do: false

  @spec begin_call(String.t(), String.t(), target(), call_kind(), keyword()) ::
          {:ok, String.t(), lease_token() | nil}
          | {:ok, :deferred_to_drain | :already_closed}
          | {:reconcile_first, String.t(), lease_token()}
          | {:cancelled}
          | {:error, :tracker_unavailable | :session_closing | :reconcile_capacity_full}
  def begin_call(agent_id, session_id, target, kind, opts \\ [])

  def begin_call(
        agent_id,
        session_id,
        %{device_id: device_id, environment_id: environment_id} = target,
        :end,
        opts
      )
      when is_binary(agent_id) and agent_id != "" and is_binary(session_id) and session_id != "" and
             is_binary(device_id) and device_id != "" and is_binary(environment_id) and
             environment_id != "" do
    captured_ids = snapshot_tracked_lease_ids(agent_id, session_id, target)

    case SystemsRuntime.Proc.whereis(__MODULE__) do
      nil ->
        record_pending_release_ids(captured_ids, nil)
        CommaLog.log("direct_screen_tracker_unavailable", %{"kind" => "end"})
        {:error, :tracker_unavailable}

      _pid ->
        try do
          SystemsRuntime.Server.call(
            __MODULE__,
            {:begin_call, agent_id, session_id, target, :end, captured_ids, opts}
          )
        catch
          :exit, _ ->
            record_pending_release_ids(captured_ids, nil)
            CommaLog.log("direct_screen_tracker_unavailable", %{"kind" => "end"})
            {:error, :tracker_unavailable}
        end
    end
  end

  def begin_call(
        agent_id,
        session_id,
        %{device_id: device_id, environment_id: environment_id} = target,
        kind,
        opts
      )
      when is_binary(agent_id) and agent_id != "" and is_binary(session_id) and session_id != "" and
             is_binary(device_id) and device_id != "" and is_binary(environment_id) and
             environment_id != "" and kind in [:activating, :passive] do
    # Bind the current session actor PID before enqueuing so if the actor exits
    # while this call is queued, handle_begin_activating rejects it instead of
    # minting an unmonitored lease.
    opts =
      if kind == :activating and not Keyword.has_key?(opts, :actor_pid) do
        case lookup_actor_pid(agent_id, session_id) do
          pid when SystemsRuntime.Proc.is_process(pid) -> Keyword.put(opts, :actor_pid, pid)
          nil -> opts
        end
      else
        opts
      end

    case SystemsRuntime.Proc.whereis(__MODULE__) do
      nil ->
        CommaLog.log("direct_screen_tracker_unavailable", %{"kind" => to_string(kind)})
        {:error, :tracker_unavailable}

      _pid ->
        SystemsRuntime.Server.call(
          __MODULE__,
          {:begin_call, agent_id, session_id, target, kind, opts}
        )
    end
  catch
    :exit, _ ->
      CommaLog.log("direct_screen_tracker_unavailable", %{"kind" => to_string(kind)})
      {:error, :tracker_unavailable}
  end

  @spec finish_call(lease_token() | nil, call_outcome(), keyword()) :: :ok
  def finish_call(lease_token, outcome, opts \\ [])
  def finish_call(nil, _outcome, _opts), do: :ok

  def finish_call({lease_id, token}, outcome, opts)
      when is_binary(lease_id) and SystemsRuntime.Proc.is_ref(token) and
             outcome in [:acquired, :not_started, :unknown, :ended] do
    case SystemsRuntime.Proc.whereis(__MODULE__) do
      nil ->
        :ok

      _pid ->
        SystemsRuntime.Server.call(__MODULE__, {:finish_call, lease_id, token, outcome, opts})
    end
  catch
    :exit, _ -> :ok
  end

  def finish_call(_lease_token, _outcome, _opts), do: :ok

  @spec finish_reconcile_and_begin(lease_token() | nil, call_outcome(), keyword()) ::
          {:ok, String.t(), lease_token()}
          | {:reconcile_first, String.t(), lease_token()}
          | {:cancelled}
          | {:error,
             :reconcile_failed
             | :session_closing
             | :reconcile_capacity_full
             | :tracker_unavailable}
  def finish_reconcile_and_begin(lease_token, outcome, opts \\ [])

  def finish_reconcile_and_begin({lease_id, token}, outcome, opts)
      when is_binary(lease_id) and SystemsRuntime.Proc.is_ref(token) and
             outcome in [:acquired, :not_started, :unknown, :ended] do
    case SystemsRuntime.Proc.whereis(__MODULE__) do
      nil ->
        {:error, :tracker_unavailable}

      _pid ->
        SystemsRuntime.Server.call(
          __MODULE__,
          {:finish_reconcile_and_begin, lease_id, token, outcome, opts}
        )
    end
  catch
    :exit, _ -> {:error, :tracker_unavailable}
  end

  def finish_reconcile_and_begin(_lease_token, _outcome, _opts), do: {:error, :reconcile_failed}

  @spec active?(String.t(), String.t(), target()) :: boolean()
  def active?(agent_id, session_id, %{device_id: d, environment_id: e} = target)
      when is_binary(agent_id) and agent_id != "" and is_binary(session_id) and session_id != "" and
             is_binary(d) and d != "" and is_binary(e) and e != "" do
    if not session_tracked?(agent_id, session_id) do
      false
    else
      call_or_default({:active?, agent_id, session_id, target}, false)
    end
  end

  def active?(_agent_id, _session_id, _target), do: false

  @spec closing?(String.t(), String.t(), target()) :: boolean()
  def closing?(agent_id, session_id, %{device_id: d, environment_id: e} = target)
      when is_binary(agent_id) and agent_id != "" and is_binary(session_id) and session_id != "" and
             is_binary(d) and d != "" and is_binary(e) and e != "" do
    call_or_default({:closing?, agent_id, session_id, target}, false)
  end

  def closing?(_agent_id, _session_id, _target), do: false

  @spec pending_reconcile?(String.t(), String.t(), target()) :: boolean()
  def pending_reconcile?(agent_id, session_id, %{device_id: d, environment_id: e} = target)
      when is_binary(agent_id) and agent_id != "" and is_binary(session_id) and session_id != "" and
             is_binary(d) and d != "" and is_binary(e) and e != "" do
    call_or_default({:pending_reconcile?, agent_id, session_id, target}, false)
  end

  def pending_reconcile?(_agent_id, _session_id, _target), do: false

  @spec release_session(String.t(), String.t(), keyword()) :: :ok
  def release_session(agent_id, session_id, opts \\ [])

  def release_session(agent_id, session_id, opts)
      when is_binary(agent_id) and agent_id != "" and is_binary(session_id) and session_id != "" do
    captured_ids = snapshot_tracked_lease_ids(agent_id, session_id, nil)
    force? = Keyword.get(opts, :force, false)

    if not force? and MapSet.size(captured_ids) == 0 do
      :ok
    else
      lease_filter = if force? and MapSet.size(captured_ids) == 0, do: :all, else: captured_ids
      actor_pid = Keyword.get(opts, :actor_pid)

      case SystemsRuntime.Proc.whereis(__MODULE__) do
        nil ->
          record_pending_release_ids(captured_ids, actor_pid)
          :ok

        _pid ->
          try do
            SystemsRuntime.Server.call(
              __MODULE__,
              {:release_session, agent_id, session_id, lease_filter, opts}
            )
          catch
            :exit, _ ->
              record_pending_release_ids(captured_ids, actor_pid)
              :ok
          end
      end
    end
  end

  def release_session(_agent_id, _session_id, _opts), do: :ok

  defp snapshot_tracked_lease_ids(agent_id, session_id, target_filter) do
    if not table_ready?() do
      MapSet.new()
    else
      case SystemsRuntime.ETS.lookup(@table, {:tracked, agent_id, session_id}) do
        [
          {{:tracked, ^agent_id, ^session_id}, %{active_leases: active, pending_activations: pa}}
        ] ->
          active
          |> Map.merge(pa)
          |> Enum.reduce(MapSet.new(), fn {id, target}, acc ->
            if is_nil(target_filter) or target == target_filter,
              do: MapSet.put(acc, id),
              else: acc
          end)

        _ ->
          MapSet.new()
      end
    end
  end

  defp record_pending_release_ids(lease_ids, actor_pid) do
    if table_ready?() and MapSet.size(lease_ids) > 0 do
      id_list = MapSet.to_list(lease_ids)

      Enum.each(id_list, fn lease_id ->
        SystemsRuntime.ETS.insert(@table, {{:pending_release, lease_id}, actor_pid})
      end)

      if pid = SystemsRuntime.Proc.whereis(__MODULE__) do
        SystemsRuntime.Server.cast(pid, {:drain_pending_releases, id_list})
      end
    end

    :ok
  end

  @doc false
  def foreign_owner_error?(error) when is_binary(error) do
    String.contains?(error, "cannot stop its session") or
      String.contains?(error, "another session") or
      String.contains?(error, "another task")
  end

  def foreign_owner_error?(_), do: false

  defp call_or_default(msg, default) do
    case SystemsRuntime.Proc.whereis(__MODULE__) do
      nil -> default
      _pid -> SystemsRuntime.Server.call(__MODULE__, msg)
    end
  catch
    :exit, _ -> default
  end

  # The Station enforces the same exclusion across nodes. The owner is
  # the session process itself, so a dead owner cannot release a successor.
  def live_control(device, op) when op in [:open, :close] do
    SystemsRuntime.Server.call(__MODULE__, {:live_control, device, op})
  catch
    :exit, _ -> {:error, :tracker_unavailable}
  end

  # ---- Server callbacks ----

  @impl true
  def init(_opts) do
    create_table()
    {:ok, rebuild_state_from_ets()}
  end

  @impl true
  def handle_call({:live_control, id, op}, {pid, _}, state) do
    case {op, state.live[id]} do
      {:open, nil} when not is_map_key(state.device_leases, id) ->
        SystemsRuntime.ETS.insert(@table, {{:live, id}, pid})
        {:reply, :ok, monitor_live(state, id, pid)}

      {:close, {^pid, ref}} ->
        SystemsRuntime.Proc.demonitor(ref, [:flush])
        {:reply, :ok, drop_live(state, id, ref)}

      _ ->
        {:reply, {:error, :lease_lost}, state}
    end
  end

  def handle_call(
        {:begin_call, agent_id, session_id, target, :end, captured_ids, opts},
        {caller_pid, _tag},
        state
      ) do
    handle_begin_end(
      state,
      {agent_id, session_id, target},
      session_id,
      captured_ids,
      caller_pid,
      opts
    )
  end

  def handle_call(
        {:begin_call, agent_id, session_id, target, kind, opts},
        {caller_pid, _tag},
        state
      ) do
    key = {agent_id, session_id, target}

    case kind do
      :passive ->
        scope =
          case active_lease(state, key) do
            %{scope: existing_scope} -> existing_scope
            nil -> fallback_scope(session_id)
          end

        {:reply, {:ok, scope, nil}, state}

      :activating ->
        handle_begin_activating(state, key, agent_id, session_id, target, caller_pid, opts)
    end
  end

  def handle_call({:finish_call, lease_id, token, outcome, opts}, _from, state) do
    {:reply, :ok, consume_call_token(state, lease_id, token, outcome, opts)}
  end

  def handle_call(
        {:finish_reconcile_and_begin, lease_id, token, outcome, opts},
        {caller_pid, _tag},
        state
      ) do
    handle_finish_reconcile_and_begin(state, lease_id, token, outcome, caller_pid, opts)
  end

  def handle_call({:active?, agent_id, session_id, target}, _from, state) do
    result =
      case active_lease(state, {agent_id, session_id, target}) do
        %{acquired: true} -> true
        %{in_flight: in_flight} -> map_size(in_flight) > 0
        nil -> false
      end

    {:reply, result, state}
  end

  def handle_call({:closing?, agent_id, session_id, target}, _from, state) do
    {:reply, Map.has_key?(state.closing_by_target, {agent_id, session_id, target}), state}
  end

  def handle_call({:pending_reconcile?, agent_id, session_id, target}, _from, state) do
    result =
      match?(%{phase: :pending_reconcile}, closing_lease(state, {agent_id, session_id, target}))

    {:reply, result, state}
  end

  def handle_call({:release_session, agent_id, session_id, lease_filter, opts}, _from, state) do
    actor_pid_filter = Keyword.get(opts, :actor_pid)

    state =
      state
      |> cancel_pending_activations(agent_id, session_id, nil, actor_pid_filter, lease_filter)
      |> release_matching_leases(
        agent_id,
        session_id,
        fn lease ->
          (lease_filter == :all or MapSet.member?(lease_filter, lease.lease_id)) and
            (actor_pid_filter == nil or lease.actor_pid in [nil, actor_pid_filter])
        end,
        opts
      )

    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:drain_pending_releases, lease_ids}, state) when is_list(lease_ids) do
    {:noreply, drain_pending_release_ids(state, lease_ids)}
  end

  def handle_cast({:end_attempt_done, lease_id, attempt_ref, classification}, state) do
    case Map.get(state.leases, lease_id) do
      %{end_in_flight: %{attempt_ref: ^attempt_ref, monitor_ref: mon_ref}} = lease ->
        SystemsRuntime.Proc.demonitor(mon_ref, [:flush])
        state = update_in(state.caller_monitors, &Map.delete(&1, mon_ref))
        lease = %{lease | end_in_flight: nil}
        {:noreply, handle_end_classification(state, lease, classification, lease.release_opts)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_cast({:retry_end, lease_id, retry_ref}, state) do
    case Map.get(state.leases, lease_id) do
      %{
        phase: :closing,
        explicit_end: nil,
        end_in_flight: nil,
        in_flight: in_flight,
        retry_timer: %{retry_ref: ^retry_ref, monitor_ref: mon_ref}
      } = lease
      when map_size(in_flight) == 0 ->
        SystemsRuntime.Proc.demonitor(mon_ref, [:flush])
        state = update_in(state.caller_monitors, &Map.delete(&1, mon_ref))
        lease = %{lease | retry_timer: nil}
        {:noreply, start_end_attempt(state, lease, lease.release_opts)}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.pop(state.caller_monitors, ref) do
      {{:live, id}, _} ->
        {:noreply, drop_live(state, id, ref)}

      {{:call, lease_id, token}, caller_monitors} ->
        state = %{state | caller_monitors: caller_monitors}
        {:noreply, consume_call_token(state, lease_id, token, :unknown, [])}

      {{:explicit_end, lease_id, token}, caller_monitors} ->
        state = %{state | caller_monitors: caller_monitors}
        {:noreply, consume_call_token(state, lease_id, token, :unknown, [])}

      {{:end_task, lease_id, attempt_ref}, caller_monitors} ->
        state = %{state | caller_monitors: caller_monitors}

        state =
          case Map.get(state.leases, lease_id) do
            %{end_in_flight: %{attempt_ref: ^attempt_ref}} = lease ->
              schedule_end_retry(state, %{lease | end_in_flight: nil}, lease.release_opts)

            _ ->
              state
          end

        {:noreply, state}

      {{:retry_task, lease_id, retry_ref}, caller_monitors} ->
        state = %{state | caller_monitors: caller_monitors}

        state =
          case Map.get(state.leases, lease_id) do
            %{retry_timer: %{retry_ref: ^retry_ref}} = lease ->
              schedule_end_retry(state, %{lease | retry_timer: nil}, lease.release_opts)

            _ ->
              state
          end

        {:noreply, state}

      {nil, _caller_monitors} ->
        handle_actor_down(state, pid)
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp monitor_live(state, id, pid) do
    ref = SystemsRuntime.Proc.monitor(pid)
    state |> put_in([:live, id], {pid, ref}) |> put_in([:caller_monitors, ref], {:live, id})
  end

  defp drop_live(state, id, ref) do
    SystemsRuntime.ETS.delete(@table, {:live, id})

    %{
      state
      | live: Map.delete(state.live, id),
        caller_monitors: Map.delete(state.caller_monitors, ref)
    }
  end

  # ---- Begin / finish handlers ----

  defp handle_begin_activating(state, key, agent_id, session_id, target, caller_pid, opts) do
    actor_pid = resolve_actor_pid(agent_id, session_id, opts)

    cond do
      Map.has_key?(state.live, target.device_id) ->
        {:reply, {:error, :session_closing}, state}

      not SystemsRuntime.Proc.alive?(caller_pid) ->
        {:reply, {:cancelled}, state}

      SystemsRuntime.Proc.is_process(actor_pid) and not SystemsRuntime.Proc.alive?(actor_pid) ->
        {:reply, {:cancelled}, state}

      true ->
        # O(1) point lookup only for the existing active lease on this key (zero full-table scan).
        state =
          case active_lease(state, key) do
            %{lease_id: existing_id} -> drain_pending_release_ids(state, [existing_id])
            nil -> state
          end

        reserved_id = Keyword.get(opts, :reserved_lease_id)

        case Map.get(state.pending_activation_by_key, key) do
          existing_pa_id when not is_nil(existing_pa_id) and existing_pa_id != reserved_id ->
            {:reply, {:error, :session_closing}, state}

          _ ->
            do_handle_begin_activating(
              state,
              key,
              agent_id,
              session_id,
              target,
              actor_pid,
              caller_pid,
              opts,
              reserved_id
            )
        end
    end
  end

  defp do_handle_begin_activating(
         state,
         key,
         agent_id,
         session_id,
         target,
         actor_pid,
         caller_pid,
         opts,
         reserved_id
       ) do
    case closing_lease(state, key) do
      %{phase: :pending_reconcile, explicit_end: nil, end_in_flight: nil, in_flight: in_flight} =
          lease
      when map_size(in_flight) == 0 ->
        attach_reconcile_with_activation(
          state,
          lease,
          agent_id,
          session_id,
          target,
          caller_pid,
          opts
        )

      %{} ->
        {:reply, {:error, :session_closing}, state}

      nil ->
        state = maybe_retire_stale_actor_lease(state, key, actor_pid)

        if Map.has_key?(state.closing_by_target, key) do
          {:reply, {:error, :session_closing}, state}
        else
          case active_lease(state, key) do
            %{} = lease ->
              if not is_nil(reserved_id) and lease.lease_id != reserved_id do
                {:reply, {:error, :session_closing}, state}
              else
                state = maybe_monitor_actor(state, actor_pid, {agent_id, session_id})
                token = SystemsRuntime.Proc.make_ref()
                caller_ref = SystemsRuntime.Proc.monitor(caller_pid)
                caller_entry = %{caller_pid: caller_pid, monitor_ref: caller_ref}

                lease =
                  lease
                  |> attach_actor(actor_pid)
                  |> put_in([:in_flight, token], caller_entry)

                state =
                  state
                  |> put_lease(lease)
                  |> put_in([:caller_monitors, caller_ref], {:call, lease.lease_id, token})

                {:reply, {:ok, lease.scope, {lease.lease_id, token}}, state}
              end

            nil ->
              case find_reconcilable_device_lease(state, agent_id, target) do
                %{} = retired_lease ->
                  attach_reconcile_with_activation(
                    state,
                    retired_lease,
                    agent_id,
                    session_id,
                    target,
                    caller_pid,
                    opts
                  )

                nil ->
                  if reconcile_capacity_full?(state, agent_id, target) do
                    {:reply, {:error, :reconcile_capacity_full}, state}
                  else
                    state = maybe_monitor_actor(state, actor_pid, {agent_id, session_id})
                    token = SystemsRuntime.Proc.make_ref()
                    caller_ref = SystemsRuntime.Proc.monitor(caller_pid)
                    caller_entry = %{caller_pid: caller_pid, monitor_ref: caller_ref}

                    lease =
                      new_lease(
                        agent_id,
                        session_id,
                        target,
                        actor_pid,
                        token,
                        caller_entry,
                        reserved_id
                      )

                    state =
                      state
                      |> put_in([:active, key], lease.lease_id)
                      |> put_lease(lease)
                      |> add_device_lease(lease)
                      |> add_session_target({agent_id, session_id}, target)
                      |> put_in([:caller_monitors, caller_ref], {:call, lease.lease_id, token})

                    {:reply, {:ok, lease.scope, {lease.lease_id, token}}, state}
                  end
              end
          end
        end
    end
  end

  defp reconcile_capacity_full?(state, agent_id, target) do
    MapSet.size(Map.get(state.device_leases, {agent_id, target}, MapSet.new())) >=
      @max_leases_per_device
  end

  defp attach_reconcile_with_activation(
         state,
         lease,
         agent_id,
         session_id,
         target,
         caller_pid,
         opts
       ) do
    actor_pid = resolve_actor_pid(agent_id, session_id, opts)
    state = maybe_monitor_actor(state, actor_pid, {agent_id, session_id})

    next_lease_id =
      Keyword.get_lazy(opts, :reserved_lease_id, fn -> SystemsRuntime.Proc.uuid() end)

    pending_activation = %{
      lease_id: next_lease_id,
      agent_id: agent_id,
      session_id: session_id,
      target: target,
      actor_pid: actor_pid,
      caller_pid: caller_pid,
      cancelled: false
    }

    {state, lease, token} =
      attach_explicit_end(state, lease, caller_pid, opts, pending_activation)

    {:reply, {:reconcile_first, lease.scope, {lease.lease_id, token}}, state}
  end

  defp handle_finish_reconcile_and_begin(state, lease_id, token, outcome, caller_pid, opts) do
    case Map.get(state.leases, lease_id) do
      %{explicit_end: %{token: ^token, monitor_ref: mon_ref, pending_activation: pa}}
      when is_map(pa) ->
        # O(1) point check for any late :pending_release bound to this pre-minted next_lease_id.
        state = drain_pending_release_ids(state, [pa.lease_id])
        lease = Map.fetch!(state.leases, lease_id)
        pa = lease.explicit_end.pending_activation

        SystemsRuntime.Proc.demonitor(mon_ref, [:flush])

        state =
          state
          |> update_in([:caller_monitors], &Map.delete(&1, mon_ref))
          |> update_in([:pending_activation_owner], &Map.delete(&1, pa.lease_id))

        lease = %{lease | explicit_end: nil}
        pa_session_key = {pa.agent_id, pa.session_id}

        if outcome != :ended do
          state =
            state
            |> remove_pending_activation(pa_session_key, pa.lease_id)
            |> park_pending_reconcile(lease)

          {:reply, {:error, :reconcile_failed}, state}
        else
          # Keep `pa.lease_id` in `pending_activations_by_session` across the handoff so
          # external ETS readers continuously see the exact same pre-minted UUID with zero gap.
          state = finalize_closed_lease(state, lease)

          actor_dead? =
            SystemsRuntime.Proc.is_process(pa.actor_pid) and
              not SystemsRuntime.Proc.alive?(pa.actor_pid)

          caller_dead? = not SystemsRuntime.Proc.alive?(caller_pid)

          if pa.cancelled or actor_dead? or caller_dead? do
            state = remove_pending_activation(state, pa_session_key, pa.lease_id)
            {:reply, {:cancelled}, state}
          else
            next_key = {pa.agent_id, pa.session_id, pa.target}

            next_opts =
              opts
              |> Keyword.put_new(:actor_pid, pa.actor_pid)
              |> Keyword.put(:reserved_lease_id, pa.lease_id)

            {:reply, reply, next_state} =
              handle_begin_activating(
                state,
                next_key,
                pa.agent_id,
                pa.session_id,
                pa.target,
                caller_pid,
                next_opts
              )

            next_state =
              case reply do
                {:reconcile_first, _scope, _tok} -> next_state
                _ -> remove_pending_activation(next_state, pa_session_key, pa.lease_id)
              end

            {:reply, reply, next_state}
          end
        end

      _ ->
        {:reply, {:error, :reconcile_failed}, state}
    end
  end

  defp handle_begin_end(
         state,
         {agent_id, session_id, target} = key,
         session_id,
         captured_ids,
         caller_pid,
         opts
       ) do
    empty_capture? = MapSet.size(captured_ids) == 0
    pa_filter = if empty_capture?, do: :all, else: captured_ids

    {state, cancelled_reconcile?} =
      cancel_pending_activations_with_flag(state, agent_id, session_id, target, nil, pa_filter)

    case active_lease(state, key) do
      nil ->
        case closing_lease(state, key) do
          nil ->
            if cancelled_reconcile? do
              {:reply, {:ok, :deferred_to_drain}, state}
            else
              {:reply, {:ok, fallback_scope(session_id), nil}, state}
            end

          %{in_flight: in_flight, explicit_end: nil, end_in_flight: nil} = lease
          when map_size(in_flight) == 0 ->
            {state, lease} = cancel_retry_timer(state, lease)
            {state, lease, token} = attach_explicit_end(state, lease, caller_pid, opts, nil)
            {:reply, {:ok, lease.scope, {lease.lease_id, token}}, state}

          _busy_closing_lease ->
            {:reply, {:ok, :deferred_to_drain}, state}
        end

      lease ->
        if empty_capture? or MapSet.member?(captured_ids, lease.lease_id) do
          state = move_active_to_closing(state, key, lease, opts)
          lease = Map.fetch!(state.leases, lease.lease_id)

          if map_size(lease.in_flight) == 0 do
            {state, lease, token} = attach_explicit_end(state, lease, caller_pid, opts, nil)
            {:reply, {:ok, lease.scope, {lease.lease_id, token}}, state}
          else
            {:reply, {:ok, :deferred_to_drain}, state}
          end
        else
          # Active lease is a newer generation not present when this `end` call was invoked.
          {:reply, {:ok, :already_closed}, state}
        end
    end
  end

  defp attach_explicit_end(state, lease, caller_pid, opts, pending_activation) do
    token = SystemsRuntime.Proc.make_ref()
    caller_ref = SystemsRuntime.Proc.monitor(caller_pid)

    lease = %{
      lease
      | explicit_end: %{
          token: token,
          caller_pid: caller_pid,
          monitor_ref: caller_ref,
          pending_activation: pending_activation
        },
        release_opts: Keyword.merge(lease.release_opts, opts)
    }

    state =
      state
      |> put_lease(lease)
      |> put_in([:caller_monitors, caller_ref], {:explicit_end, lease.lease_id, token})
      |> maybe_add_pending_activation(pending_activation, lease.lease_id)

    {state, lease, token}
  end

  defp consume_call_token(state, lease_id, token, outcome, opts) do
    case Map.get(state.leases, lease_id) do
      nil ->
        state

      %{explicit_end: %{token: ^token, monitor_ref: mon_ref} = explicit} = lease ->
        SystemsRuntime.Proc.demonitor(mon_ref, [:flush])

        state =
          state
          |> update_in([:caller_monitors], &Map.delete(&1, mon_ref))
          |> maybe_remove_pending_activation(Map.get(explicit, :pending_activation))

        lease = %{lease | explicit_end: nil}
        merged_opts = Keyword.merge(lease.release_opts, opts)

        cond do
          outcome == :ended ->
            finalize_closed_lease(state, lease)

          lease.phase == :pending_reconcile ->
            park_pending_reconcile(state, lease)

          true ->
            schedule_end_retry(state, lease, merged_opts)
        end

      lease ->
        case Map.pop(lease.in_flight, token) do
          {nil, _in_flight} ->
            state

          {%{monitor_ref: mon_ref}, rest_in_flight} ->
            SystemsRuntime.Proc.demonitor(mon_ref, [:flush])
            state = update_in(state.caller_monitors, &Map.delete(&1, mon_ref))

            {acquired, confirmed_acquired} =
              case outcome do
                :acquired -> {true, true}
                :unknown -> {true, lease.confirmed_acquired}
                :not_started -> {lease.acquired, lease.confirmed_acquired}
                :ended -> {false, false}
              end

            lease = %{
              lease
              | in_flight: rest_in_flight,
                acquired: acquired,
                confirmed_acquired: confirmed_acquired
            }

            settle_finished_lease(state, lease, opts)
        end
    end
  end

  defp handle_actor_down(state, pid) do
    case Map.pop(state.actor_monitors, pid) do
      {nil, _monitors} ->
        {:noreply, state}

      {%{keys: session_keys}, monitors} ->
        state = %{state | actor_monitors: monitors}

        state =
          Enum.reduce(session_keys, state, fn {agent_id, session_id}, acc ->
            acc
            |> cancel_pending_activations(agent_id, session_id, nil, pid, :all)
            |> release_matching_leases(
              agent_id,
              session_id,
              fn lease -> lease.actor_pid == pid end,
              []
            )
          end)

        {:noreply, state}
    end
  end

  # ---- ETS persistence & restart recovery ----

  defp rebuild_state_from_ets do
    empty = %{
      active: %{},
      closing_by_target: %{},
      reconcile_by_device: %{},
      device_leases: %{},
      live: %{},
      session_targets: %{},
      pending_activations_by_session: %{},
      pending_activation_by_key: %{},
      pending_activation_owner: %{},
      leases: %{},
      actor_monitors: %{},
      caller_monitors: %{}
    }

    if not table_ready?() do
      empty
    else
      entries = SystemsRuntime.ETS.match_object(@table, {{:lease, :_}, :_})

      state =
        Enum.reduce(entries, empty, fn {{:lease, _id}, persisted}, acc ->
          recover_persisted_lease(acc, persisted)
        end)

      # Prune stale {:tracked, ...} keys only AFTER surviving active keys are rebuilt
      # so concurrent release_session/session_tracked? never observes a false gap.
      for {{:tracked, a, s}, _} <-
            SystemsRuntime.ETS.match_object(@table, {{:tracked, :_, :_}, :_}),
          not Map.has_key?(state.session_targets, {a, s}) do
        SystemsRuntime.ETS.delete(@table, {:tracked, a, s})
      end

      live = SystemsRuntime.ETS.match_object(@table, {{:live, :_}, :_})

      Enum.reduce(live, drain_all_pending_releases(state), fn {{:live, id}, pid}, acc ->
        monitor_live(acc, id, pid)
      end)
    end
  end

  defp drain_all_pending_releases(state) do
    if not table_ready?() do
      state
    else
      pending_releases = SystemsRuntime.ETS.match_object(@table, {{:pending_release, :_}, :_})
      apply_pending_releases(state, pending_releases)
    end
  end

  defp drain_pending_release_ids(state, lease_ids) do
    if not table_ready?() or lease_ids == [] do
      state
    else
      entries =
        Enum.flat_map(lease_ids, fn lease_id ->
          SystemsRuntime.ETS.lookup(@table, {:pending_release, lease_id})
        end)

      apply_pending_releases(state, entries)
    end
  end

  defp apply_pending_releases(state, pending_releases) do
    Enum.reduce(pending_releases, state, fn {{:pending_release, id} = pr_key, actor_pid_filter},
                                            acc ->
      case Map.get(acc.leases, id) do
        %{phase: :active} = lease ->
          next_acc =
            if actor_pid_filter == nil or lease.actor_pid in [nil, actor_pid_filter] do
              retire_lease(acc, {lease.agent_id, lease.session_id, lease.target}, lease, [])
            else
              acc
            end

          SystemsRuntime.ETS.delete(@table, pr_key)
          next_acc

        nil ->
          next_acc =
            case Map.get(acc.pending_activation_owner, id) do
              nil ->
                acc

              reconciled_id ->
                case Map.get(acc.leases, reconciled_id) do
                  %{
                    explicit_end:
                      %{pending_activation: %{lease_id: ^id, cancelled: false} = pa} = explicit
                  } = lease ->
                    if actor_pid_filter == nil or pa.actor_pid in [nil, actor_pid_filter] do
                      updated = %{
                        lease
                        | explicit_end: %{explicit | pending_activation: %{pa | cancelled: true}}
                      }

                      put_in(acc.leases[reconciled_id], updated)
                    else
                      acc
                    end

                  _ ->
                    acc
                end
            end

          SystemsRuntime.ETS.delete(@table, pr_key)
          next_acc

        _other ->
          SystemsRuntime.ETS.delete(@table, pr_key)
          acc
      end
    end)
  end

  defp recover_persisted_lease(state, persisted) do
    key = {persisted.agent_id, persisted.session_id, persisted.target}

    actor_alive? =
      SystemsRuntime.Proc.is_process(persisted.actor_pid) and
        SystemsRuntime.Proc.alive?(persisted.actor_pid)

    {state, recovered_in_flight} =
      Enum.reduce(Map.get(persisted, :in_flight, %{}), {state, %{}}, fn
        {tok, caller_pid}, {acc_state, acc_in_flight} ->
          if SystemsRuntime.Proc.is_process(caller_pid) and SystemsRuntime.Proc.alive?(caller_pid) do
            mon_ref = SystemsRuntime.Proc.monitor(caller_pid)

            acc_state =
              put_in(
                acc_state.caller_monitors[mon_ref],
                {:call, persisted.lease_id, tok}
              )

            {acc_state,
             Map.put(acc_in_flight, tok, %{caller_pid: caller_pid, monitor_ref: mon_ref})}
          else
            {acc_state, acc_in_flight}
          end
      end)

    base = %{
      lease_id: persisted.lease_id,
      scope: persisted.scope,
      agent_id: persisted.agent_id,
      session_id: persisted.session_id,
      target: persisted.target,
      actor_pid: persisted.actor_pid,
      # Conservative crash-recovery reconciliation: an in-flight activating call
      # may have started the remote session before the GenServer crashed.
      acquired: true,
      confirmed_acquired: Map.get(persisted, :confirmed_acquired, false),
      phase: persisted.phase,
      in_flight: recovered_in_flight,
      explicit_end: nil,
      end_in_flight: nil,
      end_attempts: 0,
      retry_timer: nil,
      release_opts: []
    }

    cond do
      persisted.phase == :active and actor_alive? ->
        state
        |> maybe_monitor_actor(persisted.actor_pid, {persisted.agent_id, persisted.session_id})
        |> put_in([:active, key], base.lease_id)
        |> put_lease(base)
        |> add_device_lease(base)
        |> add_session_target({persisted.agent_id, persisted.session_id}, persisted.target)

      persisted.phase == :closing and map_size(recovered_in_flight) > 0 ->
        state
        |> put_in([:closing_by_target, key], base.lease_id)
        |> put_lease(base)
        |> add_device_lease(base)

      true ->
        reconcile_lease = %{base | phase: :pending_reconcile}

        state
        |> put_in([:closing_by_target, key], reconcile_lease.lease_id)
        |> put_lease(reconcile_lease)
        |> add_device_lease(reconcile_lease)
        |> add_pending_reconcile_index(reconcile_lease)
    end
  end

  defp persist_lease(lease) do
    if table_ready?() do
      snapshot = %{
        lease_id: lease.lease_id,
        scope: lease.scope,
        agent_id: lease.agent_id,
        session_id: lease.session_id,
        target: lease.target,
        actor_pid: lease.actor_pid,
        acquired: lease.acquired,
        confirmed_acquired: lease.confirmed_acquired,
        phase: lease.phase,
        end_attempts: lease.end_attempts,
        in_flight: Map.new(lease.in_flight, fn {tok, %{caller_pid: pid}} -> {tok, pid} end)
      }

      SystemsRuntime.ETS.insert(@table, {{:lease, lease.lease_id}, snapshot})
    end

    :ok
  end

  defp delete_persisted_lease(lease_id) do
    if table_ready?(), do: SystemsRuntime.ETS.delete(@table, {:lease, lease_id})
    :ok
  end

  defp put_lease(state, lease) do
    persist_lease(lease)
    put_in(state.leases[lease.lease_id], lease)
  end

  # ---- Lease lifecycle helpers ----

  defp table_ready?, do: SystemsRuntime.ETS.whereis(@table) != :undefined
  defp fallback_scope(session_id), do: "direct-screen:#{session_id}"

  defp resolve_actor_pid(agent_id, session_id, opts) do
    case Keyword.fetch(opts, :actor_pid) do
      {:ok, pid} when SystemsRuntime.Proc.is_process(pid) -> pid
      {:ok, nil} -> nil
      :error -> lookup_actor_pid(agent_id, session_id)
    end
  end

  defp lookup_actor_pid(agent_id, session_id) do
    case SystemsRuntime.Registry.lookup(
           SalixAgent.Registry,
           InternalSessionActor.key(agent_id, session_id)
         ) do
      [{pid, _} | _] -> pid
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  catch
    :exit, _ -> nil
  end

  defp maybe_monitor_actor(state, pid, session_key) when SystemsRuntime.Proc.is_process(pid) do
    case Map.get(state.actor_monitors, pid) do
      nil ->
        ref = SystemsRuntime.Proc.monitor(pid)
        put_in(state.actor_monitors[pid], %{ref: ref, keys: MapSet.new([session_key])})

      %{keys: keys} = entry ->
        put_in(state.actor_monitors[pid], %{entry | keys: MapSet.put(keys, session_key)})
    end
  end

  defp maybe_monitor_actor(state, _pid, _session_key), do: state

  defp active_lease(state, key) do
    case Map.get(state.active, key) do
      nil -> nil
      lease_id -> Map.get(state.leases, lease_id)
    end
  end

  defp closing_lease(state, key) do
    case Map.get(state.closing_by_target, key) do
      nil -> nil
      lease_id -> Map.get(state.leases, lease_id)
    end
  end

  defp attach_actor(%{actor_pid: nil} = lease, pid) when SystemsRuntime.Proc.is_process(pid),
    do: %{lease | actor_pid: pid}

  defp attach_actor(lease, _pid), do: lease

  defp new_lease(agent_id, session_id, target, actor_pid, token, caller_entry, reserved_lease_id) do
    lease_id = reserved_lease_id || SystemsRuntime.Proc.uuid()

    %{
      lease_id: lease_id,
      scope: "direct-screen:#{session_id}:#{lease_id}",
      agent_id: agent_id,
      session_id: session_id,
      target: target,
      actor_pid: actor_pid,
      acquired: false,
      confirmed_acquired: false,
      phase: :active,
      in_flight: %{token => caller_entry},
      explicit_end: nil,
      end_in_flight: nil,
      end_attempts: 0,
      retry_timer: nil,
      release_opts: []
    }
  end

  defp maybe_retire_stale_actor_lease(state, key, actor_pid)
       when SystemsRuntime.Proc.is_process(actor_pid) do
    case active_lease(state, key) do
      %{actor_pid: old_pid} = lease
      when SystemsRuntime.Proc.is_process(old_pid) and old_pid != actor_pid ->
        retire_lease(state, key, lease, [])

      _ ->
        state
    end
  end

  defp maybe_retire_stale_actor_lease(state, _key, _actor_pid), do: state

  defp release_matching_leases(state, agent_id, session_id, predicate, opts) do
    targets = Map.get(state.session_targets, {agent_id, session_id}, MapSet.new())

    matching =
      for target <- targets,
          key = {agent_id, session_id, target},
          lease = active_lease(state, key),
          lease != nil and predicate.(lease) do
        {key, lease}
      end

    Enum.reduce(matching, state, fn {key, lease}, acc ->
      retire_lease(acc, key, lease, opts)
    end)
  end

  defp move_active_to_closing(state, key, lease, opts) do
    lease = %{lease | phase: :closing, release_opts: Keyword.merge(lease.release_opts, opts)}

    state
    |> detach_active_lease(key, lease)
    |> put_in([:closing_by_target, key], lease.lease_id)
    |> put_lease(lease)
  end

  defp retire_lease(state, key, lease, opts) do
    state = move_active_to_closing(state, key, lease, opts)
    lease = Map.fetch!(state.leases, lease.lease_id)

    if map_size(lease.in_flight) == 0 do
      if lease.acquired do
        start_end_attempt(state, lease, lease.release_opts)
      else
        finalize_closed_lease(state, lease)
      end
    else
      state
    end
  end

  defp settle_finished_lease(state, %{phase: :active, acquired: false} = lease, _opts) do
    if map_size(lease.in_flight) == 0 do
      key = {lease.agent_id, lease.session_id, lease.target}
      delete_persisted_lease(lease.lease_id)

      state
      |> detach_active_lease(key, lease)
      |> remove_device_lease(lease)
      |> update_in([:leases], &Map.delete(&1, lease.lease_id))
    else
      put_lease(state, lease)
    end
  end

  defp settle_finished_lease(state, %{phase: :active} = lease, _opts), do: put_lease(state, lease)

  defp settle_finished_lease(state, lease, opts) do
    if map_size(lease.in_flight) == 0 do
      merged_opts = Keyword.merge(lease.release_opts, opts)
      lease = %{lease | release_opts: merged_opts}

      if lease.acquired do
        start_end_attempt(state, lease, merged_opts)
      else
        finalize_closed_lease(state, lease)
      end
    else
      put_lease(state, lease)
    end
  end

  defp detach_active_lease(state, key, lease) do
    if Map.get(state.active, key) == lease.lease_id do
      state
      |> update_in([:active], &Map.delete(&1, key))
      |> remove_session_target({lease.agent_id, lease.session_id}, lease.target)
    else
      state
    end
  end

  defp add_session_target(state, session_key, target) do
    prev = Map.get(state.session_targets, session_key, MapSet.new())
    state = put_in(state.session_targets[session_key], MapSet.put(prev, target))
    sync_tracked_ets(state, session_key)
    state
  end

  defp remove_session_target(state, session_key, target) do
    case Map.get(state.session_targets, session_key) do
      nil ->
        state

      targets ->
        next = MapSet.delete(targets, target)

        state =
          if MapSet.size(next) == 0 do
            update_in(state.session_targets, &Map.delete(&1, session_key))
          else
            put_in(state.session_targets[session_key], next)
          end

        sync_tracked_ets(state, session_key)
        state
    end
  end

  defp maybe_add_pending_activation(state, nil, _reconciled_lease_id), do: state

  defp maybe_add_pending_activation(
         state,
         %{lease_id: pa_lease_id, agent_id: a, session_id: s, target: target},
         reconciled_lease_id
       ) do
    session_key = {a, s}
    prev = Map.get(state.pending_activations_by_session, session_key, %{})

    state =
      state
      |> put_in(
        [:pending_activations_by_session, session_key],
        Map.put(prev, pa_lease_id, target)
      )
      |> put_in([:pending_activation_by_key, {a, s, target}], pa_lease_id)
      |> put_in([:pending_activation_owner, pa_lease_id], reconciled_lease_id)

    sync_tracked_ets(state, session_key)
    state
  end

  defp maybe_remove_pending_activation(state, nil), do: state

  defp maybe_remove_pending_activation(state, %{lease_id: pa_lease_id, agent_id: a, session_id: s}) do
    state
    |> update_in([:pending_activation_owner], &Map.delete(&1, pa_lease_id))
    |> remove_pending_activation({a, s}, pa_lease_id)
  end

  defp remove_pending_activation(state, {a, s} = session_key, pa_lease_id) do
    case Map.get(state.pending_activations_by_session, session_key) do
      nil ->
        state

      entries ->
        {removed_target, next} = Map.pop(entries, pa_lease_id)

        state =
          if map_size(next) == 0 do
            update_in(state.pending_activations_by_session, &Map.delete(&1, session_key))
          else
            put_in(state.pending_activations_by_session[session_key], next)
          end

        state =
          if not is_nil(removed_target) and
               Map.get(state.pending_activation_by_key, {a, s, removed_target}) == pa_lease_id do
            update_in(state.pending_activation_by_key, &Map.delete(&1, {a, s, removed_target}))
          else
            state
          end

        sync_tracked_ets(state, session_key)
        state
    end
  end

  defp sync_tracked_ets(state, {agent_id, session_id} = session_key) do
    if table_ready?() do
      active_leases =
        for target <- Map.get(state.session_targets, session_key, MapSet.new()),
            lease_id = Map.get(state.active, {agent_id, session_id, target}),
            lease_id != nil,
            into: %{} do
          {lease_id, target}
        end

      pending_activations =
        Map.get(state.pending_activations_by_session, session_key, %{})

      if map_size(active_leases) == 0 and map_size(pending_activations) == 0 do
        SystemsRuntime.ETS.delete(@table, {:tracked, agent_id, session_id})
      else
        SystemsRuntime.ETS.insert(
          @table,
          {{:tracked, agent_id, session_id},
           %{active_leases: active_leases, pending_activations: pending_activations}}
        )
      end
    end

    :ok
  end

  defp cancel_pending_activations(
         state,
         agent_id,
         session_id,
         target_or_nil,
         actor_pid_filter,
         lease_filter
       ) do
    {state, _cancelled?} =
      cancel_pending_activations_with_flag(
        state,
        agent_id,
        session_id,
        target_or_nil,
        actor_pid_filter,
        lease_filter
      )

    state
  end

  defp cancel_pending_activations_with_flag(
         state,
         agent_id,
         session_id,
         target_or_nil,
         actor_pid_filter,
         lease_filter
       ) do
    entries = Map.get(state.pending_activations_by_session, {agent_id, session_id}, %{})

    Enum.reduce(entries, {state, false}, fn {pa_lease_id, pa_target}, {acc_state, acc_flag} ->
      if (lease_filter != :all and not MapSet.member?(lease_filter, pa_lease_id)) or
           (target_or_nil != nil and pa_target != target_or_nil) do
        {acc_state, acc_flag}
      else
        case Map.get(acc_state.pending_activation_owner, pa_lease_id) do
          nil ->
            {acc_state, acc_flag}

          reconciled_id ->
            case Map.get(acc_state.leases, reconciled_id) do
              %{
                explicit_end:
                  %{
                    pending_activation:
                      %{
                        lease_id: ^pa_lease_id,
                        agent_id: ^agent_id,
                        session_id: ^session_id,
                        actor_pid: pa_actor,
                        cancelled: false
                      } = pa
                  } = explicit
              } = lease
              when actor_pid_filter == nil or pa_actor in [nil, actor_pid_filter] ->
                updated_lease = %{
                  lease
                  | explicit_end: %{explicit | pending_activation: %{pa | cancelled: true}}
                }

                {put_in(acc_state.leases[reconciled_id], updated_lease), true}

              _ ->
                {acc_state, acc_flag}
            end
        end
      end
    end)
  end

  # Index both the per-agent capacity bucket and the physical screen.
  defp add_device_lease(state, lease), do: index_lease(state, lease, &MapSet.put/2)
  defp remove_device_lease(state, lease), do: index_lease(state, lease, &MapSet.delete/2)

  defp index_lease(state, lease, change) do
    keys = [{lease.agent_id, lease.target}, lease.target.device_id]

    Enum.reduce(keys, state, fn key, acc ->
      ids = change.(Map.get(acc.device_leases, key, MapSet.new()), lease.lease_id)

      if MapSet.size(ids) == 0,
        do: update_in(acc.device_leases, &Map.delete(&1, key)),
        else: put_in(acc.device_leases[key], ids)
    end)
  end

  defp find_reconcilable_device_lease(state, agent_id, target) do
    state.reconcile_by_device
    |> Map.get({agent_id, target}, [])
    |> Enum.find_value(fn lease_id ->
      case Map.get(state.leases, lease_id) do
        %{phase: :pending_reconcile, explicit_end: nil, end_in_flight: nil, in_flight: in_flight} =
            lease
        when map_size(in_flight) == 0 ->
          lease

        _ ->
          nil
      end
    end)
  end

  defp add_pending_reconcile_index(state, lease) do
    dev_key = {lease.agent_id, lease.target}
    dev_ids = Map.get(state.reconcile_by_device, dev_key, [])

    dev_ids =
      if lease.lease_id in dev_ids, do: dev_ids, else: dev_ids ++ [lease.lease_id]

    put_in(state.reconcile_by_device[dev_key], dev_ids)
  end

  defp remove_pending_reconcile_index(state, lease) do
    dev_key = {lease.agent_id, lease.target}

    case Map.get(state.reconcile_by_device, dev_key) do
      nil ->
        state

      ids ->
        case List.delete(ids, lease.lease_id) do
          [] -> update_in(state.reconcile_by_device, &Map.delete(&1, dev_key))
          rest -> put_in(state.reconcile_by_device[dev_key], rest)
        end
    end
  end

  # ---- End dispatch, bounded retry & pending_reconcile ----

  defp start_end_attempt(state, lease, opts) do
    {state, lease} = cancel_retry_timer(state, lease)
    lease = %{lease | release_opts: opts}
    dispatch_fun = Keyword.get(opts, :dispatch, &default_dispatch/3)
    async? = Keyword.get(opts, :async, true)

    payload = %{
      "environment" => lease.target.environment_id,
      "action" => "end",
      "session_scope" => lease.scope
    }

    if async? do
      attempt_ref = SystemsRuntime.Proc.make_ref()
      server = SystemsRuntime.Proc.self()

      started =
        try do
          SystemsRuntime.TaskSupervisor.start_child(SalixAgent.TaskSup, fn ->
            classification =
              run_end_dispatch(dispatch_fun, lease.agent_id, lease.target, payload)

            SystemsRuntime.Server.cast(
              server,
              {:end_attempt_done, lease.lease_id, attempt_ref, classification}
            )
          end)
        rescue
          _ -> {:error, :task_sup_unavailable}
        catch
          _, _ -> {:error, :task_sup_unavailable}
        end

      case started do
        {:ok, task_pid} ->
          mon_ref = SystemsRuntime.Proc.monitor(task_pid)
          lease = %{lease | end_in_flight: %{attempt_ref: attempt_ref, monitor_ref: mon_ref}}

          state
          |> put_lease(lease)
          |> put_in([:caller_monitors, mon_ref], {:end_task, lease.lease_id, attempt_ref})

        _ ->
          schedule_end_retry(state, lease, opts)
      end
    else
      classification = run_end_dispatch(dispatch_fun, lease.agent_id, lease.target, payload)
      handle_end_classification(state, lease, classification, opts)
    end
  end

  defp run_end_dispatch(dispatch_fun, agent_id, target, payload) do
    case dispatch_fun.(agent_id, target, payload) do
      {:ok, %{"ok" => true}} ->
        :confirmed_closed

      {:ok, %{"ok" => false, "error" => err}} ->
        if foreign_owner_error?(err), do: :confirmed_closed, else: :retryable

      _ ->
        :retryable
    end
  rescue
    _ -> :retryable
  catch
    _, _ -> :retryable
  end

  defp handle_end_classification(state, lease, :confirmed_closed, _opts),
    do: finalize_closed_lease(state, lease)

  defp handle_end_classification(state, lease, :retryable, opts),
    do: schedule_end_retry(state, lease, opts)

  defp schedule_end_retry(state, lease, opts) do
    schedule = Keyword.get(opts, :retry_backoff_ms, @default_retry_backoff_ms)
    attempt = lease.end_attempts

    case Enum.at(schedule, attempt) do
      delay_ms when is_integer(delay_ms) and delay_ms >= 0 ->
        {state, lease} = cancel_retry_timer(state, lease)
        retry_ref = SystemsRuntime.Proc.make_ref()
        server = SystemsRuntime.Proc.self()

        started =
          try do
            SystemsRuntime.TaskSupervisor.start_child(SalixAgent.TaskSup, fn ->
              SystemsClock.sleep(delay_ms)
              SystemsRuntime.Server.cast(server, {:retry_end, lease.lease_id, retry_ref})
            end)
          rescue
            _ -> {:error, :task_sup_unavailable}
          catch
            _, _ -> {:error, :task_sup_unavailable}
          end

        case started do
          {:ok, retry_pid} ->
            mon_ref = SystemsRuntime.Proc.monitor(retry_pid)

            lease = %{
              lease
              | end_attempts: attempt + 1,
                retry_timer: %{retry_ref: retry_ref, pid: retry_pid, monitor_ref: mon_ref},
                release_opts: opts
            }

            state
            |> put_lease(lease)
            |> put_in([:caller_monitors, mon_ref], {:retry_task, lease.lease_id, retry_ref})

          _ ->
            park_pending_reconcile(state, lease)
        end

      nil ->
        park_pending_reconcile(state, lease)
    end
  end

  defp park_pending_reconcile(state, lease) do
    {state, lease} = cancel_retry_timer(state, lease)

    CommaLog.log("direct_screen_end_deferred_to_reconcile", %{
      "attempts" => lease.end_attempts
    })

    lease = %{
      lease
      | phase: :pending_reconcile,
        end_attempts: 0,
        end_in_flight: nil,
        explicit_end: nil
    }

    state
    |> put_lease(lease)
    |> add_pending_reconcile_index(lease)
  end

  defp finalize_closed_lease(state, lease) do
    {state, lease} = cancel_retry_timer(state, lease)
    delete_persisted_lease(lease.lease_id)
    key = {lease.agent_id, lease.session_id, lease.target}

    state =
      if Map.get(state.closing_by_target, key) == lease.lease_id do
        update_in(state.closing_by_target, &Map.delete(&1, key))
      else
        state
      end

    state
    |> remove_pending_reconcile_index(lease)
    |> remove_device_lease(lease)
    |> update_in([:leases], &Map.delete(&1, lease.lease_id))
  end

  defp cancel_retry_timer(state, %{retry_timer: nil} = lease), do: {state, lease}

  defp cancel_retry_timer(state, %{retry_timer: %{pid: retry_pid, monitor_ref: mon_ref}} = lease) do
    SystemsRuntime.Proc.demonitor(mon_ref, [:flush])
    state = update_in(state.caller_monitors, &Map.delete(&1, mon_ref))

    try do
      _ = SystemsRuntime.TaskSupervisor.terminate_child(SalixAgent.TaskSup, retry_pid)
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    {state, %{lease | retry_timer: nil}}
  end

  defp default_dispatch(agent_id, target, payload) do
    SalixAgent.EnvDispatch.computer_use(agent_id, target, payload)
  end
end
