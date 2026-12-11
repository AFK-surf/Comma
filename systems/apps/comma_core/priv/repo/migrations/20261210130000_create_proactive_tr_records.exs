defmodule Comma.Repo.Migrations.CreateProactiveTrRecords do
  use Ecto.Migration

  # Desktop T/R proactivity (`docs/architecture/DOMAIN_CONCEPTS.md`, "Desktop
  # T/R proposals"). Two new tables, B-tree indexes only:
  #
  #   * `ephemeral_proactive_drafts`: one disposable PRD draft per owner root,
  #     at most 64 KiB, readable while `burn_at IS NULL AND expires_at > now`.
  #   * `proactive_tr_usage`: the owner's bounded read, evaluation and draft
  #     ledger (cooldown, token bucket and daily caps across Workspaces),
  #     swept after two days.
  #
  # All new and empty: safe for a rolling rollout.
  def change do
    create table(:ephemeral_proactive_drafts, primary_key: false) do
      add(:id, :text, primary_key: true)
      add(:profile_id, :binary_id, null: false)
      add(:owner_user_id, :text, null: false)
      add(:workspace_id, :text, null: false)
      add(:root_key, :text, null: false)
      add(:mail_key, :text, null: false)
      add(:intent_epoch, :text, null: false)
      add(:draft_rev, :integer, null: false)
      add(:row_generation, :integer, null: false)
      add(:evidence_rev, :text, null: false)
      add(:title, :text, null: false)
      add(:contributing_sources, :map, null: false, default: fragment("'[]'::jsonb"))
      add(:body_markdown, :text, null: false)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:burn_at, :utc_datetime_usec)
      add(:claimed_device_id, :text)
      add(:claim_expires_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(:ephemeral_proactive_drafts, [:workspace_id, :owner_user_id, :root_key],
        name: :ephemeral_proactive_drafts_root_index
      )
    )

    create(index(:ephemeral_proactive_drafts, [:profile_id]))

    create(
      index(:ephemeral_proactive_drafts, [:burn_at],
        where: "burn_at IS NOT NULL",
        name: :ephemeral_proactive_drafts_burn_index
      )
    )

    create(index(:ephemeral_proactive_drafts, [:expires_at]))

    create(
      constraint(:ephemeral_proactive_drafts, :ephemeral_proactive_drafts_body_bytes,
        check: "octet_length(body_markdown) <= 65536"
      )
    )

    create(
      constraint(:ephemeral_proactive_drafts, :ephemeral_proactive_drafts_root_key_bytes,
        check: "octet_length(root_key) <= 160"
      )
    )

    create table(:proactive_tr_usage) do
      add(:owner_user_id, :text, null: false)
      add(:workspace_id, :text, null: false)
      add(:kind, :text, null: false)
      add(:source_id, :text)
      add(:anchor_key, :text)
      add(:root_key, :text)
      add(:evidence_rev, :text)
      add(:used_at, :utc_datetime_usec, null: false)
    end

    # The caps are the owner's across Workspaces.
    create(
      index(:proactive_tr_usage, [:owner_user_id, :used_at],
        name: :proactive_tr_usage_owner_index
      )
    )

    create(index(:proactive_tr_usage, [:used_at]))
  end
end
