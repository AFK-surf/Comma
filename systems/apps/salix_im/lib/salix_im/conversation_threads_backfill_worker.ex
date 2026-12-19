defmodule SalixIM.ConversationThreadsBackfillWorker do
  @moduledoc false
  use SystemsRuntime.Server

  alias SalixIM.{ConversationPGStore, ConversationServer}

  @page_size 16
  @batch_size 100
  @cold_root_batch_size 20
  @active_interval_ms 1_000
  @idle_interval_ms 60_000

  def start_link(opts \\ []),
    do: SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)

  def sweep(state \\ %{after_key: nil, cursors: %{}, cold_after_key: nil}) do
    after_key = Map.get(state, :after_key)
    cursors = Map.get(state, :cursors, %{})
    cold_after_key = Map.get(state, :cold_after_key)

    {backfill_ok?, next_after_key, next_cursors, backfill_results} =
      case ConversationPGStore.threads_backfill_work_page(after_key, @page_size) do
        {:ok, %{rows: rows}} ->
          {results, updated_cursors} =
            Enum.map_reduce(rows, cursors, fn [group, conversation], acc ->
              key = {group, conversation}
              cursor = Map.get(acc, key, 0)
              result = backfill(group, conversation, cursor)

              next_acc =
                case result do
                  {:ok, %{done: true}} -> Map.delete(acc, key)
                  {:ok, %{after_seq: next_seq}} -> Map.put(acc, key, next_seq)
                  _ -> acc
                end

              {{group, conversation, result}, next_acc}
            end)

          {true, if(rows == [], do: nil, else: List.last(rows)), updated_cursors, results}

        {:error, _} ->
          {false, after_key, cursors, []}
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

    if not backfill_ok? and not cold_ok? do
      {:error, :unavailable}
    else
      {:ok,
       %{after_key: next_after_key, cursors: next_cursors, cold_after_key: next_cold_after_key},
       backfill_results ++ cold_results}
    end
  end

  @impl true
  def init(_opts) do
    schedule(@active_interval_ms)
    {:ok, %{after_key: nil, cursors: %{}, cold_after_key: nil}}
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
    if next.after_key != nil or Enum.any?(results, &result_made_progress?/1) do
      {next, @active_interval_ms}
    else
      {next, @idle_interval_ms}
    end
  end

  defp result_made_progress?({_g, _c, {:ok, %{hydrated: h, unknown: u}}}), do: h + u > 0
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
