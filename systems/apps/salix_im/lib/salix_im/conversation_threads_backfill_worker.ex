defmodule SalixIM.ConversationThreadsBackfillWorker do
  @moduledoc false
  use SystemsRuntime.Server

  alias SalixIM.{ConversationPGStore, ConversationServer}

  @page_size 16
  @batch_size 100
  @active_interval_ms 1_000
  @idle_interval_ms 60_000

  def start_link(opts \\ []),
    do: SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)

  def sweep(state \\ %{after_key: nil, cursors: %{}}) do
    after_key = Map.get(state, :after_key)
    cursors = Map.get(state, :cursors, %{})

    with {:ok, %{rows: rows}} <-
           ConversationPGStore.threads_backfill_work_page(after_key, @page_size) do
      {results, next_cursors} =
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

      next_after_key = if rows == [], do: nil, else: List.last(rows)
      {:ok, %{after_key: next_after_key, cursors: next_cursors}, results}
    end
  end

  @impl true
  def init(_opts) do
    schedule(@active_interval_ms)
    {:ok, %{after_key: nil, cursors: %{}}}
  end

  @impl true
  def handle_info(:tick, state) do
    {next_state, delay} =
      case sweep(state) do
        {:ok, %{after_key: nil} = next, []} -> {next, @idle_interval_ms}
        {:ok, next, _results} -> {next, @active_interval_ms}
        {:error, _} -> {state, @idle_interval_ms}
      end

    schedule(delay)
    {:noreply, next_state}
  end

  defp backfill(group, conversation, after_seq) do
    ConversationServer.backfill_thread_projection(group, conversation, after_seq, @batch_size)
  rescue
    _ -> {:error, :backfill_failed}
  catch
    :exit, _ -> {:error, :backfill_failed}
  end

  defp schedule(delay_ms),
    do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :tick, delay_ms)
end
