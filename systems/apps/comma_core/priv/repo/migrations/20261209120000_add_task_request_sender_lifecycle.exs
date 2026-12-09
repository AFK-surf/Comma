defmodule Comma.Repo.Migrations.AddTaskRequestSenderLifecycle do
  use Ecto.Migration

  # Gives the sender an independent lifecycle on their sent Task Request
  # (`sender_status`: `completed` or `cancelled`, `sender_archived_at`,
  # `sender_status_updated_at`) without exposing or mutating the recipient's
  # internal Task status, and lets the recipient archive ended non-task
  # incoming requests (`recipient_archived_at`). Purely additive nullable
  # columns: safe for rolling rollout.
  def change do
    alter table(:comma_task_requests) do
      add(:sender_status, :text)
      add(:sender_archived_at, :utc_datetime_usec)
      add(:sender_status_updated_at, :utc_datetime_usec)
      add(:recipient_archived_at, :utc_datetime_usec)
    end
  end
end
