defmodule Comma.Data.EphemeralProactiveDraft do
  @moduledoc """
  One disposable silent PRD draft of an owner's discussion root
  (`Comma.ProactiveDrafts`). Readable while `burn_at` is nil and `expires_at`
  is in the future; otherwise it only waits for its hard delete.
  """
  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}
  schema "ephemeral_proactive_drafts" do
    field(:profile_id, :binary_id)
    field(:owner_user_id, :string)
    field(:workspace_id, :string)
    field(:root_key, :string)
    field(:mail_key, :string)
    field(:intent_epoch, :string)
    field(:draft_rev, :integer)
    field(:row_generation, :integer)
    field(:evidence_rev, :string)
    field(:title, :string)
    field(:contributing_sources, {:array, :map}, default: [])
    field(:body_markdown, :string)
    field(:artifact_kind, :string, default: "prd")
    field(:artifact_mime, :string)
    field(:artifact_bytes, :binary)
    field(:expires_at, :utc_datetime_usec)
    field(:burn_at, :utc_datetime_usec)
    field(:claimed_device_id, :string)
    field(:claim_expires_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end
end
