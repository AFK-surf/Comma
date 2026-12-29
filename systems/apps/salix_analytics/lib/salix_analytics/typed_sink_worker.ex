defmodule SalixAnalytics.TypedSinkWorker do
  @moduledoc """
  Bounded, mockable typed usage sink.

  Synchronous delivery uses `insert/2`. Reporting and LLM usage producers use
  separate ETS buffers. LLM delivery retains failed rows until retry or shutdown.
  There is no disk spill. Crashes, overflow, and shutdown timeout can lose rows.
  """

  require Logger

  use SystemsRuntime.Server

  @default_timeout 5_000
  @default_batch_size 100
  @default_flush_ms 50
  @default_max_buffer 1_000

  def child_spec(opts) do
    %{id: opts[:name] || __MODULE__, start: {__MODULE__, :start_link, [opts]}, shutdown: 30_000}
  end

  def start_link(opts \\ []) do
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)
  end

  @doc "Bounded ack path for billable facts. Callers wait for sink confirmation."
  def insert(rows, opts \\ []) when is_list(rows) do
    server = opts[:server] || __MODULE__
    timeout = opts[:timeout] || @default_timeout
    SystemsRuntime.Server.call(server, {:insert, rows}, timeout)
  end

  @doc "Synchronously flushes one batch from the worker's ETS buffer."
  def flush(server_or_opts \\ [])

  def flush(opts) when is_list(opts) do
    server = opts[:server] || __MODULE__
    timeout = opts[:timeout] || @default_timeout
    SystemsRuntime.Server.call(server, :flush, timeout)
  end

  def flush(server) when is_atom(server) or is_pid(server) do
    SystemsRuntime.Server.call(server, :flush, @default_timeout)
  end

  def flush(server, timeout) when (is_atom(server) or is_pid(server)) and is_integer(timeout) do
    SystemsRuntime.Server.call(server, :flush, timeout)
  end

  @doc """
  Nonblocking, best-effort reporting admission. The server must be a local name.

  Each row tries one slot in a fixed-size ETS ring. An occupied slot drops the
  new row, including during concurrent admission. A multi-row call can accept
  some rows and return `{:error, :queue_full}` for others. Do not retry reporting.
  Worker or node failure can lose the buffer. Shutdown rejects new admissions.
  """
  def enqueue(rows, opts \\ []) when is_list(rows) do
    table = opts[:server] || __MODULE__
    [{:accepting, true}] = SystemsRuntime.ETS.lookup(table, :accepting)
    [{:capacity, capacity}] = SystemsRuntime.ETS.lookup(table, :capacity)

    Enum.reduce(rows, :ok, fn row, result ->
      index = SystemsRuntime.ETS.update_counter(table, :sequence, {2, 1})

      entry = {rem(index, capacity), index, row}

      if SystemsRuntime.ETS.insert_new(table, entry) do
        if SystemsRuntime.ETS.lookup(table, :accepting) == [{:accepting, true}] do
          result
        else
          SystemsRuntime.ETS.delete_object(table, entry)
          {:error, :unavailable}
        end
      else
        SystemsRuntime.ETS.update_counter(table, :dropped, {2, 1})
        {:error, :queue_full}
      end
    end)
  rescue
    _ -> {:error, :unavailable}
  end

  @impl true
  def init(opts) do
    sink =
      opts[:sink] ||
        SystemsRuntime.get_env(:salix_analytics, :typed_sink, SalixAnalytics.Sink.ClickHouseTyped)

    SystemsRuntime.Proc.trap_exit(true)
    table = opts[:name] || __MODULE__
    capacity = opts[:max_buffer] || @default_max_buffer
    true = is_atom(table) and is_integer(capacity) and capacity > 0
    SystemsRuntime.ETS.new(table, [:named_table, :public, :set, write_concurrency: true])

    SystemsRuntime.ETS.insert(table, [
      {:capacity, capacity},
      {:sequence, 0},
      {:dropped, 0},
      {:accepting, true}
    ])

    flush_ms =
      opts[:flush_ms] ||
        SystemsRuntime.get_env(:salix_analytics, :typed_sink_flush_ms, @default_flush_ms)

    SystemsClock.send_after(SystemsRuntime.Proc.self(), :flush, flush_ms)

    max_retries = Keyword.get(opts, :max_retries, :infinity)

    {:ok,
     %{
       sink: sink,
       table: table,
       sink_name: if(opts[:sink_name] == "llm_usage", do: "llm_usage", else: "reporting"),
       retry_on_error: opts[:retry_on_error] == true,
       max_retries: max_retries,
       retries: %{},
       next_ticket: 0,
       tickets: %{},
       batch_size: opts[:batch_size] || @default_batch_size,
       flush_ms: flush_ms
     }}
  end

  @impl true
  def handle_call({:insert, rows}, _from, state) do
    started = SystemsClock.monotonic_time()
    result = state.sink.insert(rows)
    outcome = if match?({:error, _}, result), do: "error", else: "ok"

    rows
    |> Enum.map(&(Map.get(&1, "surface") || Map.get(&1, :surface) || "other"))
    |> Enum.uniq()
    |> Enum.take(5)
    |> Enum.each(fn surface ->
      SystemsRuntime.Telemetry.execute(
        [:billing, :operation, :stop],
        %{duration: SystemsClock.monotonic_time() - started},
        %{
          surface: normalize_surface(surface),
          operation: "billable_insert",
          provider: "clickhouse",
          outcome: outcome
        }
      )
    end)

    {:reply, result, state}
  end

  @impl true
  def handle_call(:flush, _from, state) do
    {result, _retained?, _has_untried?, next_state} = do_flush(state)
    {:reply, result, next_state}
  end

  @impl true
  def handle_info(:flush, state) do
    # No producer sends mailbox messages or runs telemetry handlers. The timer
    # bounds wakeups even while ClickHouse or a telemetry handler is blocked.
    {_result, retained?, has_untried?, next_state} = do_flush(state)

    delay =
      if next_state.retry_on_error and retained? and not has_untried?,
        do: max(next_state.flush_ms, 1_000),
        else: next_state.flush_ms

    SystemsClock.send_after(SystemsRuntime.Proc.self(), :flush, delay)
    {:noreply, next_state}
  end

  @impl true
  def terminate(_reason, state) do
    SystemsRuntime.ETS.insert(state.table, {:accepting, false})
    # One final attempt per batch. The supervisor enforces the 30-second budget.
    {entries, state} = ordered_entries(state)

    final_state =
      entries
      |> Enum.chunk_every(state.batch_size)
      |> Enum.reduce(state, fn batch, acc_state ->
        {_result, _retained?, next_state} = flush_entries(batch, acc_state)
        next_state
      end)

    remaining = length(raw_entries(final_state))
    if remaining > 0, do: emit(:drop, %{value: remaining}, %{sink: final_state.sink_name})
    :ok
  end

  defp do_flush(state) do
    dropped = SystemsRuntime.ETS.update_counter(state.table, :dropped, {2, 0})

    if dropped > 0 do
      SystemsRuntime.ETS.update_counter(state.table, :dropped, {2, -dropped})
      emit(:queue_full, %{value: dropped}, %{sink: state.sink_name})
      emit(:drop, %{value: dropped}, %{sink: state.sink_name})
    end

    {entries, state} = ordered_entries(state)
    emit(:queue, %{depth: length(entries)}, %{sink: state.sink_name})
    {result, retained?, next_state} = flush_entries(Enum.take(entries, state.batch_size), state)
    remaining = raw_entries(next_state)
    emit(:queue, %{depth: length(remaining)}, %{sink: next_state.sink_name})

    has_untried? =
      Enum.any?(remaining, fn {_slot, seq, _row} -> not Map.has_key?(next_state.retries, seq) end)

    {result, retained?, has_untried?, next_state}
  end

  defp raw_entries(state) do
    SystemsRuntime.ETS.select(state.table, [{{:"$1", :"$2", :"$3"}, [], [:"$_"]}])
    |> Enum.sort_by(&elem(&1, 1))
  end

  defp ordered_entries(state) do
    entries = raw_entries(state)

    {tickets, next_ticket} =
      Enum.reduce(entries, {state.tickets, state.next_ticket}, fn {_slot, seq, _row},
                                                                  {acc, cursor} ->
        if Map.has_key?(acc, seq) do
          {acc, cursor}
        else
          next = cursor + 1
          {Map.put(acc, seq, next), next}
        end
      end)

    sorted = Enum.sort_by(entries, fn {_slot, seq, _row} -> Map.fetch!(tickets, seq) end)
    {sorted, %{state | tickets: tickets, next_ticket: next_ticket}}
  end

  defp flush_entries([], state), do: {:ok, false, state}

  defp flush_entries(entries, state) do
    started = SystemsClock.monotonic_time()
    result = safe_insert(state.sink, Enum.map(entries, &elem(&1, 2)))

    {outcome, succeeded_entries, failed_entries} = partition_flush_result(entries, result)

    emit(:flush, %{duration: SystemsClock.monotonic_time() - started}, %{
      sink: state.sink_name,
      outcome: outcome
    })

    {retries_after_ok, tickets_after_ok} =
      Enum.reduce(succeeded_entries, {state.retries, state.tickets}, fn entry,
                                                                        {retries_acc, tickets_acc} ->
        seq = elem(entry, 1)
        SystemsRuntime.ETS.delete_object(state.table, entry)
        {Map.delete(retries_acc, seq), Map.delete(tickets_acc, seq)}
      end)

    {retained?, retries_after_fail, tickets_after_fail, next_ticket} =
      handle_failed_entries(failed_entries, retries_after_ok, tickets_after_ok, state)

    {result, retained?,
     %{
       state
       | retries: retries_after_fail,
         tickets: tickets_after_fail,
         next_ticket: next_ticket
     }}
  end

  defp partition_flush_result(entries, {:ok, _}), do: {"ok", entries, []}

  defp partition_flush_result(entries, {:partial, ok_count, failed_indices})
       when is_integer(ok_count) and ok_count >= 0 and is_list(failed_indices) do
    total = length(entries)

    valid_indices? =
      Enum.all?(failed_indices, fn idx -> is_integer(idx) and idx >= 0 and idx < total end)

    failed_set = MapSet.new(failed_indices)

    if valid_indices? and MapSet.size(failed_set) == length(failed_indices) and
         ok_count + MapSet.size(failed_set) == total do
      {failed_rev, succeeded_rev} =
        entries
        |> Enum.with_index()
        |> Enum.reduce({[], []}, fn {entry, idx}, {failed_acc, ok_acc} ->
          if MapSet.member?(failed_set, idx),
            do: {[entry | failed_acc], ok_acc},
            else: {failed_acc, [entry | ok_acc]}
        end)

      failed = Enum.reverse(failed_rev)
      succeeded = Enum.reverse(succeeded_rev)
      outcome = if failed == [], do: "ok", else: "error"
      {outcome, succeeded, failed}
    else
      Logger.warning(
        "typed sink worker invalid partial result total=#{total} ok_count=#{ok_count} failed_indices=#{inspect(failed_indices)}"
      )

      {"error", [], entries}
    end
  end

  defp partition_flush_result(entries, {:partial, _ok_count, _failed_indices} = invalid) do
    Logger.warning(
      "typed sink worker malformed partial result total=#{length(entries)} result=#{inspect(invalid)}"
    )

    {"error", [], entries}
  end

  defp partition_flush_result(entries, _error), do: {"error", [], entries}

  defp handle_failed_entries([], retries, tickets, state),
    do: {false, retries, tickets, state.next_ticket}

  defp handle_failed_entries(
         failed_entries,
         retries,
         tickets,
         %{retry_on_error: false} = state
       ) do
    {next_retries, next_tickets} =
      Enum.reduce(failed_entries, {retries, tickets}, fn entry, {retries_acc, tickets_acc} ->
        seq = elem(entry, 1)
        SystemsRuntime.ETS.delete_object(state.table, entry)
        {Map.delete(retries_acc, seq), Map.delete(tickets_acc, seq)}
      end)

    emit(:drop, %{value: length(failed_entries)}, %{sink: state.sink_name})
    {false, next_retries, next_tickets, state.next_ticket}
  end

  defp handle_failed_entries(
         failed_entries,
         retries,
         tickets,
         %{retry_on_error: true} = state
       ) do
    {retained_count, dropped_count, next_retries, next_tickets, next_ticket} =
      Enum.reduce(
        failed_entries,
        {0, 0, retries, tickets, state.next_ticket},
        fn entry, {retained, dropped, retries_acc, tickets_acc, cursor} ->
          seq = elem(entry, 1)
          attempts = Map.get(retries_acc, seq, 0) + 1

          if exceeded_max_retries?(attempts, state.max_retries) do
            SystemsRuntime.ETS.delete_object(state.table, entry)

            Logger.warning(
              "typed sink worker dropping entry after max_retries sink=#{state.sink_name} attempts=#{attempts} max_retries=#{state.max_retries}"
            )

            {retained, dropped + 1, Map.delete(retries_acc, seq), Map.delete(tickets_acc, seq),
             cursor}
          else
            next_cursor = cursor + 1

            {retained + 1, dropped, Map.put(retries_acc, seq, attempts),
             Map.put(tickets_acc, seq, next_cursor), next_cursor}
          end
        end
      )

    if dropped_count > 0 do
      emit(:drop, %{value: dropped_count}, %{sink: state.sink_name})
    end

    {retained_count > 0, next_retries, next_tickets, next_ticket}
  end

  defp exceeded_max_retries?(_attempts, :infinity), do: false

  defp exceeded_max_retries?(attempts, max_retries) when is_integer(max_retries),
    do: attempts >= max_retries

  defp safe_insert(sink, rows) do
    sink.insert(rows)
  rescue
    _ -> {:error, :write_failed}
  catch
    _, _ -> {:error, :write_failed}
  end

  defp emit(event, measurements, metadata) do
    SystemsRuntime.Telemetry.execute([:salix, :reporting, event], measurements, metadata)
  end

  defp normalize_surface(value) when value in ["bridge", "bft", :bridge, :bft], do: "bft"
  defp normalize_surface(value) when value in ["comma", :comma], do: "comma"
  defp normalize_surface(value) when value in ["salix", :salix], do: "salix"
  defp normalize_surface(value) when value in ["system", :system], do: "system"
  defp normalize_surface(_value), do: "other"
end
