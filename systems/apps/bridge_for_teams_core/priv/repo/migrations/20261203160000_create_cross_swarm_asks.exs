defmodule BridgeForTeams.Repo.Migrations.CreateCrossSwarmAsks do
  use Ecto.Migration

  # Expand only: a new table and two Project settings with safe defaults. A
  # cross-Swarm ask is one question that a `"standard"` Agent Swarm's Router
  # asks another `"standard"` Swarm of the same Organization
  # (`BridgeForTeams.CrossSwarmAsks`). A Swarm takes asks only after its lead
  # turns `cross_swarm_ask_enabled` on, and by default its lead approves each
  # answer before it goes back (`"lead_approval"`).
  def change do
    alter table(:projects) do
      add :cross_swarm_ask_enabled, :boolean, null: false, default: false
      add :cross_swarm_ask_reply_mode, :string, null: false, default: "lead_approval"
    end

    create constraint(:projects, :projects_cross_swarm_ask_reply_mode_valid,
             check: "cross_swarm_ask_reply_mode IN ('lead_approval', 'auto_reply')"
           )

    create table(:cross_swarm_asks, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :org_id, references(:organizations, type: :binary_id, on_delete: :delete_all),
        null: false

      add :source_project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :target_project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :source_group_id, :string, null: false
      add :target_group_id, :string, null: false
      add :source_requester_principal, :string, null: false
      add :source_reply_context, :jsonb, null: false, default: fragment("'{}'::jsonb")
      add :question, :text, null: false
      add :status, :string, null: false, default: "pending_execution"
      add :reply_mode, :string, null: false
      add :target_conversation_id, :string
      add :draft_reply, :text
      add :failure_reason, :string
      add :decided_by_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :decided_at, :utc_datetime_usec
      add :card_recipients, :jsonb, null: false, default: fragment("'[]'::jsonb")
      add :card_messages, :jsonb, null: false, default: fragment("'{}'::jsonb")
      add :cards_sent_at, :utc_datetime_usec
      add :source_notified_at, :utc_datetime_usec
      add :source_notify_attempts, :integer, null: false, default: 0
      add :expires_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
    end

    create constraint(:cross_swarm_asks, :cross_swarm_asks_status_valid,
             check:
               "status IN ('pending_execution', 'pending_approval', 'delivered', 'rejected', 'failed')"
           )

    create constraint(:cross_swarm_asks, :cross_swarm_asks_reply_mode_valid,
             check: "reply_mode IN ('lead_approval', 'auto_reply')"
           )

    create constraint(:cross_swarm_asks, :cross_swarm_asks_distinct_projects,
             check: "source_project_id <> target_project_id"
           )

    # Rate limits count recent asks per pair and per target.
    create index(:cross_swarm_asks, [:target_project_id, :created_at])

    create index(:cross_swarm_asks, [:source_project_id, :target_project_id, :created_at],
             name: :cross_swarm_asks_pair_created_at_index
           )

    # The sweep finds the pending asks whose time ran out.
    create index(:cross_swarm_asks, [:expires_at],
             name: :cross_swarm_asks_pending_expiry_index,
             where: "status IN ('pending_execution', 'pending_approval')"
           )

    # A target's leads list the asks to it by status.
    create index(:cross_swarm_asks, [:target_project_id, :status, :created_at],
             name: :cross_swarm_asks_target_status_index
           )
  end
end
