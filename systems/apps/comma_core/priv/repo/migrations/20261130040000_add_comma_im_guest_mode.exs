defmodule Comma.Repo.Migrations.AddCommaImGuestMode do
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout TO '5s'")

    alter table(:comma_guest_policy) do
      add(:im_enabled, :boolean, null: false, default: false)
      add(:imessage_guest_enabled, :boolean, null: false, default: true)
      add(:telegram_guest_enabled, :boolean, null: false, default: true)
      add(:im_pause_existing_when_disabled, :boolean, null: false, default: true)
      add(:im_daily_creation_limit, :integer, null: false, default: 1000)
      add(:im_hourly_creation_limit, :integer, null: false, default: 100)
      add(:im_trial_credits, :bigint, null: false, default: 2_000_000)
      add(:telegram_trial_credits, :bigint, null: false, default: 500_000)
      add(:telegram_verified_trial_credits, :bigint, null: false, default: 1_000_000)
      add(:telegram_premium_trial_credits, :bigint, null: false, default: 1_000_000)
      add(:imessage_daily_budget_credits, :bigint, null: false, default: 100_000_000)
      add(:telegram_daily_budget_credits, :bigint, null: false, default: 50_000_000)
      add(:telegram_verified_daily_budget_credits, :bigint, null: false, default: 50_000_000)
      add(:telegram_require_entry_token, :boolean, null: false, default: false)
    end

    drop(constraint(:comma_guest_policy, :comma_guest_policy_valid))

    execute("""
    ALTER TABLE comma_guest_policy
    ADD CONSTRAINT comma_guest_policy_valid CHECK (
      id = 1
      AND (NOT enabled OR salix_tenant_id IS NOT NULL)
      AND (NOT im_enabled OR salix_tenant_id IS NOT NULL)
      AND daily_creation_limit BETWEEN 0 AND 100000
      AND im_daily_creation_limit BETWEEN 0 AND 100000
      AND im_hourly_creation_limit BETWEEN 0 AND 100000
      AND im_trial_credits BETWEEN 0 AND 20000000
      AND telegram_trial_credits BETWEEN 0 AND 20000000
      AND telegram_verified_trial_credits BETWEEN 0 AND 20000000
      AND telegram_premium_trial_credits BETWEEN 0 AND 20000000
      AND imessage_daily_budget_credits BETWEEN 0 AND 1000000000
      AND telegram_daily_budget_credits BETWEEN 0 AND 1000000000
      AND telegram_verified_daily_budget_credits BETWEEN 0 AND 1000000000
      AND tenant_concurrency BETWEEN 1 AND 512
      AND session_ttl_seconds BETWEEN 3600 AND 2592000
      AND pow_difficulty BETWEEN 8 AND 24
      AND revision >= 0
    )
    """)

    create table(:comma_im_guest_peers, primary_key: false) do
      add(:provider, :text, primary_key: true)
      add(:peer_id, :text, primary_key: true)

      add(
        :guest_user_id,
        references(:comma_users, type: :text, on_delete: :restrict),
        null: false
      )

      add(
        :guest_workspace_id,
        references(:comma_workspaces, type: :text, on_delete: :restrict),
        null: false
      )

      add(:transport, :text, null: false)
      add(:chat_guid, :text)
      add(:agent_user_id, :text)
      add(:peer_label, :text)
      add(:locale, :text, null: false, default: "en")
      add(:is_premium, :boolean, null: false, default: false)
      add(:entry_verified, :boolean, null: false, default: false)
      add(:trial_credits_granted, :bigint, null: false, default: 0)
      add(:inbound_window_started_at, :utc_datetime_usec)
      add(:inbound_window_count, :integer, null: false, default: 0)
      add(:inbound_hour_started_at, :utc_datetime_usec)
      add(:inbound_hour_count, :integer, null: false, default: 0)

      add(
        :converted_user_id,
        references(:comma_users, type: :text, on_delete: :nilify_all)
      )

      add(:converted_at, :utc_datetime_usec)
      add(:exhausted_notified_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    execute("""
    ALTER TABLE comma_im_guest_peers
    ADD CONSTRAINT comma_im_guest_peers_valid CHECK (
      provider IN ('imessage', 'telegram')
      AND peer_id <> ''
      AND locale IN ('en', 'zh')
      AND trial_credits_granted >= 0
      AND inbound_window_count >= 0
      AND inbound_hour_count >= 0
      AND (converted_user_id IS NULL OR converted_at IS NOT NULL)
    )
    """)

    create(unique_index(:comma_im_guest_peers, [:guest_user_id]))
    create(unique_index(:comma_im_guest_peers, [:guest_workspace_id]))

    create(
      index(:comma_im_guest_peers, [:inserted_at], name: :comma_im_guest_peers_created_index)
    )

    create(
      index(:comma_im_guest_peers, [:provider, :inserted_at],
        name: :comma_im_guest_peers_provider_created_index
      )
    )

    create(
      index(:comma_im_guest_peers, [:provider, :entry_verified, :inserted_at],
        name: :comma_im_guest_peers_pool_created_index
      )
    )

    create table(:comma_im_guest_claims, primary_key: false) do
      add(:token_hash, :binary, primary_key: true)
      add(:claim_nonce, :binary)
      add(:provider, :text, null: false)
      add(:peer_id, :text, null: false)

      add(
        :guest_user_id,
        references(:comma_users, type: :text, on_delete: :delete_all),
        null: false
      )

      add(:expires_at, :utc_datetime_usec, null: false)
      add(:consumed_at, :utc_datetime_usec)

      add(
        :consumed_by_user_id,
        references(:comma_users, type: :text, on_delete: :nilify_all)
      )

      add(:inserted_at, :utc_datetime_usec, null: false)
    end

    execute("""
    ALTER TABLE comma_im_guest_claims
    ADD CONSTRAINT comma_im_guest_claims_valid CHECK (
      provider IN ('imessage', 'telegram')
      AND peer_id <> ''
      AND (consumed_by_user_id IS NULL OR consumed_at IS NOT NULL)
    )
    """)

    create(index(:comma_im_guest_claims, [:guest_user_id, :expires_at]))
    create(index(:comma_im_guest_claims, [:expires_at]))

    create table(:comma_im_guest_entry_tokens, primary_key: false) do
      add(:token_hash, :binary, primary_key: true)
      add(:provider, :text, null: false)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:claimed_peer_id, :text)
      add(:claimed_at, :utc_datetime_usec)
      add(:inserted_at, :utc_datetime_usec, null: false)
    end

    execute("""
    ALTER TABLE comma_im_guest_entry_tokens
    ADD CONSTRAINT comma_im_guest_entry_tokens_valid CHECK (
      provider IN ('telegram')
      AND (claimed_peer_id IS NULL) = (claimed_at IS NULL)
    )
    """)

    create(index(:comma_im_guest_entry_tokens, [:provider, :claimed_peer_id, :claimed_at]))
    create(index(:comma_im_guest_entry_tokens, [:expires_at]))
  end

  def down do
    raise "Preserve IM guest peer trial history and claims. Use a forward migration."
  end
end
