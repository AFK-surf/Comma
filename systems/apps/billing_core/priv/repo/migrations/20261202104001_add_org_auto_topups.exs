defmodule BillingCore.Repo.Migrations.AddOrgAutoTopups do
  use Ecto.Migration

  def up do
    execute("""
    ALTER TABLE team_workspace_pools
      ADD COLUMN IF NOT EXISTS stripe_default_payment_method_id text,
      ADD COLUMN IF NOT EXISTS stripe_payment_method_brand text,
      ADD COLUMN IF NOT EXISTS stripe_payment_method_last4 text,
      ADD COLUMN IF NOT EXISTS stripe_payment_method_event_at bigint,
      ADD COLUMN IF NOT EXISTS stripe_payment_method_event_id text,
      ADD COLUMN IF NOT EXISTS auto_topup_enabled boolean NOT NULL DEFAULT false,
      ADD COLUMN IF NOT EXISTS auto_topup_threshold_credits bigint CHECK (auto_topup_threshold_credits >= 0),
      ADD COLUMN IF NOT EXISTS auto_topup_amount_credits bigint CHECK (auto_topup_amount_credits > 0),
      ADD COLUMN IF NOT EXISTS auto_topup_monthly_cap_credits bigint CHECK (auto_topup_monthly_cap_credits > 0),
      ADD COLUMN IF NOT EXISTS auto_topup_paused_reason text,
      ADD COLUMN IF NOT EXISTS auto_topup_paused_at timestamptz
    """)

    execute("""
    CREATE TABLE org_auto_topup_jobs (
      id text PRIMARY KEY,
      org_id text NOT NULL,
      pool_billing_account_id text NOT NULL REFERENCES billing_accounts(id),
      idempotency_key text NOT NULL UNIQUE,
      amount_credits bigint NOT NULL CHECK (amount_credits > 0),
      amount_cents bigint NOT NULL CHECK (amount_cents > 0),
      currency text NOT NULL DEFAULT 'usd',
      status text NOT NULL CHECK (status IN ('pending', 'processing', 'succeeded', 'failed', 'skipped')),
      stripe_customer_id text,
      stripe_payment_method_id text,
      stripe_payment_intent_id text,
      stripe_request_started_at timestamptz,
      failure_code text,
      failure_message text,
      triggered_balance_credits bigint,
      inserted_at timestamptz NOT NULL DEFAULT now(),
      updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    execute("""
    CREATE UNIQUE INDEX org_auto_topup_jobs_org_inflight_uidx
      ON org_auto_topup_jobs (org_id) WHERE status IN ('pending', 'processing')
    """)

    execute("""
    CREATE INDEX org_auto_topup_jobs_org_inserted_idx
      ON org_auto_topup_jobs (org_id, inserted_at DESC)
    """)

    execute("""
    CREATE INDEX org_auto_topup_jobs_org_completed_idx
      ON org_auto_topup_jobs (org_id, updated_at) WHERE status = 'succeeded'
    """)

    execute("""
    CREATE INDEX org_auto_topup_jobs_recovery_idx
      ON org_auto_topup_jobs (updated_at) WHERE status = 'processing'
    """)
  end

  def down do
    execute("DROP TABLE org_auto_topup_jobs")

    execute("""
    ALTER TABLE team_workspace_pools
      DROP COLUMN stripe_default_payment_method_id,
      DROP COLUMN stripe_payment_method_brand,
      DROP COLUMN stripe_payment_method_last4,
      DROP COLUMN stripe_payment_method_event_at,
      DROP COLUMN stripe_payment_method_event_id,
      DROP COLUMN auto_topup_enabled,
      DROP COLUMN auto_topup_threshold_credits,
      DROP COLUMN auto_topup_amount_credits,
      DROP COLUMN auto_topup_monthly_cap_credits,
      DROP COLUMN auto_topup_paused_reason,
      DROP COLUMN auto_topup_paused_at
    """)
  end
end
