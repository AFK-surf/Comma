defmodule SalixStore.Repo.Migrations.SlackGroupTriage do
  use Ecto.Migration

  # Slack group triage (`SalixStore.SlackGroupTriage`). Expand-only: three new
  # tables that old runtimes ignore. They mirror the `lark_suite_triage_*`
  # tables and share no row with them or with the older Slack triage tables.
  #
  # A source is one Slack connect of a Group with its monitoring switch. A
  # chat is one channel a source watches. At most one source of a tenant
  # watches one channel at a time (`slack_group_triage_chats_active_owner_idx`):
  # a Slack Connect channel keeps one id in every workspace it joins, so two
  # connects of a tenant can hear it, and only one Agent Swarm answers there.
  #
  # A batch collects the ambient messages of one channel thread during the
  # debounce window. `effect_started_at` is set in the same locked statement
  # that grants the batch its one write to the channel: a claim that lapses
  # after it is never answered again (`effect_unknown`). The partial index of
  # running investigations keeps the investigation sweep off the settled
  # history.
  #
  # A tenant's row puts it on Slack group triage and takes it off the older
  # Slack triage: the one rollout fact that both engines and every node read.
  # Tenants are named one by one; no row stands for every tenant.
  def up do
    create table(:slack_group_triage_tenants, primary_key: false) do
      add(:tenant_id, :text, primary_key: true)
      add(:updated_by, :text)
      add(:inserted_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create table(:slack_group_triage_sources, primary_key: false) do
      add(:tenant_id, :text, primary_key: true)
      add(:provider, :text, primary_key: true)
      add(:connect_id, :text, primary_key: true)
      add(:group_id, :text, null: false)
      add(:router_agent_id, :text, null: false)
      add(:enabled, :boolean, null: false, default: false)
      add(:updated_by, :text)
      add(:inserted_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(
      constraint(:slack_group_triage_sources, :slack_group_triage_sources_provider_valid,
        check: "provider = 'slack'"
      )
    )

    create(index(:slack_group_triage_sources, [:tenant_id, :group_id]))

    create table(:slack_group_triage_chats, primary_key: false) do
      add(:tenant_id, :text, primary_key: true)
      add(:provider, :text, primary_key: true)
      add(:connect_id, :text, primary_key: true)
      add(:chat_id, :text, primary_key: true)
      add(:group_id, :text, null: false)
      add(:chat_name, :text, null: false, default: "")
      add(:enabled, :boolean, null: false, default: true)
      add(:inserted_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(
      constraint(:slack_group_triage_chats, :slack_group_triage_chats_provider_valid,
        check: "provider = 'slack'"
      )
    )

    execute(
      "CREATE UNIQUE INDEX slack_group_triage_chats_active_owner_idx ON slack_group_triage_chats (tenant_id, provider, chat_id) WHERE enabled = true"
    )

    create table(:slack_group_triage_batches, primary_key: false) do
      add(:id, :text, primary_key: true)
      add(:tenant_id, :text, null: false)
      add(:provider, :text, null: false)
      add(:group_id, :text, null: false)
      add(:connect_id, :text, null: false)
      add(:router_agent_id, :text, null: false)
      add(:chat_id, :text, null: false)
      add(:chat_name, :text, null: false, default: "")
      add(:thread_key, :text, null: false)
      add(:state, :text, null: false)
      add(:due_at, :utc_datetime_usec, null: false)
      add(:lease_holder, :text)
      add(:lease_until, :utc_datetime_usec)
      add(:effect_started_at, :utc_datetime_usec)
      add(:target_message_id, :text, null: false)
      add(:latest_message_at_ms, :bigint, null: false)
      add(:message_ids, {:array, :text}, null: false, default: [])
      add(:messages_json, :jsonb, null: false, default: fragment("'[]'::jsonb"))
      add(:decision_kind, :text)
      add(:reason_code, :text)
      add(:reply_text, :text)
      add(:reaction_emoji, :text)
      add(:task_title, :text)
      add(:task_conversation_id, :text)
      add(:error_code, :text)
      add(:inserted_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
      add(:settled_at, :utc_datetime_usec)
    end

    create(
      constraint(:slack_group_triage_batches, :slack_group_triage_batches_provider_valid,
        check: "provider = 'slack'"
      )
    )

    create(
      constraint(:slack_group_triage_batches, :slack_group_triage_batches_state_valid,
        check: "state IN ('collecting', 'claimed', 'applied', 'stale', 'failed')"
      )
    )

    execute(
      "CREATE UNIQUE INDEX slack_group_triage_batches_collecting_idx ON slack_group_triage_batches (tenant_id, provider, connect_id, chat_id, thread_key) WHERE state = 'collecting'"
    )

    execute(
      "CREATE INDEX slack_group_triage_batches_due_idx ON slack_group_triage_batches (state, due_at)"
    )

    execute(
      "CREATE INDEX slack_group_triage_batches_agent_idx ON slack_group_triage_batches (tenant_id, router_agent_id, inserted_at DESC)"
    )

    execute(
      "CREATE INDEX slack_group_triage_batches_chat_idx ON slack_group_triage_batches (tenant_id, provider, connect_id, chat_id, inserted_at DESC)"
    )

    execute("""
    CREATE INDEX slack_group_triage_batches_investigating_idx
      ON slack_group_triage_batches (due_at, updated_at)
      WHERE state = 'applied' AND decision_kind = 'delegate' AND reason_code = 'investigating'
    """)
  end

  def down do
    drop(table(:slack_group_triage_tenants))
    drop(table(:slack_group_triage_batches))
    drop(table(:slack_group_triage_chats))
    drop(table(:slack_group_triage_sources))
  end
end
