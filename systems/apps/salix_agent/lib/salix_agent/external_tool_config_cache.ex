defmodule SalixAgent.ExternalToolConfigCache do
  @moduledoc """
  Bounded, single-flight ETS cache of static agent/group base inputs for
  external tool calls (`SalixAgent.ExternalToolCall` / `CommaWeb.StationMcp`).

  Only static agent/group DB/IO inputs are cached per `{agent_id, role}`:
  `round_group`, `group_flags`, `mcp_snapshot`, and (for non-Worker roles)
  static `im_snapshot`.

  `plugin_projection` is intentionally not cached here so
  `Salix.Control.PluginCatalogCache` remains the sole source of truth for
  plugin freshness. Tool Disclosure is never pre-cached and is always
  materialized live per request with the live `session_id`, `trusted_origins`,
  Task-delegated grants, triage/meeting scopes, `disabled_tools`, and
  `inspector_policy`.

  Entries are keyed by `{agent_id, role}` and validated against the 3-tuple
  `{tenant_id, group_id, purpose}`. TTL is measured from build start, and
  builds whose TTL expires before completion are never published to ETS.
  Concurrent builds (active and stale, including `ttl_ms: 0` uncached builds)
  are strictly bounded by `max_in_flight/0` under
  `SalixAgent.ExternalToolConfigCache.TaskSup` (paired with this server under
  a `:rest_for_one` supervisor).

  Degraded or failed snapshots (`mcp_status != :ok`, or for non-Workers
  `im_status != :ok` / unknown IM providers, or build errors) are never
  inserted into the cache.
  """

  use SystemsRuntime.Server

  @table __MODULE__
  @task_sup __MODULE__.TaskSup
  @default_ttl_ms 15_000
  @default_max_entries 512
  @default_max_in_flight 64
  @default_wait_timeout_ms 17_000
  @default_build_timeout_ms 15_000

  def start_link(opts \\ []) do
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns a fresh cached base snapshot for `{agent_id, role}` matching
  `control_record` (`tenant_id`, `group_id`, `purpose`), or runs `build_fn`
  single-flight across concurrent callers within the bounded build pool.

  `build_fn` must return `{:ok, snapshot, cacheable?}` or `{:error, reason}`.
  """
  @spec get_or_build(
          String.t(),
          String.t() | nil,
          map(),
          (-> {:ok, map(), boolean()} | {:error, term()}),
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def get_or_build(agent_id, role, control_record, build_fn, opts \\ [])
      when is_binary(agent_id) and is_map(control_record) and is_function(build_fn, 0) and
             is_list(opts) do
    key = {agent_id, role}
    ttl_ms = Keyword.get(opts, :ttl_ms, ttl_ms())
    build_timeout_ms = Keyword.get(opts, :build_timeout_ms, build_timeout_ms())
    now = now_ms()

    if ttl_ms > 0 do
      sig = control_signature(control_record)

      case lookup_fresh(key, sig, now) do
        {:hit, snapshot} ->
          {:ok, snapshot}

        :miss ->
          join_or_build(key, control_record, build_fn, ttl_ms, build_timeout_ms, opts)
      end
    else
      join_or_build(key, control_record, build_fn, 0, build_timeout_ms, opts)
    end
  end

  @doc "Invalidates all cached entries and in-flight builds for `agent_id`."
  @spec discard(String.t()) :: :ok
  def discard(agent_id) when is_binary(agent_id) do
    call_server({:discard, agent_id}, 5_000, :ok)
  end

  @doc "Clears all cached entries (for tests)."
  @spec clear() :: :ok
  def clear do
    call_server(:clear, 5_000, :ok)
  end

  @doc false
  def size do
    if table_ready?() do
      SystemsRuntime.ETS.info(@table, :size) || 0
    else
      0
    end
  rescue
    ArgumentError -> 0
  end

  # ── Caller-side single-flight wait ──────────────────────────────────────

  defp join_or_build(key, control_record, build_fn, ttl_ms, build_timeout_ms, opts) do
    wait_timeout_ms = Keyword.get(opts, :timeout_ms, @default_wait_timeout_ms)
    obs_context = SystemsObservability.Context.capture()

    if SystemsRuntime.Proc.whereis(__MODULE__) != nil do
      try do
        SystemsRuntime.Server.call(
          __MODULE__,
          {:get_or_start, key, control_record, build_fn, ttl_ms, build_timeout_ms, obs_context},
          wait_timeout_ms
        )
      catch
        :exit, {:timeout, _} -> {:error, :external_tool_config_timeout}
        :exit, _ -> {:error, :external_tool_config_unavailable}
      end
    else
      {:error, :external_tool_config_unavailable}
    end
  end

  defp lookup_fresh(key, sig, now) do
    if table_ready?() do
      case SystemsRuntime.ETS.lookup(@table, key) do
        [{^key, expires_at, ^sig, snapshot}] when is_integer(expires_at) and now < expires_at ->
          {:hit, snapshot}

        _ ->
          :miss
      end
    else
      :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp table_ready?, do: SystemsRuntime.ETS.whereis(@table) != :undefined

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
    if SystemsRuntime.ETS.whereis(@table) == :undefined do
      SystemsRuntime.ETS.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    end

    {:ok, %{in_flight: %{}, stale_flights: %{}}}
  end

  @impl true
  def handle_call(
        {:get_or_start, key, control_record, build_fn, ttl_ms, build_timeout_ms, obs_context},
        from,
        state
      ) do
    now = now_ms()
    sig = control_signature(control_record)

    if ttl_ms <= 0 do
      if at_capacity?(state) do
        {:reply, {:error, :external_tool_config_overloaded}, state}
      else
        case start_build(key, sig, build_fn, 0, build_timeout_ms, obs_context, from, now) do
          {:ok, flight} ->
            {:noreply, %{state | stale_flights: Map.put(state.stale_flights, flight.ref, flight)}}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
      end
    else
      case lookup_fresh(key, sig, now) do
        {:hit, snapshot} ->
          {:reply, {:ok, snapshot}, state}

        :miss ->
          case Map.get(state.in_flight, key) do
            %{control_signature: ^sig} = flight ->
              updated = %{flight | waiters: [from | flight.waiters]}
              {:noreply, %{state | in_flight: Map.put(state.in_flight, key, updated)}}

            other ->
              state = move_to_stale(state, key, other)

              if at_capacity?(state) do
                {:reply, {:error, :external_tool_config_overloaded}, state}
              else
                case start_build(
                       key,
                       sig,
                       build_fn,
                       ttl_ms,
                       build_timeout_ms,
                       obs_context,
                       from,
                       now
                     ) do
                  {:ok, flight} ->
                    {:noreply, %{state | in_flight: Map.put(state.in_flight, key, flight)}}

                  {:error, reason} ->
                    {:reply, {:error, reason}, state}
                end
              end
          end
      end
    end
  end

  def handle_call({:discard, agent_id}, _from, state) do
    if table_ready?() do
      SystemsRuntime.ETS.match_delete(@table, {{agent_id, :_}, :_, :_, :_})
    end

    {:reply, :ok, stale_matching(state, fn {{aid, _role}, _flight} -> aid == agent_id end)}
  end

  def handle_call(:clear, _from, state) do
    if table_ready?() do
      SystemsRuntime.ETS.delete_all_objects(@table)
    end

    {:reply, :ok, stale_matching(state, fn _ -> true end)}
  end

  @impl true
  def handle_info({:build_done, key, ref, result}, state) do
    case Map.get(state.in_flight, key) do
      %{ref: ^ref} = flight ->
        demonitor(flight.monitor)

        reply =
          case result do
            {:ok, snapshot, true} ->
              if flight.ttl_ms > 0 and now_ms() < flight.expires_at do
                put_bounded(key, flight.expires_at, flight.control_signature, snapshot)
              end

              {:ok, snapshot}

            {:ok, snapshot, false} ->
              {:ok, snapshot}

            {:error, _} = error ->
              error

            other ->
              {:error, {:unexpected_cache_result, other}}
          end

        reply_waiters(flight.waiters, reply)
        {:noreply, %{state | in_flight: Map.delete(state.in_flight, key)}}

      _other ->
        case Map.pop(state.stale_flights, ref) do
          {nil, _stale} ->
            {:noreply, state}

          {flight, rest_stale} ->
            demonitor(flight.monitor)
            reply_waiters(flight.waiters, unwrap_stale_result(result))
            {:noreply, %{state | stale_flights: rest_stale}}
        end
    end
  end

  def handle_info({:DOWN, mon, :process, _pid, reason}, state) do
    reply = {:error, {:cache_build_exit, reason}}

    case Enum.find(state.in_flight, fn {_key, flight} -> flight.monitor == mon end) do
      {key, flight} ->
        reply_waiters(flight.waiters, reply)
        {:noreply, %{state | in_flight: Map.delete(state.in_flight, key)}}

      nil ->
        case Enum.find(state.stale_flights, fn {_ref, flight} -> flight.monitor == mon end) do
          {ref, flight} ->
            reply_waiters(flight.waiters, reply)
            {:noreply, %{state | stale_flights: Map.delete(state.stale_flights, ref)}}

          nil ->
            {:noreply, state}
        end
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # ── Internal helpers ───────────────────────────────────────────────────

  defp start_build(key, sig, build_fn, ttl_ms, build_timeout_ms, obs_context, from, started_at) do
    case available_task_sup() do
      nil ->
        {:error, :external_tool_config_unavailable}

      task_sup ->
        server_pid = SystemsRuntime.Proc.self()
        ref = SystemsRuntime.Proc.make_ref()

        # Run in a fresh ReadScope (never inheriting a caller's request-local scope)
        # so stale caller reads can never leak into the shared ETS snapshot.
        # The deadline lives on this ephemeral task (never on the node-wide cache
        # GenServer) so a stuck build is brutally killed and the key unblocks.
        runner = fn ->
          build_task =
            SystemsRuntime.TaskSupervisor.async_nolink(task_sup, fn ->
              run_isolated_build(build_fn, obs_context)
            end)

          result =
            case SystemsClock.yield(build_task, build_timeout_ms) ||
                   SystemsRuntime.Task.shutdown(build_task, :brutal_kill) do
              {:ok, value} -> value
              {:exit, reason} -> {:error, {:cache_build_exit, reason}}
              nil -> {:error, :external_tool_config_timeout}
            end

          SystemsRuntime.Proc.send(server_pid, {:build_done, key, ref, result})
        end

        case SystemsRuntime.TaskSupervisor.start_child(task_sup, runner) do
          {:ok, pid} ->
            {:ok,
             %{
               ref: ref,
               monitor: SystemsRuntime.Proc.monitor(pid),
               ttl_ms: ttl_ms,
               started_at: started_at,
               expires_at: started_at + ttl_ms,
               control_signature: sig,
               waiters: [from]
             }}

          {:error, _reason} ->
            {:error, :external_tool_config_unavailable}
        end
    end
  end

  defp run_isolated_build(build_fn, obs_context) do
    SystemsObservability.Context.run(obs_context, fn ->
      SalixStore.ReadScope.run(fn ->
        try do
          build_fn.()
        rescue
          error -> {:error, {:cache_build_exception, error}}
        catch
          :exit, reason -> {:error, {:cache_build_exit, reason}}
        end
      end)
    end)
  end

  defp available_task_sup do
    if SystemsRuntime.Proc.whereis(@task_sup) != nil, do: @task_sup, else: nil
  end

  defp at_capacity?(state),
    do: map_size(state.in_flight) + map_size(state.stale_flights) >= max_in_flight()

  defp control_signature(control_record),
    do: {control_record[:tenant_id], control_record[:group_id], control_record[:purpose]}

  defp move_to_stale(state, _key, nil), do: state

  defp move_to_stale(state, key, flight) do
    %{
      state
      | in_flight: Map.delete(state.in_flight, key),
        stale_flights: Map.put(state.stale_flights, flight.ref, flight)
    }
  end

  defp stale_matching(state, pred) do
    {discarded, kept} = Enum.split_with(state.in_flight, pred)

    stale_flights =
      Enum.reduce(discarded, state.stale_flights, fn {_key, flight}, acc ->
        Map.put(acc, flight.ref, flight)
      end)

    %{state | in_flight: Map.new(kept), stale_flights: stale_flights}
  end

  defp unwrap_stale_result({:ok, snapshot, _cacheable?}), do: {:ok, snapshot}
  defp unwrap_stale_result({:error, _} = error), do: error
  defp unwrap_stale_result(other), do: {:error, {:unexpected_cache_result, other}}

  defp demonitor(mon) when is_reference(mon), do: SystemsRuntime.Proc.demonitor(mon, [:flush])
  defp demonitor(_mon), do: :ok

  defp put_bounded(key, expires_at, sig, snapshot) do
    if table_ready?() do
      max_entries = max_entries()
      exists? = SystemsRuntime.ETS.member(@table, key)

      if not exists? and (SystemsRuntime.ETS.info(@table, :size) || 0) >= max_entries do
        prune_expired(now_ms())

        if (SystemsRuntime.ETS.info(@table, :size) || 0) >= max_entries do
          evict_oldest()
        end
      end

      SystemsRuntime.ETS.insert(@table, {key, expires_at, sig, snapshot})
    end

    :ok
  end

  defp prune_expired(now) do
    SystemsRuntime.ETS.select_delete(@table, [
      {{:_, :"$1", :_, :_}, [{:andalso, {:is_integer, :"$1"}, {:"=<", :"$1", now}}], [true]}
    ])

    :ok
  end

  defp evict_oldest do
    oldest =
      SystemsRuntime.ETS.foldl(
        fn
          {key, expires_at, _sig, _snapshot}, nil ->
            {key, expires_at}

          {key, expires_at, _sig, _snapshot}, {_best_key, best_exp} when expires_at < best_exp ->
            {key, expires_at}

          _, acc ->
            acc
        end,
        nil,
        @table
      )

    case oldest do
      {key, _expires_at} -> SystemsRuntime.ETS.delete(@table, key)
      nil -> :ok
    end
  end

  defp reply_waiters(waiters, reply) do
    Enum.each(waiters, &SystemsRuntime.Server.reply(&1, reply))
  end

  defp ttl_ms do
    case SystemsRuntime.get_env(:salix_agent, :external_tool_config_cache_ttl_ms) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> @default_ttl_ms
    end
  end

  defp build_timeout_ms do
    case SystemsRuntime.get_env(:salix_agent, :external_tool_config_cache_build_timeout_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @default_build_timeout_ms
    end
  end

  defp max_entries do
    case SystemsRuntime.get_env(:salix_agent, :external_tool_config_cache_max_entries) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_max_entries
    end
  end

  defp max_in_flight do
    case SystemsRuntime.get_env(:salix_agent, :external_tool_config_cache_max_in_flight) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_max_in_flight
    end
  end

  defp now_ms, do: SystemsClock.monotonic_time(:millisecond)
end
