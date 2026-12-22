defmodule SalixIM.TaskActivityProjection do
  @moduledoc """
  The latest running or attention Tasks from canonical PostgreSQL rows: two
  for the Workspace activity, five for a voice call's startup context.
  """
  alias SalixIM.ConversationPGStore
  alias SalixStore.Repo

  def list(group_id, limit \\ 2, opts \\ [])
      when is_integer(limit) and limit in 1..20 and is_list(opts) do
    exclude_recurring? = Keyword.get(opts, :exclude_recurring, false)

    # Fetch extra rows within a fixed bound for parent-reported, direct QCC,
    # and scheduled Tasks filtered after decoding.
    fetch_limit = if exclude_recurring?, do: 40, else: min(limit * 4, 40)

    loop_filter =
      if exclude_recurring? do
        """
          AND NOT EXISTS (
            SELECT 1 FROM agent_loops l
            WHERE l.group_id = salix_conversations.group_id
              AND l.task_conversation_id = salix_conversations.conversation_id
              AND jsonb_typeof(l.trigger) = 'object'
          )
        """
      else
        ""
      end

    case Repo.query(
           """
           SELECT conversation_id,metadata,kind,status,updated_at,message_tail_seq,
                  message_head_seq,log_start_seq,provider_status_version,membership_revision,deleted_at
           FROM salix_conversations
           WHERE group_id=$1 AND revision>0 AND deleted_at IS NULL AND kind='agent_task'
             AND status IN ('active','in_progress','running','working','needs_review',
                            'ready_for_review','escalated','review','waiting_for_review')
           #{loop_filter}
           ORDER BY COALESCE(updated_at,to_timestamp(0)) DESC,conversation_id COLLATE "C" DESC LIMIT $2
           """,
           [group_id, fetch_limit]
         ) do
      {:ok, %{rows: rows}} ->
        records =
          rows
          |> Enum.map(fn [
                           id,
                           payload,
                           kind,
                           status,
                           updated,
                           tail,
                           head,
                           start,
                           provider,
                           membership,
                           deleted
                         ] ->
            ConversationPGStore.decode_projection(group_id, id, payload, %{
              "kind" => kind,
              "status" => status,
              "updated_at" => updated,
              "message_tail_seq" => tail,
              "message_head_seq" => head,
              "log_start_seq" => start,
              "provider_status_version" => provider,
              "membership_revision" => membership,
              "deleted_at" => deleted
            })
          end)
          |> Enum.reject(fn record ->
            SalixIM.ChildTaskReport.reports_to_parent?(record) or
              SalixIM.Conversations.quick_cua_task?(record) or
              (exclude_recurring? and SalixIM.Conversations.scheduled_task?(record))
          end)
          |> Enum.take(limit)

        {:ok, %{"data" => records}}

      _ ->
        {:error, :unavailable}
    end
  end
end
