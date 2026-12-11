defmodule Comma.Repo.Migrations.AddProactiveDraftArtifactColumns do
  use Ecto.Migration

  def change do
    alter table(:ephemeral_proactive_drafts) do
      add(:artifact_kind, :text, null: false, default: "prd")
      add(:artifact_mime, :text)
      add(:artifact_bytes, :binary)
    end

    create(
      constraint(:ephemeral_proactive_drafts, :ephemeral_proactive_drafts_artifact_check,
        check:
          "artifact_kind IN ('prd', 'image') AND (" <>
            "(artifact_kind = 'prd' AND artifact_mime IS NULL AND artifact_bytes IS NULL) OR " <>
            "(artifact_kind = 'image' AND artifact_mime IS NOT NULL AND artifact_mime IN ('image/png', 'image/jpeg', 'image/webp') " <>
            "AND artifact_bytes IS NOT NULL AND octet_length(artifact_bytes) BETWEEN 1 AND 2097152))"
      )
    )
  end
end
