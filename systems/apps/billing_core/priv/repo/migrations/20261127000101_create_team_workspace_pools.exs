defmodule BillingCore.Repo.Migrations.CreateTeamWorkspacePools do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE team_workspace_pools (
      org_id text PRIMARY KEY,
      pool_billing_account_id text NOT NULL UNIQUE REFERENCES billing_accounts(id),
      org_billing_account_id text NOT NULL,
      default_member_cap_credits bigint NOT NULL DEFAULT 80000000,
      credits_per_seat bigint NOT NULL DEFAULT 80000000,
      inserted_at timestamptz NOT NULL DEFAULT now(),
      updated_at timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT team_workspace_pools_default_cap_check CHECK (default_member_cap_credits >= 0),
      CONSTRAINT team_workspace_pools_credits_per_seat_check CHECK (credits_per_seat >= 0)
    )
    """)

    execute("""
    CREATE TABLE team_workspace_pool_windows (
      id text PRIMARY KEY,
      org_id text NOT NULL,
      pool_billing_account_id text NOT NULL REFERENCES billing_accounts(id),
      cycle_id text,
      window_index integer NOT NULL,
      period_start timestamptz NOT NULL,
      period_end timestamptz NOT NULL,
      inserted_at timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT team_workspace_pool_windows_period_check CHECK (period_end > period_start)
    )
    """)

    execute("""
    CREATE UNIQUE INDEX team_workspace_pool_windows_org_period_start_uidx
      ON team_workspace_pool_windows (org_id, period_start)
    """)

    execute("""
    CREATE INDEX team_workspace_pool_windows_org_period_idx
      ON team_workspace_pool_windows (org_id, period_start, period_end)
    """)

    execute("""
    CREATE INDEX team_workspace_pool_windows_pool_period_idx
      ON team_workspace_pool_windows (pool_billing_account_id, period_start, period_end)
    """)

    execute("""
    DO $$
    BEGIN
      CREATE EXTENSION IF NOT EXISTS btree_gist;
      ALTER TABLE team_workspace_pool_windows
        ADD CONSTRAINT team_workspace_pool_windows_no_overlap
        EXCLUDE USING gist (org_id WITH =, tstzrange(period_start, period_end, '[)') WITH &&);
    EXCEPTION
      WHEN insufficient_privilege OR undefined_file OR feature_not_supported THEN
        NULL;
    END
    $$;
    """)

    execute("""
    CREATE TABLE team_workspace_pool_allocations (
      id text PRIMARY KEY,
      org_id text NOT NULL,
      pool_billing_account_id text NOT NULL REFERENCES billing_accounts(id),
      window_id text NOT NULL REFERENCES team_workspace_pool_windows(id),
      cycle_id text,
      provider text NOT NULL,
      payment_key text NOT NULL,
      invoice_id text,
      grant_id text REFERENCES credit_grants(id),
      target_seats integer NOT NULL,
      delta_credits bigint NOT NULL,
      status text NOT NULL,
      disputes jsonb NOT NULL DEFAULT '{}'::jsonb,
      refunded boolean NOT NULL DEFAULT false,
      inserted_at timestamptz NOT NULL DEFAULT now(),
      updated_at timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT team_workspace_pool_allocations_provider_check CHECK (
        provider IN ('stripe', 'm2square', 'manual')
      ),
      CONSTRAINT team_workspace_pool_allocations_seats_check CHECK (target_seats >= 0),
      CONSTRAINT team_workspace_pool_allocations_delta_check CHECK (delta_credits >= 0),
      CONSTRAINT team_workspace_pool_allocations_status_check CHECK (
        status IN ('planned', 'active', 'suspended', 'revoked')
      )
    )
    """)

    execute("""
    CREATE UNIQUE INDEX team_workspace_pool_allocations_provider_payment_window_uidx
      ON team_workspace_pool_allocations (provider, payment_key, window_id)
    """)

    execute("""
    CREATE UNIQUE INDEX team_workspace_pool_allocations_grant_id_uidx
      ON team_workspace_pool_allocations (grant_id)
      WHERE grant_id IS NOT NULL
    """)

    execute("""
    CREATE INDEX team_workspace_pool_allocations_org_payment_idx
      ON team_workspace_pool_allocations (org_id, provider, payment_key)
    """)

    execute("""
    CREATE INDEX team_workspace_pool_allocations_cycle_id_idx
      ON team_workspace_pool_allocations (cycle_id)
    """)

    execute("""
    CREATE INDEX team_workspace_pool_allocations_status_window_idx
      ON team_workspace_pool_allocations (status, window_id)
    """)

    execute("""
    CREATE TABLE team_workspace_member_caps (
      member_billing_account_id text PRIMARY KEY,
      pool_billing_account_id text NOT NULL REFERENCES billing_accounts(id),
      org_id text NOT NULL,
      bft_user_id text NOT NULL,
      comma_user_id text NOT NULL,
      workspace_id text NOT NULL UNIQUE,
      binding_id text NOT NULL,
      binding_version bigint NOT NULL DEFAULT 1,
      cap_credits bigint NOT NULL DEFAULT 80000000,
      cap_is_custom boolean NOT NULL DEFAULT false,
      status text NOT NULL DEFAULT 'active',
      suspended_at timestamptz,
      version_history jsonb NOT NULL DEFAULT '[]'::jsonb,
      updated_by_user_id text,
      inserted_at timestamptz NOT NULL DEFAULT now(),
      updated_at timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT team_workspace_member_caps_cap_check CHECK (cap_credits >= 0),
      CONSTRAINT team_workspace_member_caps_status_check CHECK (
        status IN ('active', 'suspended')
      )
    )
    """)

    execute("""
    CREATE UNIQUE INDEX team_workspace_member_caps_active_org_user_uidx
      ON team_workspace_member_caps (org_id, bft_user_id)
      WHERE status = 'active'
    """)

    execute("""
    CREATE INDEX team_workspace_member_caps_org_status_idx
      ON team_workspace_member_caps (org_id, status)
    """)

    execute("""
    CREATE INDEX team_workspace_member_caps_pool_idx
      ON team_workspace_member_caps (pool_billing_account_id)
    """)

    execute("""
    CREATE TABLE team_workspace_binding_watermarks (
      org_id text NOT NULL,
      bft_user_id text NOT NULL,
      binding_id text NOT NULL,
      last_version bigint NOT NULL,
      last_op text NOT NULL,
      target_workspace_id text,
      updated_at timestamptz NOT NULL DEFAULT now(),
      PRIMARY KEY (org_id, bft_user_id),
      CONSTRAINT team_workspace_binding_watermarks_op_check CHECK (
        last_op IN ('provision', 'suspend')
      )
    )
    """)

    execute("""
    CREATE TABLE team_workspace_member_usage_windows (
      org_id text NOT NULL,
      bft_user_id text NOT NULL,
      window_id text NOT NULL REFERENCES team_workspace_pool_windows(id),
      member_billing_account_id text NOT NULL,
      period_start timestamptz NOT NULL,
      period_end timestamptz NOT NULL,
      used_credits bigint NOT NULL DEFAULT 0,
      pool_debited_credits bigint NOT NULL DEFAULT 0,
      updated_at timestamptz NOT NULL DEFAULT now(),
      PRIMARY KEY (org_id, bft_user_id, window_id)
    )
    """)

    execute("""
    CREATE INDEX team_workspace_member_usage_windows_org_window_idx
      ON team_workspace_member_usage_windows (org_id, window_id)
    """)

    execute("""
    CREATE INDEX team_workspace_member_usage_windows_member_window_idx
      ON team_workspace_member_usage_windows (member_billing_account_id, window_id)
    """)
  end

  def down do
    execute("DROP TABLE team_workspace_member_usage_windows")
    execute("DROP TABLE team_workspace_binding_watermarks")
    execute("DROP TABLE team_workspace_member_caps")
    execute("DROP TABLE team_workspace_pool_allocations")
    execute("DROP TABLE team_workspace_pool_windows")
    execute("DROP TABLE team_workspace_pools")
  end
end
