defmodule SalixIM.ConversationArchiveWorker do
  @moduledoc false
  use SystemsRuntime.Server

  alias SalixIM.{ConversationPGStore, ConversationServer}

  @page_size 16
  @batch_size 256
  @idle_ms 30_000
  @active_interval_ms 1_000
  # Back off when a sweep finds no eligible conversations; matches @idle_ms so
  # idle hot bodies are checked without polling every second on every pod.
  @idle_interval_ms @idle_ms

  def start_link(opts \\ []),
    do: SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)

  def sweep(after_key \\ nil, now \\ SystemsClock.system_time(:millisecond)) do
    with {:ok, %{rows: rows}} <-
           ConversationPGStore.archive_work_page(
             after_key,
             @page_size,
             now - @idle_ms,
             @batch_size
           ) do
      results =
        for [group, conversation, true] <- rows do
          {group, conversation, archive(group, conversation)}
        end

      # Wrap immediately on a short page (FK guarantees JOIN drops no rows),
      # avoiding a guaranteed-empty trailing query when idle or draining.
      next = if length(rows) == @page_size, do: Enum.take(List.last(rows), 2), else: nil
      {:ok, next, results}
    end
  end

  @impl true
  def init(_opts) do
    schedule(@active_interval_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info(:tick, after_key) do
    {next, delay} =
      case sweep(after_key) do
        {:ok, next, results} ->
          next_tick_decision(next, results)

        {:error, _} ->
          {after_key, @idle_interval_ms}
      end

    schedule(delay)
    {:noreply, next}
  end

  @doc false
  def next_tick_decision(next, results) do
    if next != nil or Enum.any?(results, &result_made_progress?/1) do
      {next, @active_interval_ms}
    else
      {next, @idle_interval_ms}
    end
  end

  defp result_made_progress?({_g, _c, {:ok, :empty}}), do: false
  defp result_made_progress?({_g, _c, {:ok, _}}), do: true
  defp result_made_progress?(_), do: false

  defp archive(group, conversation) do
    ConversationServer.archive_messages(group, conversation)
  rescue
    _ -> {:error, :archive_failed}
  catch
    :exit, _ -> {:error, :archive_failed}
  end

  defp schedule(delay_ms),
    do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :tick, delay_ms)
end
