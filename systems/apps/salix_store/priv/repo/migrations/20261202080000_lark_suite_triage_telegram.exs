defmodule SalixStore.Repo.Migrations.LarkSuiteTriageTelegram do
  use Ecto.Migration

  # Group triage (SalixStore.GroupTriage) also watches Telegram group
  # chats. Expand-only: each provider check also accepts 'telegram'. Old
  # runtimes never write that value, and existing rows stay valid.
  @tables ~w(lark_suite_triage_sources lark_suite_triage_chats lark_suite_triage_batches)

  def up do
    for table <- @tables, do: replace_check(table, "('feishu', 'lark', 'telegram')")
  end

  def down do
    execute("DELETE FROM lark_suite_triage_batches WHERE provider = 'telegram'")
    execute("DELETE FROM lark_suite_triage_chats WHERE provider = 'telegram'")
    execute("DELETE FROM lark_suite_triage_sources WHERE provider = 'telegram'")
    for table <- @tables, do: replace_check(table, "('feishu', 'lark')")
  end

  defp replace_check(table, values) do
    name = "#{table}_provider_valid"
    execute("ALTER TABLE #{table} DROP CONSTRAINT IF EXISTS #{name}")
    execute("ALTER TABLE #{table} ADD CONSTRAINT #{name} CHECK (provider IN #{values})")
  end
end
