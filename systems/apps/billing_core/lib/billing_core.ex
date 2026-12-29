defmodule BillingCore do
  @moduledoc """
  Neutral billing primitives for pricing, credit charging, backfill, and
  fee control.

  PostgreSQL (`BillingCore.Repo`) is the only ledger. `BillingCore.RepoCharges`
  charges metered usage, `BillingCore.Credits` issues and reduces grants, and
  `BillingCore.FeeControl` decides admission from the same rows.
  """
end
