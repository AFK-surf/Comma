defmodule BillingCore.Repo.Migrations.ValidateCreditGrantsHeldCredits do
  use Ecto.Migration

  # Reads the whole table under SHARE UPDATE EXCLUSIVE, so charges keep running.
  def up do
    execute("ALTER TABLE credit_grants VALIDATE CONSTRAINT credit_grants_held_credits_check")
  end

  def down, do: :ok
end
