defmodule SalixStore.Repo.Migrations.ValidateAgentGroupApiKeyKind do
  use Ecto.Migration

  # Reads the whole table under SHARE UPDATE EXCLUSIVE, so key use continues.
  def up do
    execute(
      "ALTER TABLE agent_group_api_keys VALIDATE CONSTRAINT agent_group_api_keys_kind_check"
    )
  end

  def down, do: :ok
end
