defmodule BridgeForTeams.Repo.Migrations.AddCmftSandboxBindingGenerationAndDeleteSeq do
  use Ecto.Migration

  # Stores the exact Salix roster `enrolled_at` generation (microseconds) bound
  # to `station_id` atomically with `station_id` itself, plus a monotonic
  # `delete_attempt_seq` fencing late L4ES compensating-delete failures against
  # earlier `delete_sandbox` finalizations.
  def change do
    alter table(:cmft_sandboxes) do
      add :bound_station_enrolled_at_us, :bigint
      add :delete_attempt_seq, :bigint, null: false, default: 0
      add :binding_seq, :bigint, null: false, default: 0
      add :last_enroll_rollback, :map
    end

    create_if_not_exists table(:cmft_release_counters, primary_key: false) do
      add :name, :text, primary_key: true
      add :value, :bigint, null: false, default: 0
      add :updated_at, :utc_datetime_usec, null: false
    end
  end
end
