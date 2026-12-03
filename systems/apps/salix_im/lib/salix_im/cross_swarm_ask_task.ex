defmodule SalixIM.CrossSwarmAskTask do
  @moduledoc """
  Settles a cross-Swarm ask from its Task in the target Group
  (`SalixIM.TaskPlacement.create_cross_swarm_ask_task_conversation/4`,
  `BridgeForTeams.CrossSwarmAsks`).

  The Task's immutable `metadata.cross_swarm_ask.ask_id`, written only by
  that create, names the ask. Its Router is silent, so the Task goes into
  review by itself once its Worker published a result
  (`SalixIM.TaskWorkerWatch.self_reviewing?/1`). Its status publication
  (`SalixIM.ConversationActor`) calls `settle/2`: on `ready_for_review` or
  `completed` the Worker's last result is the draft answer, the only thing
  of the target Group that CFT receives. `failed`, `cancelled` and
  `archived` settle with no draft. A Worker that stops without a result for
  a reason other than a recoverable stall settles it as `stopped`
  (`stopped/2`).

  CFT answers `:ok` for any settlement after the first, and checks that the
  Group and Task are the ask's own: a Task that names an ask it was not made
  for settles nothing. A refused call fails the publication, which is
  retried from its recovery row.
  """

  alias SalixIM.ConversationMessage
  alias SalixIM.Ports.CrossSwarmAsks

  @settled ~w(ready_for_review completed failed cancelled archived)
  @with_result ~w(ready_for_review completed)
  # Stalls the watch goes on checking: the Task may still start.
  @recoverable_stalls ~w(cannot_start vm_not_ready)

  @doc """
  Settles the ask of Task `conversation` (its raw record, as published) when
  its status is settled. `recent_messages` reads its latest Messages and is
  called only for a status with a result. `:ok`, or an error to retry.
  """
  def settle(conversation, recent_messages) when is_function(recent_messages, 0) do
    case target(conversation) do
      {:ok, ask_id, status} ->
        with {:ok, draft} <- draft(conversation, status, recent_messages) do
          report(conversation, ask_id, status, draft)
        end

      :none ->
        :ok
    end
  end

  @doc """
  The Task's Worker stopped without a result for `reason`
  (`SalixIM.TaskWorkerWatch`). Anything but a recoverable stall settles the
  ask with no draft. `:ok`, or an error to retry.
  """
  def stopped(conversation, reason) do
    if SalixIM.Conversations.cross_swarm_ask_task?(conversation) and
         to_string(reason) not in @recoverable_stalls do
      report(conversation, ask_id(conversation), "stopped", "")
    else
      :ok
    end
  end

  defp target(%{"kind" => "agent_task", "status" => status} = conversation)
       when status in @settled do
    if SalixIM.Conversations.cross_swarm_ask_task?(conversation) do
      status = if status == "archived", do: "cancelled", else: status
      {:ok, ask_id(conversation), status}
    else
      :none
    end
  end

  defp target(_conversation), do: :none

  defp ask_id(conversation), do: get_in(conversation, ["metadata", "cross_swarm_ask", "ask_id"])

  defp report(conversation, ask_id, status, draft) do
    CrossSwarmAsks.task_settled(%{
      "ask_id" => ask_id,
      "group_id" => conversation["agent_group_id"],
      "conversation_id" => conversation["conversation_id"],
      "status" => status,
      "draft" => draft
    })
  end

  defp draft(_conversation, status, _recent) when status not in @with_result, do: {:ok, ""}

  defp draft(conversation, _status, recent_messages) do
    worker = conversation["task_worker_agent_id"]

    case recent_messages.() do
      {:ok, messages} when is_list(messages) ->
        result =
          messages
          |> Enum.filter(&worker_result?(&1, worker))
          |> Enum.max_by(&(&1["seq"] || 0), fn -> nil end)

        text =
          case result do
            %{"content" => content} -> String.trim(ConversationMessage.text_content(content))
            nil -> ""
          end

        {:ok, text}

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:task_messages_unreadable, other}}
    end
  end

  defp worker_result?(%{"actor_type" => "agent", "agent_id" => agent_id} = message, agent_id)
       when is_binary(agent_id),
       do: not SalixIM.ConversationMilestone.only_milestones?(message["content"])

  defp worker_result?(_message, _worker), do: false
end
