defmodule SalixStore.Repo.Migrations.IndexConversationSearchTenant do
  use Ecto.Migration

  # Expand only. Tenant-leading indexes on the Task-search documents for the
  # CXO global read (`SalixStore.ConversationSearch.search_cxo_targets/3` and
  # `cxo_window/4`): one index scan per query for the whole tenant, whatever
  # its number of target Groups. The tenant is the expression
  # `split_part(agent_group_id, '_', 2)`, the tenant body every canonical
  # Group id carries (`SalixStore.Ids`), so every existing row is covered
  # without a new column or a backfill.

  @disable_ddl_transaction true
  @disable_migration_lock true

  @grams_index "conversation_search_documents_tenant_short_grams_idx"
  @window_index "conversation_search_documents_tenant_message_time_idx"

  def up do
    drop_invalid_index(@grams_index)
    drop_invalid_index(@window_index)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@grams_index}
      ON conversation_search_documents USING gin
        (writer_generation, (split_part(agent_group_id, '_', 2)), short_grams)
    """)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@window_index}
      ON conversation_search_documents
        (writer_generation, (split_part(agent_group_id, '_', 2)), source_created_at,
         agent_group_id, conversation_id)
      WHERE document_type = 'message'
    """)

    assert_index_contract!(@grams_index, ["gin", "writer_generation", "split_part", "short_grams"])

    assert_index_contract!(@window_index, [
      "writer_generation",
      "split_part",
      "source_created_at",
      "document_type = 'message'"
    ])
  end

  def down do
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@window_index}")
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@grams_index}")
  end

  defp drop_invalid_index(name) do
    case repo().query!(
           """
           SELECT index_metadata.indisvalid, index_metadata.indisready
           FROM pg_index AS index_metadata
           JOIN pg_class AS index_class ON index_class.oid = index_metadata.indexrelid
           JOIN pg_namespace AS index_namespace ON index_namespace.oid = index_class.relnamespace
           WHERE index_namespace.nspname = current_schema()
             AND index_class.relname = $1
           """,
           [name]
         ).rows do
      [[false, _ready]] -> sql!("DROP INDEX CONCURRENTLY IF EXISTS #{name}")
      [[_valid, false]] -> sql!("DROP INDEX CONCURRENTLY IF EXISTS #{name}")
      _ -> :ok
    end
  end

  defp assert_index_contract!(name, required_fragments) do
    case repo().query!(
           """
           SELECT index_metadata.indisvalid, index_metadata.indisready,
                  pg_get_indexdef(index_metadata.indexrelid)
           FROM pg_index AS index_metadata
           JOIN pg_class AS index_class ON index_class.oid = index_metadata.indexrelid
           JOIN pg_namespace AS index_namespace ON index_namespace.oid = index_class.relnamespace
           WHERE index_namespace.nspname = current_schema()
             AND index_class.relname = $1
           """,
           [name]
         ).rows do
      [[true, true, definition]] ->
        unless Enum.all?(required_fragments, &String.contains?(definition, &1)) do
          raise "#{name} has an incompatible catalog shape"
        end

      _ ->
        raise "#{name} is missing, invalid, or has an incompatible catalog shape"
    end
  end

  defp sql!(statement), do: repo().query!(statement, [])
end
