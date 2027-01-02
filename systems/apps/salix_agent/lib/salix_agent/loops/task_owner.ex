defmodule SalixAgent.Loops.TaskOwner do
  @moduledoc """
  A Task Loop's port to its Task's Conversation owner.

  Wakes enter the Task's existing internal Message log, so ordinary
  Conversation delivery takes them to the same Worker Session. The Loop row
  holds every fact of the Loop; the Task only shows it.

  A Loop that ends keeps `task_settle_pending` on its row until the Task
  owner has taken the end (`loop_ended/2`): the Task gets the status that
  the end implies, at most once. The Reconciler retries a bounded page of
  them each sweep.

  A Worker that settles an activation of only one Task's Messages with
  `end_turn(outcome: "done", no_reply: true)` reports it through `quiet/4`.
  The Task owner records it only when every source is a run wake of the
  Task's Loop, a follow-up of the Task's Router, or a faultless
  `task_worker_nudge` whose open delegations are only unchanged Loop run
  wakes (recording the original wake's `seq`), so `SalixIM.TaskWorkerWatch`
  does not remind the Worker of it. A Worker on an external runtime (CMFT)
  reports only run wakes or that faultless system reminder (never ordinary
  Router follow-ups), with the `loop.quiet` tool
  (`SalixAgent.Tools.Loops.quiet/2`).

  No caller holds a Loop row lock while it calls this port.
  """
  require Logger
  alias SalixStore.Loops, as: Store

  @type loop :: %{required(String.t()) => term()}
  @callback loop_wake(loop(), map(), String.t()) ::
              {:ok, :created | :duplicate | :skipped} | {:error, term()}
  @callback loop_ended(loop(), map()) :: :ok | {:error, term()}
  @callback loop_worker(loop()) :: {:ok, String.t()} | {:error, term()}
  @callback loop_quiet(loop(), String.t(), String.t(), [String.t()]) ::
              {:ok, integer()} | {:error, term()}
  @optional_callbacks loop_quiet: 4

  @doc "Deliver a wake of a Task Loop into its Task, or `:default` for any other Loop."
  def wake(record, payload, source_id) do
    if task_loop(record),
      do: invoke(record, :loop_wake, [payload, source_id]),
      else: :default
  end

  @doc "The Session of the Task Loop's Worker in its Task now, or why there is none."
  def worker_session(record), do: invoke(record, :loop_worker, [])

  @doc """
  Tell the Task (`loop` with its `group_id` and `conversation_id`) that its
  Worker `agent_id` in `session_id` settled the Messages `source_ids` (Loop
  run wakes or Router follow-ups) without a reply. The caller's commit is
  durable already: this never raises, and a failure only leaves the stop to
  the Task's reminder.
  """
  def quiet(
        %{"group_id" => group_id, "conversation_id" => conversation_id} = loop,
        agent_id,
        session_id,
        [_ | _] = source_ids
      )
      when is_binary(group_id) and is_binary(conversation_id) and is_binary(agent_id) and
             is_binary(session_id) do
    with module when is_atom(module) and not is_nil(module) <-
           SystemsRuntime.get_env(:salix_agent, :loop_task_owner_mod),
         true <- Code.ensure_loaded?(module) and function_exported?(module, :loop_quiet, 4) do
      case module.loop_quiet(loop, agent_id, session_id, source_ids) do
        {:ok, _seq} = ok ->
          ok

        {:error, reason} when reason in [:not_quiet, :not_found] ->
          {:error, reason}

        other ->
          Logger.warning("Task Loop quiet record failed: #{inspect(failure(other))}")
          {:error, :task_owner_unavailable}
      end
    else
      _ -> {:error, :task_owner_unavailable}
    end
  rescue
    error ->
      Logger.warning("Task Loop quiet record failed: #{inspect(error.__struct__)}")
      {:error, :task_owner_unavailable}
  catch
    kind, _reason ->
      Logger.warning("Task Loop quiet record failed: #{inspect(kind)}")
      {:error, :task_owner_unavailable}
  end

  def quiet(_loop, _agent_id, _session_id, _source_ids), do: {:error, :not_quiet}

  @doc """
  The Task (`group_id`, `conversation_id`) when every origin in `origins`
  is the Loop of that one Task, or nil.
  """
  def task_loop_from_origins(origins), do: task_from_origins(origins, ["loop"])

  @doc """
  The Task when every origin is a Loop wake or an internal Message of that
  one Task, or nil. The Task owner decides which of them settle silently.
  """
  def task_from_origins(origins), do: task_from_origins(origins, ["loop", "internal"])

  defp task_from_origins([_ | _] = origins, providers) do
    with true <- Enum.all?(origins, &(&1["provider"] in providers)),
         [
           %{
             "conversation_kind" => "agent_task",
             "conversation_id" => conversation_id,
             "agent_group_id" => group_id
           }
         ]
         when is_binary(conversation_id) and is_binary(group_id) <-
           Enum.uniq_by(
             origins,
             &{&1["conversation_kind"], &1["conversation_id"], &1["agent_group_id"]}
           ) do
      %{"group_id" => group_id, "conversation_id" => conversation_id}
    else
      _ -> nil
    end
  end

  defp task_from_origins(_origins, _providers), do: nil

  # Only the reason's tag: an error term may carry identifiers.
  defp failure({:error, {tag, _detail}}) when is_atom(tag), do: tag
  defp failure({:error, reason}) when is_atom(reason), do: reason
  defp failure(_other), do: :unexpected_reply

  @doc "Tell the Task of an ended Loop now; the Reconciler retries a failure."
  def settle_soon(%{"task_settle_pending" => true} = record) do
    {:ok, _pid} = SystemsRuntime.Task.start(fn -> settle(record) end)
    :ok
  end

  def settle_soon(_record), do: :ok

  @doc "Hand the end of the Loop to its Task, then clear the pending flag."
  def settle(%{"task_settle_pending" => true} = record) do
    fact = Map.take(record, ["ended_reason", "ended_at", "run_count", "max_runs", "ends_at"])

    with :ok <- invoke(record, :loop_ended, [fact]) do
      case Store.update(record["id"], fn current ->
             if current["task_settle_pending"] == true and current["status"] == "ended",
               do: {:ok, Map.put(current, "task_settle_pending", false)},
               else: {:unchanged, current}
           end) do
        {:ok, _current} -> :ok
        {:error, :not_found} -> :ok
        error -> error
      end
    end
  end

  def settle(_record), do: :ok

  @doc "One recovery page per sweep; a failed row cannot starve later rows."
  def reconcile_settles(cursor) do
    case Store.unsettled_task_ends(cursor, 20) do
      {:ok, []} ->
        nil

      {:ok, rows} ->
        Enum.each(rows, &settle/1)
        List.last(rows)["id"]

      {:error, _} ->
        cursor
    end
  end

  defp invoke(record, callback, args) do
    with %{} = loop <- task_loop(record),
         module when not is_nil(module) <-
           SystemsRuntime.get_env(:salix_agent, :loop_task_owner_mod) do
      apply(module, callback, [loop | args])
    else
      nil -> if(task_loop(record), do: {:error, :task_owner_unavailable}, else: :ok)
    end
  rescue
    error ->
      Logger.warning("Task Loop owner call failed: #{inspect(error.__struct__)}")
      {:error, :task_owner_unavailable}
  catch
    _, _ -> {:error, :task_owner_unavailable}
  end

  defp task_loop(record) do
    case field(record, "task_conversation_id") do
      task when is_binary(task) ->
        %{
          "group_id" => field(record, "group_id"),
          "conversation_id" => task,
          "loop_id" => field(record, "id") || field(record, "loop_id"),
          "agent_id" => field(record, "agent_id"),
          "session_id" => field(record, "session_id")
        }
        |> Map.reject(fn {_key, value} -> is_nil(value) end)

      _ ->
        nil
    end
  end

  defp field(record, key),
    do: Map.get(record, key) || Map.get(record, String.to_existing_atom(key))
end
