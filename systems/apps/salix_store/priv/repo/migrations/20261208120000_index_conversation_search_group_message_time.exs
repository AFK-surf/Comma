defmodule SalixStore.Repo.Migrations.IndexConversationSearchGroupMessageTime do
  use Ecto.Migration

  # The CXO global read (`SalixStore.ConversationSearch.search_cxo_targets/3`)
  # reads each target on Group-leading indexes: this B-tree finds a target's
  # newest visible Messages and shows with one probe that a target has none.
  # The tenant-leading GIN index then has no reader and is dropped; the
  # tenant-leading B-tree stays for `cxo_window/4`. Its order is the Message
  # order of `search/3` and `search_groups/3` too. The GIN indexes that stay
  # write entries directly, without a pending list to flush inside a writer;
  # the entries already pending are flushed here.

  @disable_ddl_transaction true
  @disable_migration_lock true

  @time_index "conversation_search_documents_group_message_time_idx"
  @tenant_grams_index "conversation_search_documents_tenant_short_grams_idx"
  @direct_gin_indexes [
    "conversation_search_documents_group_short_grams_idx",
    "triage_context_entries_search_idx"
  ]

  def up do
    drop_invalid_index(@time_index)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@time_index}
      ON conversation_search_documents
        (writer_generation, agent_group_id, source_created_at DESC NULLS LAST, source_seq DESC,
         conversation_id DESC, document_id DESC)
      WHERE document_type = 'message'
    """)

    assert_index_contract!(@time_index, [
      "writer_generation",
      "agent_group_id",
      "source_created_at DESC NULLS LAST",
      "document_type = 'message'"
    ])

    for index <- @direct_gin_indexes do
      alter_index!(index, "SET (fastupdate = off)")

      repo().query!(
        """
        SELECT gin_clean_pending_list(index_class.oid)
        FROM pg_class AS index_class
        WHERE index_class.relnamespace = current_schema()::regnamespace
          AND index_class.relname = $1
        """,
        [index]
      )
    end

    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@tenant_grams_index}")
  end

  def down do
    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@tenant_grams_index}
      ON conversation_search_documents USING gin
        (writer_generation, (split_part(agent_group_id, '_', 2)), short_grams)
    """)

    for index <- @direct_gin_indexes do
      alter_index!(index, "RESET (fastupdate)")
    end

    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@time_index}")
  end

  # One short transaction: the lock wait is bounded, so the statement does not
  # queue behind a long transaction and hold back new readers of the table.
  # The timeout ends with the transaction.
  defp alter_index!(index, action) do
    sql!("""
    DO $$
    BEGIN
      SET LOCAL lock_timeout = '5s';
      ALTER INDEX IF EXISTS #{index} #{action};
    END
    $$
    """)
  end

  defp drop_invalid_index(name) do
    case index_state(name) do
      [[true, true, _definition]] -> :ok
      [] -> :ok
      _invalid -> sql!("DROP INDEX CONCURRENTLY IF EXISTS #{name}")
    end
  end

  defp assert_index_contract!(name, required_fragments) do
    case index_state(name) do
      [[true, true, definition]] ->
        unless Enum.all?(required_fragments, &String.contains?(definition, &1)) do
          raise "#{name} has an incompatible catalog shape"
        end

      _ ->
        raise "#{name} is missing, invalid, or has an incompatible catalog shape"
    end
  end

  defp index_state(name) do
    repo().query!(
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
    ).rows
  end

  defp sql!(statement), do: repo().query!(statement, [])
end
