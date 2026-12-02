defmodule BillingCore.Repo.Migrations.AddOrgBillingControls do
  use Ecto.Migration

  def up do
    execute("""
    ALTER TABLE team_workspace_pools
      ADD COLUMN IF NOT EXISTS daily_spend_cap_credits bigint CHECK (daily_spend_cap_credits > 0),
      ADD COLUMN IF NOT EXISTS monthly_spend_cap_credits bigint CHECK (monthly_spend_cap_credits > 0),
      ADD COLUMN IF NOT EXISTS alert_thresholds_pct integer[] NOT NULL DEFAULT '{50,80,100}',
      ADD COLUMN IF NOT EXISTS alert_channels jsonb NOT NULL
        DEFAULT '{"email":true,"slack":false,"feishu":false,"lark":false}'::jsonb,
      ADD COLUMN IF NOT EXISTS alert_targets jsonb NOT NULL DEFAULT '{}'::jsonb
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS org_billing_alert_deliveries (
      id text PRIMARY KEY,
      org_id text NOT NULL,
      alert_kind text NOT NULL CHECK (
        alert_kind IN ('daily_threshold', 'monthly_threshold', 'daily_cap_exceeded',
                       'monthly_cap_exceeded', 'auto_topup_failed')
      ),
      period_key text NOT NULL,
      threshold_pct integer NOT NULL DEFAULT 0,
      channel text NOT NULL CHECK (channel IN ('email', 'slack', 'feishu', 'lark')),
      status text NOT NULL CHECK (status IN ('pending', 'sent', 'failed')),
      error text,
      inserted_at timestamptz NOT NULL DEFAULT now(),
      updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS org_billing_alert_deliveries_dedup_uidx
      ON org_billing_alert_deliveries (org_id, alert_kind, period_key, threshold_pct, channel)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS org_billing_alert_deliveries_org_inserted_idx
      ON org_billing_alert_deliveries (org_id, inserted_at DESC)
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS org_billing_alert_deliveries")

    execute("""
    ALTER TABLE team_workspace_pools
      DROP COLUMN IF EXISTS daily_spend_cap_credits,
      DROP COLUMN IF EXISTS monthly_spend_cap_credits,
      DROP COLUMN IF EXISTS alert_thresholds_pct,
      DROP COLUMN IF EXISTS alert_channels,
      DROP COLUMN IF EXISTS alert_targets
    """)
  end
end
