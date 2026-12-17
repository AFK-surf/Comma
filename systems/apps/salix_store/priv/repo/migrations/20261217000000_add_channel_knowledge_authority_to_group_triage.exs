defmodule SalixStore.Repo.Migrations.AddChannelKnowledgeAuthorityToGroupTriage do
  use Ecto.Migration

  # Expand-only metadata additions for channel-scoped team knowledge isolation
  # and persistent revocation on the existing group-triage binding tables
  # (zero extra tables). Nullable and constant-default columns in PG 17 are
  # metadata-only with no table rewrite.
  def change do
    alter table(:lark_suite_triage_sources) do
      add_if_not_exists(:retired_at, :utc_datetime_usec)
      add_if_not_exists(:last_resync_epoch, :bigint, null: false, default: 0)
    end

    alter table(:slack_group_triage_sources) do
      add_if_not_exists(:retired_at, :utc_datetime_usec)
      add_if_not_exists(:last_resync_epoch, :bigint, null: false, default: 0)
    end

    alter table(:lark_suite_triage_chats) do
      add_if_not_exists(:knowledge_project_id, :text)
      add_if_not_exists(:authority_generation, :bigint, null: false, default: 0)
      add_if_not_exists(:min_evidence_at_ms, :bigint, null: false, default: 0)
    end

    alter table(:slack_group_triage_chats) do
      add_if_not_exists(:knowledge_project_id, :text)
      add_if_not_exists(:authority_generation, :bigint, null: false, default: 0)
      add_if_not_exists(:min_evidence_at_ms, :bigint, null: false, default: 0)
    end
  end
end
