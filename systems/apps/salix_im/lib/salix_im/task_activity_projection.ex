defmodule SalixIM.TaskActivityProjection do
  @moduledoc """
  The latest running or attention Tasks from canonical PostgreSQL rows: two
  for the Workspace activity, five for a voice call's startup context.
  """
  alias SalixIM.ConversationPGStore
  alias SalixStore.Repo

  def list(group_id, limit \\ 2) when is_integer(limit) and limit in 1..20 do
    # Over-fetch within a small bound so parent-reported Worker child Tasks
    # (`SalixIM.ChildTaskReport.reports_to_parent?/1`) do not crowd out the
    # user-facing Tasks shown in Workspace activity or voice startup context.
    fetch_limit = min(limit * 4, 40)

    case Repo.query(
           """
           SELECT conversation_id,metadata,kind,status,updated_at,message_tail_seq,
                  message_head_seq,log_start_seq,provider_status_version,membership_revision,deleted_at
           FROM salix_conversations
           WHERE group_id=$1 AND revision>0 AND deleted_at IS NULL AND kind='agent_task'
             AND status IN ('active','in_progress','running','working','needs_review',
                            'ready_for_review','escalated','review','waiting_for_review')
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
          |> Enum.reject(&SalixIM.ChildTaskReport.reports_to_parent?/1)
          |> Enum.take(limit)

        {:ok, %{"data" => records}}

      _ ->
        {:error, :unavailable}
    end
  end
end
