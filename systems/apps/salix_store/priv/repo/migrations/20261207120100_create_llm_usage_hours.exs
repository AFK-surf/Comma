defmodule SalixStore.Repo.Migrations.CreateLlmUsageHours do
  use Ecto.Migration

  # Expand only. A disposable projection of the metered model calls in
  # ClickHouse (`SalixStore.LLMUsage`): `SalixWeb.LLMUsageRollup` rebuilds it
  # day by day from nothing, and nothing else writes it.
  def change do
    create table(:salix_llm_usage_hours, primary_key: false) do
      add(:day, :date, primary_key: true)
      add(:key, :text, primary_key: true)
      add(:tenant_id, :text, null: false)
      add(:group_id, :text, null: false)
      add(:hour, :utc_datetime, null: false)
      add(:session_id, :text, null: false, default: "")
      add(:conversation_id, :text, null: false, default: "")
      add(:model, :text, null: false, default: "")
      add(:requester, :text, null: false, default: "")
      add(:account_id, :text, null: false, default: "")
      add(:calls, :bigint, null: false)
      add(:unpriced_calls, :bigint, null: false)
      add(:input, :bigint, null: false)
      add(:output, :bigint, null: false)
      add(:cache_read, :bigint, null: false)
      add(:cache_write, :bigint, null: false)
      add(:cost, :float, null: false)
    end

    create(index(:salix_llm_usage_hours, [:tenant_id, :group_id, :hour]))

    create table(:salix_llm_usage_days, primary_key: false) do
      add(:day, :date, primary_key: true)
      add(:settled, :boolean, null: false, default: false)
      add(:refreshed_at, :utc_datetime_usec)
      add(:due_at, :utc_datetime_usec, null: false)
      add(:claim, :text)
      add(:failures, :integer, null: false, default: 0)
      add(:recorded_from, :utc_datetime)
    end
  end
end
