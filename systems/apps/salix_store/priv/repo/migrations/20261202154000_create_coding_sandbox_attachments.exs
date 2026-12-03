defmodule SalixStore.Repo.Migrations.CreateCodingSandboxAttachments do
  use Ecto.Migration

  def change do
    create table(:coding_sandbox_attachments, primary_key: false) do
      add(:tenant_id, :text, primary_key: true)
      add(:conversation_id, :text, primary_key: true)

      add(:workload_id, references(:compute_workloads, type: :text, on_delete: :delete_all),
        null: false
      )

      add(:spec, :map, null: false)
      add(:status, :text, null: false)
      add(:next_check_at, :text)
      add(:lost_generation, :bigint, null: false, default: 0)
    end

    create(index(:coding_sandbox_attachments, [:workload_id, :status, :next_check_at]))
    create(index(:coding_sandbox_attachments, [:workload_id, :lost_generation]))
  end
end
