defmodule SalixStore.Repo.Migrations.DropSalixSessionHandoffs do
  @moduledoc """
  Retire the `salix_session_handoffs` table. Living handoff projections were
  replaced by 0-LLM handover and Standing Memory, and no runtime after that
  release reads or writes `salix_session_handoffs`.

  Before a contract operation selects this step, the operator confirms that
  every running instance of the environment is on a release without readers or
  writers for `salix_session_handoffs`. `down` recreates the table empty.
  """
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout = '5s'")
    execute("DROP TABLE IF EXISTS salix_session_handoffs")
  end

  def down do
    execute("""
    CREATE TABLE IF NOT EXISTS salix_session_handoffs (
      agent_id text NOT NULL,
      session_id text NOT NULL,
      revision bigint NOT NULL,
      base_summary_sequence bigint NOT NULL,
      base_compacted_through bigint NOT NULL,
      covered_message_id bigint NOT NULL,
      prefix_digest text NOT NULL,
      value jsonb NOT NULL,
      updated_at timestamptz NOT NULL,
      PRIMARY KEY (agent_id, session_id),
      FOREIGN KEY (agent_id, session_id)
        REFERENCES salix_sessions (agent_id, session_id)
        ON DELETE CASCADE
    )
    """)
  end
end
