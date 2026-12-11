defmodule Comma.Repo.Migrations.ExtendProactiveDraftArtifactCheckForDemo do
  use Ecto.Migration

  def up do
    drop(constraint(:ephemeral_proactive_drafts, :ephemeral_proactive_drafts_artifact_check))

    create(
      constraint(:ephemeral_proactive_drafts, :ephemeral_proactive_drafts_artifact_check,
        check:
          "artifact_kind IN ('prd', 'image', 'demo') AND (" <>
            "(artifact_kind = 'prd' AND artifact_mime IS NULL AND artifact_bytes IS NULL) OR " <>
            "(artifact_kind = 'image' AND artifact_mime IS NOT NULL AND artifact_mime IN ('image/png', 'image/jpeg', 'image/webp') " <>
            "AND artifact_bytes IS NOT NULL AND octet_length(artifact_bytes) BETWEEN 1 AND 2097152) OR " <>
            "(artifact_kind = 'demo' AND artifact_mime IS NOT NULL AND artifact_mime = 'text/html' " <>
            "AND artifact_bytes IS NOT NULL AND octet_length(artifact_bytes) BETWEEN 1 AND 131072))"
      )
    )
  end

  def down do
    drop(constraint(:ephemeral_proactive_drafts, :ephemeral_proactive_drafts_artifact_check))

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
