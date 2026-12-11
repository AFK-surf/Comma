defmodule SalixIM.GroupTriageTask do
  @moduledoc """
  Settles a group triage batch from its private investigation Task
  (`SalixIM.TaskPlacement.create_group_triage_task_conversation/4`,
  `SalixIM.GroupTriage`).

  The Task's `metadata.group_triage.batch_id`, written only by that create,
  names the batch. Its Router is silent, so the Task goes into review by
  itself once its read-only Worker (`SalixAgent.GroupTriagePolicy`) published
  a result (`SalixIM.TaskWorkerWatch.self_reviewing?/1`). Its status
  publication (`SalixIM.ConversationActor`) calls `settle/2`:

  * `ready_for_review` or `completed`: the Worker's last result is one JSON
    decision. A valid `reply` becomes the batch's draft, which the worker
    checks against the chat before it answers; `silence`, no result, or
    anything else settles the batch with nothing written to the chat.
  * `failed`, `cancelled` and `archived` settle it with nothing written.

  A Worker that stops without a result for a reason other than a recoverable
  stall settles it the same way (`stopped/2`).

  Only a batch of the Task's own Group, naming this Task and still
  `investigating`, moves (`settle_investigation/5` of the store of the
  Task's provider, `SalixIM.GroupTriage.store/1`):
  a settlement asked again changes nothing. Nothing here writes to the chat.
  A refused store call fails the publication, which is retried from its
  recovery row.
  """

  require Logger

  alias SalixIM.{ConversationMessage, Conversations, GroupTriage}

  @settled ~w(ready_for_review completed failed cancelled archived)
  @with_result ~w(ready_for_review completed)
  # Stalls the watch goes on checking: the Task may still start.
  @recoverable_stalls ~w(cannot_start vm_not_ready)
  # Where the decision may start, from the end: bounds the parse of a long result.
  @max_object_starts 64

  @doc """
  Settles the batch of Task `conversation` (its raw record, as published)
  when its status is settled. `recent_messages` reads its latest Messages and
  is called only for a status with a result. `:ok`, or an error to retry.
  """
  def settle(conversation, recent_messages) when is_function(recent_messages, 0) do
    case conversation do
      %{"kind" => "agent_task", "status" => status} when status in @settled ->
        if Conversations.group_triage_task?(conversation) do
          with {:ok, result} <- result(conversation, status, recent_messages) do
            report(conversation, result)
          end
        else
          :ok
        end

      _other ->
        :ok
    end
  end

  @doc """
  The Task's Worker stopped without a result for `reason`
  (`SalixIM.TaskWorkerWatch`). Anything but a recoverable stall settles the
  batch with nothing written to the chat. `:ok`, or an error to retry.
  """
  def stopped(conversation, reason) do
    if Conversations.group_triage_task?(conversation) and
         to_string(reason) not in @recoverable_stalls,
       do: report(conversation, :failed),
       else: :ok
  end

  @doc """
  Settles the batch of investigation Task `conversation_id` of Group
  `group_id` from the Task's current status, right after the batch recorded
  that Task (`SalixIM.GroupTriage.Worker`): a Task that settled before then
  found no `investigating` batch, and its publication will not come again.
  The investigation sweep (`take_investigations/2` of each store)
  calls it again for a batch still `investigating`, so a failed read or
  settlement is retried. `read` answers `{:ok, conversation,
  recent_messages}` for the Task (the store by default), `recent_messages`
  read only for a status with a result. Answers `:ok` (a settlement asked
  twice changes nothing), `:missing` when the Task is gone, or an error.
  """
  def reconcile(group_id, conversation_id, read \\ &read_task/2) do
    case read.(group_id, conversation_id) do
      {:ok, %{} = conversation, recent_messages} ->
        with {:error, reason} = error <- settle(conversation, recent_messages) do
          Logger.warning("group_triage_reconcile_failed reason=#{inspect(reason)}")
          error
        end

      {:error, :not_found} ->
        :missing

      other ->
        Logger.warning("group_triage_reconcile_unreadable reason=#{inspect(other)}")
        {:error, :task_unreadable}
    end
  rescue
    exception ->
      Logger.warning("group_triage_reconcile_failed #{inspect(exception.__struct__)}")
      {:error, :reconcile_failed}
  end

  defp read_task(group_id, conversation_id) do
    with {:ok, conversation} <-
           Conversations.get_group_conversation_record(group_id, conversation_id) do
      {:ok, conversation,
       fn ->
         Conversations.list_group_conversation_messages(group_id, conversation_id,
           tail: SalixIM.ChildTaskReport.message_window()
         )
       end}
    end
  end

  defp report(conversation, result) do
    provider = get_in(conversation, ["metadata", "group_triage", "provider"])

    GroupTriage.store(provider).settle_investigation(
      to_string(conversation["agent_group_id"]),
      get_in(conversation, ["metadata", "group_triage", "batch_id"]),
      to_string(conversation["conversation_id"]),
      result
    )
  end

  defp result(_conversation, status, _recent) when status not in @with_result,
    do: {:ok, :failed}

  defp result(conversation, _status, recent_messages) do
    worker = conversation["task_worker_agent_id"]

    case recent_messages.() do
      {:ok, messages} when is_list(messages) ->
        messages
        |> Enum.filter(&worker_result?(&1, worker))
        |> Enum.max_by(&(&1["seq"] || 0), fn -> nil end)
        |> decision()
        |> then(&{:ok, &1})

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:task_messages_unreadable, other}}
    end
  end

  # The Worker ends with one JSON decision; only a valid reply is a draft.
  defp decision(%{"content" => content}) do
    with {:ok, raw} <- last_object(ConversationMessage.text_content(content)),
         {:ok, %{kind: "reply", text: text}} <- GroupTriage.validate(raw) do
      {:reply, text}
    else
      _silent_or_invalid -> :silent
    end
  end

  defp decision(nil), do: :silent

  # The final decision: the JSON object that ends the text, at its last `}`
  # (only whitespace and one closing code fence may follow), starting at the
  # latest `{` that makes it whole, so braces in the prose before it, or a
  # code fence around it, do not hide it. Text after it, such as a draft
  # taken back, is no final decision.
  defp last_object(text) do
    with [_ | _] = closes <- :binary.matches(text, "}"),
         {close, 1} = List.last(closes),
         true <-
           Regex.match?(
             ~r/\A\s*(```\s*)?\z/u,
             binary_part(text, close + 1, byte_size(text) - close - 1)
           ) do
      text
      |> :binary.matches("{")
      |> Enum.map(fn {open, 1} -> open end)
      |> Enum.filter(&(&1 < close))
      |> Enum.reverse()
      |> Enum.take(@max_object_starts)
      |> Enum.find_value(:none, fn open ->
        case Jason.decode(binary_part(text, open, close - open + 1)) do
          {:ok, %{"kind" => _} = object} -> {:ok, object}
          _not_whole -> nil
        end
      end)
    else
      _no_final_object -> :none
    end
  end

  defp worker_result?(%{"actor_type" => "agent", "agent_id" => agent_id} = message, agent_id)
       when is_binary(agent_id),
       do: not SalixIM.ConversationMilestone.only_milestones?(message["content"])

  defp worker_result?(_message, _worker), do: false
end
