defmodule Comma.Repo.Migrations.AddTaskRequestCftReply do
  use Ecto.Migration

  # A request a Comma for Teams organization sent to a member's own personal
  # Comma (`source.cft_origin`) keeps what its Router reports apart from
  # `task_reply`, which the sender's lists and older releases read: a draft
  # only the Workspace owner reads (`cft_reply_draft`), its state
  # (`cft_reply_status`: `pending_review`, `publishing`, `publish_uncertain`,
  # `published`, `published_confirmed`, `suppressed`; plain text, the code owns the values), the
  # words the owner froze to publish to the chat message, and when they were
  # posted. Additive: a release from before neither reads nor writes them.
  def change do
    alter table(:comma_task_requests) do
      add(:cft_reply_draft, :text)
      add(:cft_reply_status, :text)
      add(:cft_reply_published_content, :text)
      add(:cft_reply_published_at, :utc_datetime_usec)
    end
  end
end
