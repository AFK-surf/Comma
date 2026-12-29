defmodule BillingCore.Repo.Migrations.RelaxStripeEventPayloadDigest do
  use Ecto.Migration

  def up do
    execute("ALTER TABLE billing_stripe_events ALTER COLUMN payload_digest DROP NOT NULL")
  end

  def down do
    :ok
  end
end
