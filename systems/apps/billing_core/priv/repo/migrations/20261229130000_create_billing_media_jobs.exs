defmodule BillingCore.Repo.Migrations.CreateBillingMediaJobs do
  use Ecto.Migration

  # Credits held for paid media jobs (`BillingCore.MediaJobs`). The new column has
  # a constant default, so no row is rewritten. The CHECK is NOT VALID here: the
  # next migration validates it without blocking writes.
  def up do
    execute("ALTER TABLE credit_grants ADD COLUMN held_credits bigint NOT NULL DEFAULT 0")

    execute("""
    ALTER TABLE credit_grants
      ADD CONSTRAINT credit_grants_held_credits_check
      CHECK (held_credits >= 0 AND held_credits <= remaining_credits) NOT VALID
    """)

    execute("""
    CREATE TABLE billing_media_jobs (
      id text PRIMARY KEY,
      billing_account_id text NOT NULL,
      payer_billing_account_id text NOT NULL,
      idempotency_key text NOT NULL,
      status text NOT NULL DEFAULT 'reserved'
        CHECK (status IN ('reserved', 'submitted', 'succeeded', 'failed')),
      resource_kind text NOT NULL,
      provider text NOT NULL,
      sku text NOT NULL,
      catalog_model text,
      channel text,
      list_credits bigint NOT NULL CHECK (list_credits >= 0),
      reserved_credits bigint NOT NULL CHECK (reserved_credits >= 0),
      allocations jsonb NOT NULL DEFAULT '[]'::jsonb
        CHECK (jsonb_typeof(allocations) = 'array'),
      provider_job_id text,
      lease_expires_at timestamptz NOT NULL,
      deadline_at timestamptz NOT NULL,
      settled_credits bigint CHECK (settled_credits >= 0),
      failure_reason text,
      inserted_at timestamptz NOT NULL,
      updated_at timestamptz NOT NULL,
      CHECK (status <> 'submitted' OR provider_job_id IS NOT NULL),
      CHECK ((status = 'succeeded') = (settled_credits IS NOT NULL))
    )
    """)

    execute("""
    CREATE UNIQUE INDEX billing_media_jobs_account_idempotency_uidx
      ON billing_media_jobs (billing_account_id, idempotency_key)
    """)

    execute("""
    CREATE INDEX billing_media_jobs_deadline_idx
      ON billing_media_jobs (deadline_at, id) WHERE status IN ('reserved', 'submitted')
    """)

    execute("""
    CREATE INDEX billing_media_jobs_lease_idx
      ON billing_media_jobs (lease_expires_at, id) WHERE status IN ('reserved', 'submitted')
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS billing_media_jobs")

    execute(
      "ALTER TABLE credit_grants DROP CONSTRAINT IF EXISTS credit_grants_held_credits_check"
    )

    execute("ALTER TABLE credit_grants DROP COLUMN IF EXISTS held_credits")
  end
end
