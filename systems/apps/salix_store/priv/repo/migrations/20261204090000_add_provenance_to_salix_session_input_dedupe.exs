defmodule SalixStore.Repo.Migrations.AddProvenanceToSalixSessionInputDedupe do
  use Ecto.Migration

  # The trusted origin of an input, kept with its dedupe row so the CMFT MCP
  # gateway resolves an input's provenance by primary key, without reading
  # the Session. Nullable and without a default: the column is added without
  # a table rewrite, and a row written before it reads NULL.
  def up do
    execute("ALTER TABLE salix_session_input_dedupe ADD COLUMN IF NOT EXISTS provenance jsonb")
  end

  def down do
    execute("ALTER TABLE salix_session_input_dedupe DROP COLUMN IF EXISTS provenance")
  end
end
