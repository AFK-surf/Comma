defmodule BillingCore.Repo.Migrations.AddPersonalAutoTopupSettings do
  use Ecto.Migration

  def up do
    execute("ALTER TABLE billing_one_time_purchases ALTER COLUMN period_end DROP NOT NULL")

    execute("""
    CREATE TABLE billing_auto_topup_settings (
      billing_account_id text PRIMARY KEY REFERENCES billing_accounts(id),
      enabled boolean NOT NULL DEFAULT false,
      threshold_credits bigint NOT NULL CHECK (threshold_credits >= 0),
      pack_version text NOT NULL,
      monthly_cap_credits bigint NOT NULL CHECK (monthly_cap_credits > 0),
      payment_method_id text NOT NULL,
      version_token text NOT NULL
    )
    """)

    execute("""
    ALTER TABLE org_auto_topup_jobs
      ALTER COLUMN org_id DROP NOT NULL,
      ADD COLUMN pack_version text
    """)
  end

  def down do
    execute("""
    ALTER TABLE org_auto_topup_jobs
      ALTER COLUMN org_id SET NOT NULL,
      DROP COLUMN pack_version
    """)

    execute("DROP TABLE billing_auto_topup_settings")
    execute("ALTER TABLE billing_one_time_purchases ALTER COLUMN period_end SET NOT NULL")
  end
end
