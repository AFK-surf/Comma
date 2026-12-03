defmodule BridgeForTeams.Repo.Migrations.CreateDreamingSkillProposals do
  use Ecto.Migration

  # Expand only: a new table. A Dreaming Skill proposal waits for an
  # Organization owner's decision, then is delivered to the `"standard"`
  # Agent Swarms it names (`BridgeForTeams.DreamingSkillProposals`).
  def change do
    create table(:dreaming_skill_proposals, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :org_id, references(:organizations, type: :binary_id, on_delete: :delete_all),
        null: false

      add :created_by_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :status, :string, null: false, default: "pending"
      add :skill_name, :string, null: false
      add :skill_description, :text, null: false, default: ""
      add :skill_body, :text, null: false
      add :target_project_ids, :jsonb, null: false, default: fragment("'[]'::jsonb")
      add :evidence_refs, :jsonb, null: false, default: fragment("'[]'::jsonb")
      add :delivery_results, :jsonb, null: false, default: fragment("'{}'::jsonb")
      add :card_recipients, :jsonb, null: false, default: fragment("'[]'::jsonb")
      add :card_messages, :jsonb, null: false, default: fragment("'{}'::jsonb")
      add :source_window_key, :string
      add :decided_by_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :decided_at, :utc_datetime_usec
      add :revoked_by_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :revoked_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
    end

    create constraint(:dreaming_skill_proposals, :dreaming_skill_proposals_status_valid,
             check: "status IN ('pending', 'approved', 'rejected', 'revoked')"
           )

    create index(:dreaming_skill_proposals, [:org_id, :status, :created_at])

    create unique_index(:dreaming_skill_proposals, [:org_id, :source_window_key],
             name: :dreaming_skill_proposals_org_window_index,
             where: "source_window_key IS NOT NULL"
           )
  end
end
