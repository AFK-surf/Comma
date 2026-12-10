defmodule SalixIM.ChildTaskReport do
  @moduledoc """
  Reports a Worker's child Task back into the Task it was made from.

  A Worker's child Task (`SalixIM.Provider.Internal`) carries the top-level
  field `worker_child_task`: `%{"origin_task_conversation_id" => <the
  Worker's own Task>, "report_to" => "router" | "parent_task"}`, with
  `"dedup" => %{"key", "command_digest"}` for a `dedup_key` create. Only a
  Task create writes it (`SalixIM.TaskConversationInput` through
  `SalixIM.ConversationServer.create_task/3`), as `task_materialization`: a
  generic Conversation create ignores it, and a generic update cannot change
  it (a node with this module refuses the update; an older node ignores the
  unknown field). It alone decides three things: where a report goes
  (`report_origin/1`), that the Task creates no Task (`worker_child?/1`), and
  the command its `dedup_key` names (`dedup_digest/1`). The child's
  `source_refs` (`report_to`, `origin_task_conversation_id`, `dedup`) are
  provenance; only for a Task from before the field do the Task depth and
  `dedup_key` checks fall back to them. With `report_to: "parent_task"` the
  owner of the new Task makes its Router a silent delegator as it writes the
  field (`SalixIM.ConversationActor`), so a child Task made by an older
  node, which writes neither, is an ordinary Task whose result the Router
  delivers: it is never left with nobody to report to. When the child goes into review
  or ends, its status publication
  (`SalixIM.ConversationActor.publish_conversation_status/2`) calls
  `notify_parent/2`, which appends one system Message,
  `message_type: "child_task_report"`, to the origin Task's primary Worker:
  the child's id, title, status and the head of its Worker's last result.
  A Worker inside Salix is woken by it; a sandbox Task in review is reopened
  by it and its sandbox is given the Message (`SalixWeb.StationTasks`).

  ## Protocol assumptions (no formal model; see systems/AGENTS.md)

    * Reported statuses: `ready_for_review`, `completed`, `failed` and
      `cancelled`. One Message per child, status and status publication
      version (`provider_status_version`): its idempotency key. A status
      published again (recovery, a crash between the append and the
      publication's end) appends nothing new, also when the child's Messages
      changed since and the report would read differently: the first stands.
    * A failed append fails the publication, which is retried from its
      recovery row like the rest of it (`SalixIM.TaskLoop.converge/1`).
    * An origin Task that is gone, archived or ended, or that has no active
      primary Worker, is told nothing and the publication succeeds: there is
      nobody to report to, and retrying would never end. The origin Task's
      actor decides that and appends the report in one call
      (`SalixIM.ConversationServer.append_child_task_report/3`).
    * The child's Messages are read through its own Store by the caller (the
      child's actor), never through `SalixIM.Conversations`, which would call
      that same actor back. The origin Task is another actor. A read that
      fails fails the publication, to be retried: no report is written
      without the result.
    * A child Task an older node made has no `worker_child_task`: its depth
      and `dedup_key` command fall back to its `source_refs`
      (`SalixIM.Provider.Internal`). If an older node's generic update took
      them away, nothing durable tells it from a root Task, and it behaves
      as before this module; a `dedup_key` create whose `source_refs.dedup`
      was lost is refused as a conflict when asked again under its key.
    * Limits. A node from before this module writes no `worker_child_task`
      and publishes a child Task's status without a report, and its actors
      take a generic update of the provenance `source_refs`; neither can
      write or change `worker_child_task`, so no report goes to a Task that
      did not create the child. Reports come only once every node that can
      own the Group's Conversations runs this module: roll it out to every
      node before Workers rely on them. Recovery publishes a
      Conversation's latest status version only: when the origin Task cannot
      be reached while the child Task moves through several statuses, the
      report is of the latest, and the statuses in between are not reported.
      A child Task in `ready_for_review` stays there, for its parent Task's
      Worker (whose follow-up via `im_api.internal.send_message` is authored as
      the child's silent delegator and reopens it to `active`), a person, or the
      Router to continue or end; its report does not end it.
  """

  require Logger

  alias SalixIM.{ConversationMessage, ConversationServer}
  alias SalixIM.Provider.Util
  alias SalixStore.Ids

  @message_type "child_task_report"
  @reported ~w(ready_for_review completed failed cancelled)
  @summary_bytes 2_048
  @title_bytes 256
  @message_window 50
  # Stalls the watches go on checking: the child Task may still start.
  @recoverable_stalls ~w(cannot_start vm_not_ready)

  @doc "The `message_type` of a report in the origin Task."
  def message_type, do: @message_type

  @doc """
  The Task that child Task `conversation` reports to, from its immutable
  top-level `worker_child_task` with `report_to: "parent_task"`:
  `{:ok, origin_id}`, or `:none`.
  """
  def report_origin(
        %{"worker_child_task" => %{"report_to" => "parent_task"} = child} = conversation
      ),
      do: worker_child_origin(conversation, child)

  def report_origin(_conversation), do: :none

  @doc "Whether child Task `conversation` reports to the Task it was made from."
  def reports_to_parent?(conversation), do: match?({:ok, _origin}, report_origin(conversation))

  @doc """
  Whether Task `conversation` is a Worker's child Task, by its immutable
  `worker_child_task` (either `report_to`). A Task from before that field
  says so in its `source_refs` only (`SalixIM.Provider.Internal`).
  """
  def worker_child?(%{"worker_child_task" => %{} = child} = conversation),
    do: match?({:ok, _origin}, worker_child_origin(conversation, child))

  def worker_child?(_conversation), do: false

  @doc """
  The command digest a Worker's child Task was made with under its
  `dedup_key`, from its immutable `worker_child_task`: `{:ok, digest}`,
  `{:ok, nil}` for a child made without one, or `:legacy` for a Task from
  before that field.
  """
  def dedup_digest(%{"worker_child_task" => %{} = child}),
    do: {:ok, get_in(child, ["dedup", "command_digest"])}

  def dedup_digest(_conversation), do: :legacy

  defp worker_child_origin(conversation, %{"origin_task_conversation_id" => origin})
       when is_binary(origin) do
    if origin != conversation["conversation_id"] and Ids.valid_conversation_id?(origin),
      do: {:ok, origin},
      else: :none
  end

  defp worker_child_origin(_conversation, _child), do: :none

  @doc """
  The `worker_child_task` a Task create gives Task `conversation_id`
  (`SalixIM.TaskConversationInput`, `SalixIM.ConversationActor`): `{:ok, nil}`
  for none, `{:ok, child}`, or a refusal. Only
  `origin_task_conversation_id` (a valid Task other than this one),
  `report_to` (`router` or `parent_task`) and, for a `dedup_key` create,
  `dedup` (`key` and `command_digest`, non-empty strings).
  """
  def validate_worker_child(nil, _conversation_id), do: {:ok, nil}

  def validate_worker_child(
        %{"origin_task_conversation_id" => origin, "report_to" => report_to} = child,
        conversation_id
      )
      when is_binary(origin) and origin != conversation_id and
             report_to in ["router", "parent_task"] do
    keys = Map.keys(child) -- ~w(origin_task_conversation_id report_to dedup)

    if keys == [] and Ids.valid_conversation_id?(origin) and valid_dedup?(child["dedup"]),
      do: {:ok, child},
      else: invalid_worker_child()
  end

  def validate_worker_child(_child, _conversation_id), do: invalid_worker_child()

  defp valid_dedup?(nil), do: true

  defp valid_dedup?(%{"key" => key, "command_digest" => digest} = dedup)
       when map_size(dedup) == 2 and is_binary(key) and is_binary(digest),
       do: String.trim(key) != "" and String.trim(digest) != ""

  defp valid_dedup?(_dedup), do: false

  defp invalid_worker_child,
    do: {:error, {:bad_request, "worker_child_task is not a valid Worker child Task record"}}

  @doc "How many of the child Task's latest Messages a report reads its result from."
  def message_window, do: @message_window

  @doc """
  The provenance `source_refs` of a child Task, which a generic Conversation
  update cannot add, change or remove (`SalixIM.SourceRefProtection`): how
  it was asked to report, the Task it was made from, and its `dedup_key`
  binding. They authorize no report (`report_origin/1` does). The Task depth
  check reads `origin_task_conversation_id` first; `origin_agent_id` is set
  by generic creates too, so it is not protected here.
  """
  def protected_source_ref_keys, do: ["report_to", "origin_task_conversation_id", "dedup"]

  @doc """
  Reports the child Task `conversation` (its raw record, as published) to
  its origin Task when it asks for that and its status is reported.
  `recent_messages` reads the child's latest Messages, newest first
  (`{:ok, [message]}`), and is called only then. `:ok`, or an error to retry.
  """
  def notify_parent(conversation, recent_messages) when is_function(recent_messages, 0) do
    case report_target(conversation) do
      {:ok, group_id, origin_id, status} ->
        report(conversation, group_id, origin_id, status, recent_messages)

      :none ->
        :ok
    end
  end

  defp report_target(
         %{"kind" => "agent_task", "agent_group_id" => group_id, "status" => status} =
           conversation
       )
       when status in @reported and is_binary(group_id) do
    case report_origin(conversation) do
      {:ok, origin_id} ->
        if conversation["deleted_at"], do: :none, else: {:ok, group_id, origin_id, status}

      :none ->
        :none
    end
  end

  defp report_target(_conversation), do: :none

  @doc """
  Tells the origin Task that the child Task `conversation` (as
  `SalixIM.ConversationActor.get_conversation/1` gives it) is still active
  but its Worker stopped without a result (`SalixIM.TaskWorkerWatch` would
  tell the Router, which is silent here). One Message per stopped
  delegation `epoch`. `:ok` when this call appended it, `:unchanged` when
  nothing new was appended (the same `epoch` was already reported, or the
  origin Task takes no report), or an error to retry.
  """
  def notify_parent_stopped(conversation, reason, epoch) when is_integer(epoch) do
    case {conversation, report_origin(conversation)} do
      {%{"kind" => "agent_task", "agent_group_id" => group_id, "conversation_id" => child_id},
       {:ok, origin_id}}
      when is_binary(group_id) ->
        content = stopped_content(conversation, to_string(reason))

        deliver(group_id, origin_id, "child-task-report:#{child_id}:stopped:#{epoch}", %{
          "content" => content,
          "metadata" => %{
            "message_type" => @message_type,
            "child_task_conversation_id" => child_id,
            "child_task_status" => conversation["status"] || "active",
            "child_task_issue" => to_string(reason)
          }
        })

      _other ->
        :unchanged
    end
  end

  defp report(conversation, group_id, origin_id, status, recent_messages) do
    child_id = conversation["conversation_id"]
    version = conversation["provider_status_version"] || 0

    with {:ok, summary} <- result_summary(conversation, recent_messages),
         result when result in [:ok, :unchanged] <-
           deliver(
             group_id,
             origin_id,
             "child-task-report:#{child_id}:#{status}:#{Integer.to_string(version)}",
             %{
               "content" =>
                 content(
                   conversation,
                   status,
                   summary <>
                     "\n\nContinue your own Task with this result. The child Task's full conversation stays in that Task."
                 ),
               "metadata" => %{
                 "message_type" => @message_type,
                 "child_task_conversation_id" => child_id,
                 "child_task_status" => status
               }
             }
           ) do
      :ok
    end
  end

  # `:ok` when this call appended the report, `:unchanged` when nothing new
  # was appended, or an error to retry.
  defp deliver(group_id, origin_id, key, attrs) do
    attrs =
      attrs
      |> Map.put("idempotency_key", key)
      |> Map.put("role_label", "runtime")

    case ConversationServer.append_child_task_report(group_id, origin_id, attrs) do
      {:ok, %{"inserted" => true}} ->
        :ok

      # Reported already under this key, or not reported.
      {:ok, _message_or_not_reported} ->
        :unchanged

      # The origin Task is gone.
      {:error, :not_found} ->
        :unchanged

      # Reported already under this key, read from Messages that have moved
      # on since: the first report stands.
      {:error, {:conflict, _reason}} ->
        :unchanged

      {:error, reason} = error ->
        Logger.warning(
          "child task report #{key} -> #{origin_id} failed: " <>
            (inspect(reason) |> String.slice(0, 256))
        )

        error
    end
  end

  defp stopped_content(conversation, reason) when reason in @recoverable_stalls do
    content(
      conversation,
      "still active and pending: its Worker cannot start yet (#{reason})",
      "The child Task is checked on and starts by itself when it can. Do not create a " <>
        "replacement Task for the same work; wait for its next report, or report what " <>
        "blocks it if your own Task cannot wait."
    )
  end

  defp stopped_content(conversation, reason) do
    content(
      conversation,
      "still active, but its Worker stopped without a result (#{reason})",
      "Read the child Task to see what it did before deciding what comes next: it may " <>
        "have done part of the work. Create a new child Task only for work it did not do, " <>
        "or report what blocks it."
    )
  end

  defp content(conversation, status, body) do
    title =
      case conversation["title"] do
        title when is_binary(title) and title != "" -> Util.truncate_utf8(title, @title_bytes)
        _none -> "(untitled)"
      end

    "The child Task you created (\"#{title}\", conversation_id " <>
      "#{conversation["conversation_id"]}) is now #{status}.\n\n" <> body
  end

  # The head of the Worker's last result, `{:ok, text}`; a read that failed is
  # an error, so the publication is retried rather than reported without it.
  defp result_summary(conversation, recent_messages) do
    worker = conversation["task_worker_agent_id"]

    case recent_messages.() do
      {:ok, messages} when is_list(messages) ->
        result =
          messages
          |> Enum.filter(&worker_result?(&1, worker))
          |> Enum.max_by(&(&1["seq"] || 0), fn -> nil end)

        case result && String.trim(ConversationMessage.text_content(result["content"])) do
          text when is_binary(text) and text != "" ->
            {:ok, "Its Worker's last result:\n" <> Util.truncate_utf8(text, @summary_bytes)}

          _none ->
            {:ok,
             "Its Worker published no text result in the child Task's latest #{@message_window} Messages."}
        end

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:child_messages_unreadable, other}}
    end
  end

  defp worker_result?(%{"actor_type" => "agent", "agent_id" => agent_id} = message, agent_id)
       when is_binary(agent_id),
       do: not SalixIM.ConversationMilestone.only_milestones?(message["content"])

  defp worker_result?(_message, _worker), do: false
end
