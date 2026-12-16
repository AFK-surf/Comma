defmodule SalixStore.Repo.Migrations.AddEffectStartedAtToLarkSuiteTriageBatches do
  use Ecto.Migration

  # Adds nullable `effect_started_at` to `lark_suite_triage_batches` so Feishu,
  # Lark, and Telegram group triage share the same crash-fencing send authority
  # guarantee as Slack (`effect_fence: true`). Nullable column addition in PG 17
  # is metadata-only with no table rewrite or index bloat.
  def change do
    alter table(:lark_suite_triage_batches) do
      add_if_not_exists(:effect_started_at, :utc_datetime_usec)
    end
  end
end
