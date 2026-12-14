defmodule SalixIM.TaskRequestTask do
  @moduledoc """
  The Task a Workspace owner made by accepting another person's Task Request
  (`SalixIM.Conversations.task_request_task?/1`).

  Its Router is its delegator in name only: it receives no message and no
  status of the Task (`SalixIM.TaskConversationInput`), and the owner's Router
  chat never hears of it. The Task goes into review by itself once its Worker
  published a result (`SalixIM.TaskWorkerWatch.self_reviewing?/1`, and
  `SalixIM.StationTaskWatch` for a station's Worker); Comma sends that result
  back to the requester directly, or keeps it as a draft the owner reviews for
  a request from an organization's chat (`CommaWeb.TaskRequestReceipts`). A
  Worker that stops without a result for a
  reason other than a recoverable stall fails the Task (`stopped/4`), so the
  owner sees it in the Inbox instead of a Task that stays in progress.
  """

  alias SalixIM.{ConversationActor, ConversationMessage, Conversations, TaskWorkerWatch}

  # Stalls the watch goes on checking: the Task may still start.
  @recoverable_stalls ~w(cannot_start vm_not_ready)
  @terminal_sandbox_interruptions ~w(sandbox_failed sandbox_lost billing billing_unavailable)

  @doc "Whether a stop reason leaves the Task to start later."
  def recoverable_stall?(reason), do: to_string(reason) in @recoverable_stalls

  @doc "Sandbox interruption reasons that end the Task's current round without a result."
  def terminal_sandbox_interruptions, do: @terminal_sandbox_interruptions

  @doc "Whether `message` is a station `task_turn_failed` notice."
  def turn_failed_message?(message),
    do: get_in(message, ["metadata", "message_type"]) == "task_turn_failed"

  @doc "Whether `message` is a station `task_run_blocked` notice."
  def run_blocked_message?(message),
    do: get_in(message, ["metadata", "message_type"]) == "task_run_blocked"

  @doc "Whether `message` is a station `task_turn_stopped` notice (explicit stop while running or waiting)."
  def turn_stopped_message?(message),
    do:
      get_in(message, ["metadata", "message_type"]) == "task_turn_stopped" or
        get_in(message, ["metadata", "station_notice"]) == "stopped"

  @doc "Whether `message` is a generic station notice (e.g. checkout failure), never a Worker reply."
  def station_notice_message?(message),
    do: get_in(message, ["metadata", "station_notice"]) == true

  @doc "Whether `message` is any station notice that is never a Worker reply."
  def non_reply_notice?(message),
    do:
      turn_failed_message?(message) or
        turn_stopped_message?(message) or
        run_blocked_message?(message) or
        station_notice_message?(message)

  @doc "The terminal interruption reason carried by `message`, or `nil`."
  def terminal_interruption_reason(message) do
    kind = get_in(message, ["metadata", "kind"])
    sandbox_interruption = get_in(message, ["metadata", "sandbox_interruption"])

    cond do
      kind == "sandbox_notice" and sandbox_interruption in @terminal_sandbox_interruptions ->
        sandbox_interruption

      get_in(message, ["metadata", "worker_task_failure"]) == true ->
        "worker_task_failure"

      turn_failed_message?(message) ->
        "task_turn_failed"

      turn_stopped_message?(message) ->
        "task_turn_stopped"

      true ->
        nil
    end
  end

  @doc """
  The highest Conversation message seq answered by `message`: prefers
  server-sealed `task_request_source_seq`, else station `answered_through_seq`
  (including `0`), else `nil` for legacy senders without either field.
  """
  def source_seq(message) do
    case get_in(message, ["metadata", "task_request_source_seq"]) do
      seq when is_integer(seq) ->
        seq

      _ ->
        case get_in(message, ["metadata", "answered_through_seq"]) do
          seq when is_integer(seq) -> seq
          _ -> nil
        end
    end
  end

  @doc "Whether `message` explicitly belongs to an earlier epoch than `epoch`."
  def stale_for_epoch?(message, epoch) do
    src = source_seq(message)
    is_integer(src) and src >= 0 and is_integer(epoch) and epoch > 0 and src < epoch
  end

  @doc """
  Advances the authoritative `metadata.task_request` state in `ConversationActor`
  atomically with each newly committed Message. Never modifies `first_result_seq`.
  """
  def advance_state(conversation, rec, participant, participant_identity_state, committed_seq)
      when is_integer(committed_seq) and committed_seq > 0 do
    tr = get_in(conversation, ["metadata", "task_request"]) || %{}

    if Conversations.task_request_task?(conversation) do
      by_worker? =
        (is_map(participant) and participant["actor_type"] == "agent" and
           participant["role_label"] == "worker") or
          (is_binary(conversation["task_worker_agent_id"]) and
             rec["agent_id"] == conversation["task_worker_agent_id"])

      kind = get_in(rec, ["metadata", "kind"])
      sandbox_interruption = get_in(rec, ["metadata", "sandbox_interruption"])
      msg_type = get_in(rec, ["metadata", "message_type"])

      watch_msg? =
        msg_type in [
          TaskWorkerWatch.nudge_type(),
          TaskWorkerWatch.notify_type(),
          TaskWorkerWatch.status_type()
        ]

      current_epoch = active_pending_epoch(conversation) || 0
      src_seq = source_seq(rec)
      stale_for_epoch? = stale_for_epoch?(rec, current_epoch)

      cond do
        kind == "sandbox_notice" and sandbox_interruption in @terminal_sandbox_interruptions ->
          tr
          |> Map.delete("pending_result_seq")
          |> Map.delete("pending_result_at")
          |> Map.put("pending_interruption", %{
            "reason" => sandbox_interruption,
            "seq" => committed_seq
          })

        get_in(rec, ["metadata", "worker_task_failure"]) == true ->
          if stale_for_epoch? do
            tr
          else
            tr
            |> Map.delete("pending_result_seq")
            |> Map.delete("pending_result_at")
            |> Map.put("pending_interruption", %{
              "reason" => "worker_task_failure",
              "seq" => committed_seq
            })
          end

        turn_failed_message?(rec) ->
          if stale_for_epoch? do
            tr
          else
            tr
            |> Map.delete("pending_result_seq")
            |> Map.delete("pending_result_at")
            |> Map.put("pending_interruption", %{
              "reason" => "task_turn_failed",
              "seq" => committed_seq
            })
          end

        turn_stopped_message?(rec) ->
          if stale_for_epoch? do
            tr
          else
            tr
            |> Map.delete("pending_result_seq")
            |> Map.delete("pending_result_at")
            |> Map.put("pending_interruption", %{
              "reason" => "task_turn_stopped",
              "seq" => committed_seq
            })
          end

        run_blocked_message?(rec) ->
          if is_integer(src_seq) and src_seq > 0 and current_epoch > 0 and
               src_seq < current_epoch do
            tr
          else
            tr
            |> Map.delete("pending_result_seq")
            |> Map.delete("pending_result_at")
          end

        SalixIM.ConversationMilestone.only_milestones?(rec["content"]) or
          kind in ["sandbox_notice", "cloud_vm_notice"] or
          station_notice_message?(rec) or
          watch_msg? or
            get_in(rec, ["metadata", "context_only"]) == true ->
          tr

        by_worker? ->
          if stale_for_epoch? do
            tr
          else
            next =
              tr
              |> Map.delete("pending_interruption")
              |> Map.put("pending_result_seq", committed_seq)

            case timestamp_ms(rec["created_at"]) do
              at when is_integer(at) -> Map.put(next, "pending_result_at", at)
              nil -> Map.delete(next, "pending_result_at")
            end
          end

        delegation_to_worker?(conversation, rec, msg_type, participant_identity_state) ->
          tr
          |> Map.delete("pending_result_seq")
          |> Map.delete("pending_result_at")
          |> Map.delete("pending_interruption")
          |> Map.put("pending_epoch_seq", committed_seq)

        true ->
          tr
      end
    else
      tr
    end
  end

  defp delegation_to_worker?(conversation, rec, msg_type, participant_identity_state) do
    loop_router_note? =
      is_binary(conversation["created_by_agent_id"]) and
        rec["agent_id"] == conversation["created_by_agent_id"] and
        msg_type != "task_command" and
        SalixIM.TaskLoop.loop_runs?(conversation)

    if loop_router_note? do
      false
    else
      active_worker_pids = active_worker_pids(participant_identity_state)

      case active_worker_pids do
        [] ->
          true

        pids ->
          case get_in(rec, ["metadata", "wake_targets"]) do
            targets when is_list(targets) ->
              Enum.any?(targets, &(&1 in pids))

            _ ->
              Enum.any?(pids, &ConversationMessage.addressed_to?(&1, rec))
          end
      end
    end
  end

  defp active_worker_pids(%{memberships: %{} = memberships}) do
    memberships
    |> Map.values()
    |> Enum.filter(fn p ->
      p["actor_type"] == "agent" and p["role_label"] == "worker" and p["state"] != "inactive" and
        is_binary(p["participant_id"]) and p["participant_id"] != ""
    end)
    |> Enum.map(& &1["participant_id"])
  end

  defp active_worker_pids(_other), do: []

  @doc "Whether `conversation` has authoritative task-request state tracked by `ConversationActor`."
  def tracked?(conversation) do
    case get_in(conversation, ["metadata", "task_request"]) do
      %{} = tr ->
        Map.has_key?(tr, "pending_epoch_seq") or
          Map.has_key?(tr, "pending_result_seq") or
          Map.has_key?(tr, "pending_interruption")

      _ ->
        false
    end
  end

  @doc "The active terminal interruption (`%{\"reason\" => reason, \"seq\" => seq}`) above `run_ended_seq`, or `nil`."
  def active_interruption(conversation) do
    floor = run_floor(conversation)

    case get_in(conversation, ["metadata", "task_request", "pending_interruption"]) do
      %{"reason" => reason, "seq" => seq} = interruption
      when is_binary(reason) and is_integer(seq) and seq > floor ->
        interruption

      _ ->
        nil
    end
  end

  @doc "The active terminal sandbox interruption above `run_ended_seq`, or `nil`."
  def active_sandbox_interruption(conversation) do
    case active_interruption(conversation) do
      %{"reason" => reason} = interruption when reason in @terminal_sandbox_interruptions ->
        interruption

      _ ->
        nil
    end
  end

  @doc "The active pending Worker result `{seq, at_ms}` above `run_ended_seq` when no interruption supersedes it, or `nil`."
  def active_pending_result(conversation) do
    floor = run_floor(conversation)

    if active_interruption(conversation) == nil do
      case get_in(conversation, ["metadata", "task_request"]) do
        %{"pending_result_seq" => seq} = tr when is_integer(seq) and seq > floor ->
          {seq, tr["pending_result_at"]}

        _ ->
          nil
      end
    else
      nil
    end
  end

  @doc "The active delegation epoch seq above `run_ended_seq`, or `nil`."
  def active_pending_epoch(conversation) do
    floor = run_floor(conversation)

    case get_in(conversation, ["metadata", "task_request", "pending_epoch_seq"]) do
      epoch when is_integer(epoch) and epoch > floor -> epoch
      _ -> nil
    end
  end

  @doc "The immutable first-round result seq frozen when the Task first entered review or completed, or `nil`."
  def first_result_seq(conversation) do
    case get_in(conversation, ["metadata", "task_request", "first_result_seq"]) do
      seq when is_integer(seq) and seq > 0 -> seq
      _ -> nil
    end
  end

  defp run_floor(conversation) do
    case conversation["run_ended_seq"] do
      seq when is_integer(seq) and seq > 0 -> seq
      _ -> 0
    end
  end

  defp timestamp_ms(value) when is_integer(value) and value > 10_000_000_000, do: value
  defp timestamp_ms(value) when is_integer(value) and value > 1_000_000_000, do: value * 1_000
  defp timestamp_ms(_value), do: nil

  @doc """
  The Task's Worker stopped without a result for `reason`. Anything but a
  recoverable stall fails the Task of a request through its owner `owner`
  (the Conversation's actor), while its latest Message is still `tail_seq` or
  while `opts[:interruption_seq]` matches the Task's active terminal
  interruption. `:ok` when the Task failed, `:unchanged` when the stop is none
  of its concern (another Task, a recoverable stall, a Task no longer active),
  `:stale` when the Task is still active and rejected the stop, or an error to
  retry.
  """
  def stopped(owner, conversation, reason, tail_seq, opts \\ []) when is_integer(tail_seq) do
    if Conversations.task_request_task?(conversation) and not recoverable_stall?(reason) do
      case ConversationActor.task_request_worker_stopped(
             owner,
             tail_seq,
             opts[:interruption_seq]
           ) do
        {:ok, "failed"} -> :ok
        {:ok, "active"} -> :stale
        {:ok, _status} -> :unchanged
        {:error, _reason} = error -> error
      end
    else
      :unchanged
    end
  end

  @doc """
  What the Worker of such a Task is told with each Message it is given: whose
  request it is, and where its final reply goes. `""` for any other delivery.
  """
  def worker_guidance(%{
        "participant_role_label" => "worker",
        "conversation_kind" => "agent_task",
        "conversation_task_request" => %{} = request
      }),
      do: guidance(request)

  def worker_guidance(_delivery), do: ""

  @doc """
  The same words for a Worker on a station or in a sandbox, which reads the
  Task from its Messages (`SalixWeb.StationTasks`): `""` unless
  `conversation` is such a Task.
  """
  def station_worker_guidance(conversation) do
    if Conversations.task_request_task?(conversation),
      do: guidance(conversation["metadata"]["task_request"]),
      else: ""
  end

  @text_only "The requester gets only the words of your final reply, never the files of " <>
               "this Task: put everything they need in clear, complete text."

  defp guidance(%{"cft_personal" => true}) do
    "This Task comes from a request asked in an organization's chat. Your final reply is " <>
      "kept as a draft: the owner of this workspace reviews it before it goes to that chat. " <>
      "Keep it short and clear, and leave out private details of this workspace that the " <>
      "chat does not need."
  end

  defp guidance(%{"own_request" => true, "cft_personal" => false}) do
    "This Task comes from a request the owner of this workspace sent from a chat app. " <>
      "Your final reply goes back to that chat as it is, as soon as you finish. " <>
      @text_only <>
      " Keep it short and clear, and leave out private details of this workspace that the " <>
      "chat does not need."
  end

  defp guidance(%{"own_request" => false} = request) do
    "This Task comes from a Task request of #{requester(request)}. Your final reply goes " <>
      "back to them as it is, as soon as you finish. " <>
      @text_only <>
      " Keep it short and clear, and leave out private details of this workspace that " <>
      "they do not need to see."
  end

  # A Task accepted before its request said where the reply goes.
  defp guidance(request) do
    "This Task comes from a Task request of #{requester(request)}. Your final reply may " <>
      "go back to the requester as it is, or wait as a draft for the owner of this " <>
      "workspace. " <>
      @text_only <>
      " Keep it short and clear, and leave out private details of this workspace that " <>
      "the requester does not need to see."
  end

  defp requester(request) do
    case request["sender_name"] do
      name when is_binary(name) and name != "" -> Jason.encode!(name)
      _ -> "another person"
    end
  end
end
