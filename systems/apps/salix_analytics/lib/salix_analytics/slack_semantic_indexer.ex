defmodule SalixAnalytics.SlackSemanticIndexer do
  @moduledoc """
  Finite canonical initialization over exact installation channels.
  Source dispatch runs independently in the existing queue process.
  Text and file jobs execute independently and history yields to live work.
  """
  alias SalixAnalytics.SlackSemanticIndex, as: Index
  alias SalixAnalytics.SlackSemanticQueue, as: Queue
  use SystemsRuntime.Server

  def start_link(opts \\ []) do
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)
  end

  @initial_reconcile_cursor {"", "", "", "", "", 0, ""}

  def reconcile_sources do
    SystemsRuntime.Proc.send(__MODULE__, :trigger_reconcile_sources)
    :ok
  rescue
    _ -> :ok
  end

  @impl true
  def init(opts) do
    start_delay = Keyword.get(opts, :start_delay_ms, 1000)

    SystemsClock.send_after(
      SystemsRuntime.Proc.self(),
      :tick,
      start_delay
    )

    reconcile_delay = Keyword.get(opts, :reconcile_delay_ms, max(start_delay, 250))

    state = %{
      reconcile_cursor: @initial_reconcile_cursor,
      reconcile_step_ms: Keyword.get(opts, :reconcile_step_ms, 50),
      reconcile_rescan_ms: Keyword.get(opts, :reconcile_rescan_ms, 30_000),
      reconcile_page_size: Keyword.get(opts, :reconcile_page_size, 200),
      reconcile_timer: nil
    }

    {:ok, schedule_reconcile(state, reconcile_delay)}
  end

  defp schedule_reconcile(state, delay) do
    if state.reconcile_timer, do: SystemsClock.cancel_timer(state.reconcile_timer)
    timer = SystemsClock.send_after(SystemsRuntime.Proc.self(), :reconcile_sources, delay)
    %{state | reconcile_timer: timer}
  end

  @impl true
  def handle_info(:trigger_reconcile_sources, state) do
    {:noreply,
     state
     |> Map.put(:reconcile_cursor, @initial_reconcile_cursor)
     |> schedule_reconcile(0)}
  end

  def handle_info(:reconcile_sources, state) do
    state = %{state | reconcile_timer: nil}

    next_state =
      if Index.active?() do
        result =
          try do
            SalixAnalytics.SlackMessageSearchIndex.reconcile_stale_sources_page(
              state.reconcile_cursor,
              state.reconcile_page_size
            )
          rescue
            _ -> {:error, :semantic_unavailable}
          catch
            _, _ -> {:error, :semantic_unavailable}
          end

        case result do
          {:ok, {:continue, next_cursor}} ->
            state
            |> Map.put(:reconcile_cursor, next_cursor)
            |> schedule_reconcile(state.reconcile_step_ms)

          {:ok, :done} ->
            state
            |> Map.put(:reconcile_cursor, @initial_reconcile_cursor)
            |> schedule_reconcile(state.reconcile_rescan_ms)

          _ ->
            schedule_reconcile(state, 5_000)
        end
      else
        schedule_reconcile(state, state.reconcile_rescan_ms)
      end

    {:noreply, next_state}
  end

  def handle_info(:tick, state) do
    started = SystemsClock.monotonic_time()

    result =
      try do
        with {:ok, _} <- SalixStore.SlackSearchCatalog.initialize_connect_page(),
             {:ok, initialization} <- SalixStore.SlackSearchCatalog.next_initialization() do
          case initialization do
            nil ->
              :ok

            {scope, cursor} ->
              with {:ok, rows} <-
                     Index.message_page(
                       scope,
                       if(cursor == 0, do: SystemsClock.system_time(:microsecond), else: cursor)
                     ),
                   {:ok, _} <- Queue.enqueue_history_page(scope, cursor, rows) do
                :ok
              else
                error ->
                  Queue.defer_initialization(scope, cursor)
                  error
              end
          end
        end
      rescue
        _ -> {:error, :semantic_unavailable}
      catch
        _, _ -> {:error, :semantic_unavailable}
      end

    Index.observe(
      "slack_semantic_reconcile",
      started,
      if(result == :ok, do: "ok", else: "error")
    )

    SystemsClock.send_after(
      SystemsRuntime.Proc.self(),
      :tick,
      if(result == :ok, do: 1000, else: 5000)
    )

    {:noreply, state}
  end
end
