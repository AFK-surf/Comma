defmodule SalixIM.ConversationThreadsBackfillWorker do
  @moduledoc false
  use SystemsRuntime.Server

  alias SalixIM.{ConversationPGStore, ConversationServer, ConversationThreads}

  @page_size 16
  @batch_size 100
  @cold_root_batch_size 20
  @active_interval_ms 1_000
  @idle_interval_ms 60_000

  def start_link(opts \\ []),
    do: SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)

  def sweep(
        state \\ %{
          after_key: nil,
          qstate_after_key: nil,
          cursors: %{},
          cold_after_key: nil,
          prune_queue: MapSet.new(),
          prune_after_key: nil
        }
      ) do
    after_key = Map.get(state, :after_key)
    qstate_after_key = Map.get(state, :qstate_after_key)
    cursors = Map.get(state, :cursors, %{})
    cold_after_key = Map.get(state, :cold_after_key)
    prune_queue = Map.get(state, :prune_queue, MapSet.new())
    prune_after_key = Map.get(state, :prune_after_key)

    {backfill_ok?, next_after_key, cursors_after_threads, queue_after_threads, backfill_results} =
      sweep_backfill_page(
        ConversationPGStore.threads_backfill_work_page(after_key, @page_size),
        after_key,
        cursors,
        prune_queue
      )

    {qstate_ok?, next_qstate_after_key, cursors_after_qstate, queue_after_qstate, qstate_results} =
      sweep_backfill_page(
        ConversationPGStore.question_state_backfill_work_page(qstate_after_key, @page_size),
        qstate_after_key,
        cursors_after_threads,
        queue_after_threads
      )

    # Clear cursors only when both full scans started from nil and returned empty pages
    # (prevents externally deleted conversations from spinning forever without losing active cursors on wrap).
    next_cursors =
      if backfill_ok? and qstate_ok? and after_key == nil and qstate_after_key == nil and
           next_after_key == nil and next_qstate_after_key == nil do
        %{}
      else
        cursors_after_qstate
      end

    {cold_ok?, next_cold_after_key, cold_results} =
      case ConversationPGStore.threads_cold_root_work_page(cold_after_key, @page_size) do
        {:ok, %{rows: cold_rows}} ->
          results =
            Enum.map(cold_rows, fn [group, conversation] ->
              {group, conversation, hydrate_cold_roots(group, conversation)}
            end)

          {true, if(cold_rows == [], do: nil, else: List.last(cold_rows)), results}

        {:error, _} ->
          {false, cold_after_key, []}
      end

    other_results = backfill_results ++ qstate_results ++ cold_results

    {next_prune_queue, next_prune_after_key, prune_results} =
      sweep_staging_prune(queue_after_qstate, prune_after_key)

    if not backfill_ok? and not qstate_ok? and not cold_ok? do
      {:error, :unavailable}
    else
      {:ok,
       %{
         after_key: next_after_key,
         qstate_after_key: next_qstate_after_key,
         cursors: next_cursors,
         cold_after_key: next_cold_after_key,
         prune_queue: next_prune_queue,
         prune_after_key: next_prune_after_key
       }, other_results ++ prune_results}
    end
  end

  defp sweep_backfill_page({:ok, %{rows: rows}}, _after_key, cursors, prune_queue) do
    {results, {updated_cursors, updated_queue}} =
      Enum.map_reduce(rows, {cursors, prune_queue}, fn [group, conversation], {acc, pq} ->
        key = {group, conversation}
        cursor = Map.get(acc, key, 0)
        result = backfill(group, conversation, cursor)

        {next_acc, next_pq} =
          case result do
            {:ok, %{done: true, prune_staging: true}} ->
              {Map.delete(acc, key), MapSet.put(pq, key)}

            {:ok, %{done: true}} ->
              {Map.delete(acc, key), pq}

            {:ok, %{after_seq: next_seq}} ->
              {Map.put(acc, key, next_seq), pq}

            _ ->
              {acc, pq}
          end

        {{group, conversation, result}, {next_acc, next_pq}}
      end)

    {true, if(rows == [], do: nil, else: List.last(rows)), updated_cursors, updated_queue,
     results}
  end

  defp sweep_backfill_page({:error, _}, after_key, cursors, prune_queue) do
    {false, after_key, cursors, prune_queue, []}
  end

  defp sweep_staging_prune(prune_queue, prune_after_key) do
    case Enum.at(prune_queue, 0) do
      {g, c} = key ->
        scope = ConversationPGStore.new(g, c)

        case ConversationThreads.prune_completed_staging_for_scope(scope, @batch_size) do
          {:ok, pruned} when pruned >= @batch_size ->
            {MapSet.put(prune_queue, key), prune_after_key, [{g, c, {:ok, %{pruned: pruned}}}]}

          {:ok, pruned} ->
            {MapSet.delete(prune_queue, key), prune_after_key,
             if(pruned > 0, do: [{g, c, {:ok, %{pruned: pruned}}}], else: [])}

          {:error, _} ->
            {prune_queue, prune_after_key, []}
        end

      nil ->
        case ConversationThreads.prune_completed_staging_page(prune_after_key, @batch_size) do
          {:ok, %{pruned: pruned, next_after_key: next_key}} when pruned > 0 ->
            {prune_queue, next_key, [{:staging_prune, {:ok, %{pruned: pruned}}}]}

          {:ok, %{next_after_key: next_key}} ->
            {prune_queue, next_key, []}

          {:error, _} ->
            {prune_queue, prune_after_key, []}
        end
    end
  end

  @impl true
  def init(_opts) do
    schedule(@active_interval_ms)

    {:ok,
     %{
       after_key: nil,
       qstate_after_key: nil,
       cursors: %{},
       cold_after_key: nil,
       prune_queue: MapSet.new(),
       prune_after_key: nil
     }}
  end

  @impl true
  def handle_info(:tick, state) do
    {next_state, delay} =
      case sweep(state) do
        {:ok, next, results} ->
          next_tick_decision(next, results)

        {:error, _} ->
          {state, @idle_interval_ms}
      end

    schedule(delay)
    {:noreply, next_state}
  end

  @doc false
  def next_tick_decision(next, results) do
    if next.after_key != nil or Map.get(next, :qstate_after_key) != nil or
         map_size(Map.get(next, :cursors, %{})) > 0 or
         MapSet.size(Map.get(next, :prune_queue, MapSet.new())) > 0 or
         Enum.any?(results, &result_made_progress?/1) do
      {next, @active_interval_ms}
    else
      {next, @idle_interval_ms}
    end
  end

  defp result_made_progress?({_g, _c, {:ok, %{hydrated: h, unknown: u}}}), do: h + u > 0
  defp result_made_progress?({_g, _c, {:ok, %{pruned: p}}}), do: p > 0
  defp result_made_progress?({:staging_prune, {:ok, %{pruned: p}}}), do: p > 0
  defp result_made_progress?({_g, _c, {:ok, %{done: _}}}), do: true
  defp result_made_progress?(_), do: false

  defp backfill(group, conversation, after_seq) do
    ConversationServer.backfill_thread_projection(group, conversation, after_seq, @batch_size)
  rescue
    _ -> {:error, :backfill_failed}
  catch
    :exit, _ -> {:error, :backfill_failed}
  end

  defp hydrate_cold_roots(group, conversation) do
    ConversationServer.hydrate_cold_thread_roots(group, conversation, @cold_root_batch_size)
  rescue
    _ -> {:error, :cold_root_hydration_failed}
  catch
    :exit, _ -> {:error, :cold_root_hydration_failed}
  end

  defp schedule(delay_ms),
    do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :tick, delay_ms)
end
