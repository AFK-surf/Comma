defmodule SalixStore.Repo.Migrations.AllowApiAgentGroupApiKeyKind do
  use Ecto.Migration

  # `api` keys (docs/architecture/external-api.md) are a third kind of the Agent Group API
  # Key record. The constraint is NOT VALID here, so the swap reads no rows; it
  # still checks every new write. The next migration validates it.
  def up, do: swap("'inbound', 'voice', 'api'")
  def down, do: swap("'inbound', 'voice'")

  defp swap(kinds) do
    execute("""
    ALTER TABLE agent_group_api_keys
      DROP CONSTRAINT IF EXISTS agent_group_api_keys_kind_check,
      ADD CONSTRAINT agent_group_api_keys_kind_check
      CHECK (kind IN (#{kinds})) NOT VALID
    """)
  end
end
