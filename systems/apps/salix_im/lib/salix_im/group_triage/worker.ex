defmodule SalixIM.GroupTriage.Worker do
  @interval_ms 2_000
  @concurrency 4
  # One batch per concurrency slot: every claimed batch starts at once, so
  # its time bound ends inside the lease that the claim starts
  # (`SalixStore.GroupTriage`, 120 s). Due batches not claimed stay unleased
  # for another node or the next tick.
  @claim_limit @concurrency
  @batch_timeout_ms 90_000
  @investigation_limit 8

  @moduledoc """
  Claims the group triage batches whose debounce window closed and processes
  them (`SalixIM.GroupTriage.process_batch/2`), from each store in turn:
  Feishu, Lark and Telegram (`SalixStore.GroupTriage`), then Slack
  (`SalixStore.SlackGroupTriage`).

  One timer per node, every #{@interval_ms} ms. Each tick claims at most
  #{@claim_limit} batches of each store (`FOR UPDATE SKIP LOCKED`, so nodes never take
  the same batch), one per concurrency slot, and processes them at once, each
  for at most #{@batch_timeout_ms} ms, inside its lease. A batch whose claim
  lapsed (a node stopped mid-batch) is claimed again after its lease.
  The work per tick is bounded by the claim limit, not by the number of
  watched chats. Tests call `process_once/1`.
  """

  use SystemsRuntime.Server

  require Logger

  alias SalixIM.{GroupTriage, GroupTriageTask}

  @stores [SalixStore.GroupTriage, SalixStore.SlackGroupTriage]

  def start_link(opts \\ []),
    do:
      SystemsRuntime.Server.start_link(__MODULE__, opts,
        name: Keyword.get(opts, :name, __MODULE__)
      )

  @impl true
  def init(opts), do: {:ok, %{opts: opts, timer: schedule()}}

  @impl true
  def handle_info(:tick, state) do
    _ = process_once(state.opts)
    {:noreply, %{state | timer: schedule()}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule, do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :tick, @interval_ms)

  @doc """
  Claims and processes one round of due batches. Returns the settled batch
  ids with their outcome states. `opts` pass to `process_batch/2`, plus
  `:holder` and `:now`.
  """
  @spec process_once(keyword()) :: [{String.t(), String.t()}]
  def process_once(opts \\ []) do
    holder = Keyword.get_lazy(opts, :holder, fn -> "lark-triage:" <> to_string(node()) end)
    store_opts = Keyword.take(opts, [:now])

    Enum.flat_map(@stores, fn store ->
      settled = process_due(store, holder, opts, store_opts)
      check_investigations(store, opts, store_opts)
      settled
    end)
  end

  # Running investigations, a few per tick, each at most every 30 s
  # (`Store.take_investigations/2`): a Task that ended unseen settles its
  # batch now, a Task that is gone fails it, and an old one expires.
  defp check_investigations(store, opts, store_opts) do
    case store.take_investigations(@investigation_limit, store_opts) do
      {:ok, batches} ->
        Enum.each(batches, fn batch ->
          if reconcile(batch.group_id, batch.task_conversation_id, opts) == :missing do
            store.settle_investigation(
              batch.group_id,
              batch.id,
              batch.task_conversation_id,
              :failed
            )
          end
        end)

      {:error, reason} ->
        Logger.warning("group_triage_investigations_failed reason=#{inspect(reason)}")
    end
  end

  defp reconcile(group_id, task, opts) do
    case Keyword.get(opts, :investigation_reader) do
      nil -> GroupTriageTask.reconcile(group_id, task)
      read -> GroupTriageTask.reconcile(group_id, task, read)
    end
  end

  defp process_due(store, holder, opts, store_opts) do
    case store.claim_due_batches(holder, @claim_limit, store_opts) do
      {:ok, []} ->
        []

      {:ok, batches} ->
        batches
        |> SystemsClock.async_stream(&settle(store, &1, holder, opts, store_opts),
          max_concurrency: @concurrency,
          timeout: Keyword.get(opts, :batch_timeout_ms, @batch_timeout_ms),
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.flat_map(fn
          {:ok, settled} ->
            [settled]

          {:exit, :timeout} ->
            Logger.warning("group_triage_batch_timed_out")
            []

          {:exit, _reason} ->
            Logger.warning("group_triage_batch_exited")
            []
        end)

      {:error, reason} ->
        Logger.warning("group_triage_claim_failed reason=#{inspect(reason)}")
        []
    end
  end

  defp settle(store, batch, holder, opts, store_opts) do
    case GroupTriage.process_batch(batch, opts) do
      # Nothing was written to the chat: the claim lapses and the batch is
      # claimed again after its lease.
      %{state: "retry"} -> {batch.id, "retry"}
      outcome -> complete(store, batch, holder, outcome, opts, store_opts)
    end
  end

  # An investigation Task that settled before its batch recorded it settles
  # the batch now (`SalixIM.GroupTriageTask.reconcile/3`).
  defp reconcile_investigation(
         batch,
         %{reason_code: "investigating", task_conversation_id: task},
         opts
       )
       when is_binary(task),
       do: reconcile(batch.group_id, task, opts)

  defp reconcile_investigation(_batch, _outcome, _opts), do: :ok

  defp complete(store, batch, holder, outcome, opts, store_opts) do
    case store.complete_batch(batch.id, holder, outcome, store_opts) do
      :ok ->
        GroupTriage.persist_context(batch, outcome, opts)
        reconcile_investigation(batch, outcome, opts)
        {batch.id, outcome.state}

      {:error, reason} ->
        Logger.warning("group_triage_complete_failed reason=#{inspect(reason)}")
        {batch.id, "unsettled"}
    end
  end
end
