defmodule SalixStore.Repo.Migrations.CreateSalixTenantPurgeQueue do
  use Ecto.Migration

  def up do
    # Durable handoff queue from Salix personal tenant erasure (PR 3) to
    # batched async ClickHouse purge (PR 4). Captures `agent_ids` before
    # `salix_agents` rows are deleted so ClickHouse tables keyed only by
    # `agent_id` (e.g. `agent_session_history`) can be purged reliably.
    create_if_not_exists table(:salix_tenant_purge_queue, primary_key: false) do
      add(:tenant_id, :text, primary_key: true)
      add(:agent_ids, {:array, :text}, null: false, default: [])
      add(:status, :text, null: false, default: "pending")
      add(:pass, :integer, null: false, default: 1)
      add(:attempts, :integer, null: false, default: 0)
      add(:next_attempt_at, :utc_datetime_usec, null: false)
      add(:phase1_completed_at, :utc_datetime_usec)
      add(:last_error, :text)
      add(:completed_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'salix_tenant_purge_queue_status_valid'
      ) THEN
        ALTER TABLE salix_tenant_purge_queue
          ADD CONSTRAINT salix_tenant_purge_queue_status_valid
          CHECK (status IN ('pending', 'running', 'completed', 'failed'));
      END IF;
    END$$;
    """)

    create_if_not_exists(
      index(:salix_tenant_purge_queue, [:status, :next_attempt_at],
        name: :salix_tenant_purge_queue_due_idx
      )
    )
  end

  def down do
    drop_if_exists(
      index(:salix_tenant_purge_queue, [:status, :next_attempt_at],
        name: :salix_tenant_purge_queue_due_idx
      )
    )

    drop_if_exists(table(:salix_tenant_purge_queue))
  end
end
