defmodule Comma.Repo.Migrations.AddAfkIdProvider do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @index "comma_user_identities_afk_id_owner_unique"

  def up do
    replace_constraint(
      "comma_user_identities",
      "comma_user_identities_provider_valid",
      "provider IN ('google', 'apple', 'ssh', 'afk_id')"
    )

    if index_state() == [[false]] do
      repo().query!("DROP INDEX CONCURRENTLY IF EXISTS public.#{@index}")
    end

    repo().query!("""
    CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS #{@index}
      ON public.comma_user_identities (user_id, provider)
      WHERE provider = 'afk_id'
    """)

    unless index_state() == [[true]], do: raise("public.#{@index} is missing or invalid")

    replace_constraint(
      "comma_auth_sessions",
      "comma_auth_sessions_source_method_valid",
      """
      (session_source = 'user_login' AND auth_method IN ('email_otp', 'review_code', 'google', 'apple', 'watch_pairing', 'raycast_pairing', 'ssh_public_key', 'guest', 'afk_id')) OR
      (session_source = 'ops_api' AND auth_method IS NULL) OR
      (session_source = 'channel_task_panel' AND auth_method = 'telegram_miniapp')
      """
    )
  end

  def down do
    replace_constraint(
      "comma_auth_sessions",
      "comma_auth_sessions_source_method_valid",
      """
      (session_source = 'user_login' AND auth_method IN ('email_otp', 'review_code', 'google', 'apple', 'watch_pairing', 'raycast_pairing', 'ssh_public_key', 'guest')) OR
      (session_source = 'ops_api' AND auth_method IS NULL) OR
      (session_source = 'channel_task_panel' AND auth_method = 'telegram_miniapp')
      """
    )

    repo().query!("DROP INDEX CONCURRENTLY IF EXISTS public.#{@index}")

    replace_constraint(
      "comma_user_identities",
      "comma_user_identities_provider_valid",
      "provider IN ('google', 'apple', 'ssh')"
    )
  end

  defp replace_constraint(table, constraint_name, check_sql) do
    {:ok, _} =
      repo().transaction(fn ->
        repo().query!("SET LOCAL lock_timeout TO '5s'")
        repo().query!("ALTER TABLE public.#{table} DROP CONSTRAINT IF EXISTS #{constraint_name}")

        repo().query!("""
        ALTER TABLE public.#{table}
        ADD CONSTRAINT #{constraint_name} CHECK (
          #{check_sql}
        ) NOT VALID
        """)
      end)
  end

  defp index_state do
    repo().query!("""
    SELECT indisvalid AND indisready FROM pg_index
    WHERE indexrelid = to_regclass('public.#{@index}')
    """).rows
  end
end
