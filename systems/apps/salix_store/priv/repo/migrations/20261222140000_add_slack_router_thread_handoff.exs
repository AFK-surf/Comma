defmodule SalixStore.Repo.Migrations.AddSlackRouterThreadHandoff do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true
  @lock_timeout "5s"

  def up do
    execute("SET lock_timeout TO '#{@lock_timeout}'")

    execute("""
    ALTER TABLE slack_router_thread_participations
    ADD COLUMN IF NOT EXISTS pending_recipient_id text,
    ADD COLUMN IF NOT EXISTS address_ts_us bigint,
    ADD COLUMN IF NOT EXISTS status_ts_us bigint
    """)

    replace_status_check("'participating', 'not_participating', 'left', 'yielded'")
    execute("RESET lock_timeout")
  end

  def down do
    execute("SET lock_timeout TO '#{@lock_timeout}'")

    # The old check has no yielded status. A yielded Router did not continue.
    execute("""
    UPDATE slack_router_thread_participations
    SET participation_status = 'not_participating'
    WHERE participation_status = 'yielded'
    """)

    replace_status_check("'participating', 'not_participating', 'left'")

    execute("""
    ALTER TABLE slack_router_thread_participations
    DROP COLUMN IF EXISTS pending_recipient_id,
    DROP COLUMN IF EXISTS address_ts_us,
    DROP COLUMN IF EXISTS status_ts_us
    """)

    execute("RESET lock_timeout")
  end

  # One statement, so a retry never observes the table without the constraint.
  defp replace_status_check(statuses) do
    execute("""
    ALTER TABLE slack_router_thread_participations
    DROP CONSTRAINT IF EXISTS slack_router_thread_participations_valid_status,
    ADD CONSTRAINT slack_router_thread_participations_valid_status
    CHECK (participation_status IN (#{statuses})) NOT VALID
    """)
  end
end
