defmodule Mix.Tasks.Cue.OrgPoolCutover do
  @shortdoc "Move legacy organizations to the shared credit pool"
  @moduledoc """
  Show eligible organizations and their current balances by default.

      mix cue.org_pool_cutover
      mix cue.org_pool_cutover --dry-run --exclude-slugs acme
      mix cue.org_pool_cutover --apply --slug acme

  For bulk apply, pass `--all-eligible` and a nonempty `--exclude-slugs` list.
  Pass comma-separated lists to `--exclude-slugs` and `--exclude-org-ids`.
  Use `--seed-prepaid-credits N` to issue one transition grant per organization.
  Use `--allow-zero-balance` to switch an organization with an empty pool.

  ## Organization credit pool cutover

  ### Staging checks

  1. Use an approved Staging release from `main` that includes the organization billing features.
  2. Use Stripe test mode and a test organization such as `acme`.
  3. Bind a test card and buy prepaid credits. Confirm one grant after Stripe confirms payment.
  4. Fund the pool with monthly seat credits and two prepaid grants.
  5. Run platform usage from a Team Workspace and an Agent Swarm.
  6. Check one charge that uses the last seat credits and then prepaid credits.
  7. Check which prepaid grant the charge uses first. Require the oldest prepaid grant first for FIFO sign-off.
  8. Enable automatic top-ups. Spend below the threshold and confirm one payment and one grant.
  9. Set daily and monthly spend caps. Check each cap separately with credits still available.
  10. Confirm the cap blocks new platform usage. Check one alert per threshold and period in each configured channel.
  11. Check email, Slack, Feishu, and Lark with test destinations.
  12. Query the usage audit for the test period. Compare the CSV and JSON exports with the grant debits.
  13. Refund a partly used test top-up in full. Confirm the refund removes unspent credits and preserves settled usage.
  14. Run a model call with the organization’s OpenRouter key. Confirm the provider bills the call and the pool stays unchanged.
  15. Run chargeable usage in a Personal Workspace. Confirm it uses its own balance.
  16. Rehearse the production steps and rollback on a test organization with a legacy grant.

  ### Production batches

  Use the approved release and the BillingCore and BridgeForTeams databases for the same environment.
  Run the Mix task from `systems/` with the configuration for that release. Save the JSON report in the operations record.

  ```sh
  mix cue.org_pool_cutover --dry-run --exclude-slugs acme-contract
  mix cue.org_pool_cutover --apply --slug acme
  ```

  1. Compare the inventory with the organizations approved for this batch.
  2. Pass `--exclude-slugs` or `--exclude-org-ids` with comma-separated values to hold organizations back.
  3. Check the pool balance, expiring credits, spend controls, and current grant IDs for the first organization.
  4. Apply to one organization with `--org-id` or `--slug` first.
  5. Use `--seed-prepaid-credits N` only for an approved transition grant.
  6. Keep the default balance check. Use `--allow-zero-balance` only for an approved empty-pool switch.
  7. Save the revoked grant IDs, `revoked_at`, and the before and after results.
  8. Confirm the report shows `cft_shares_pool: true` and `entitlement_mode: "metered"`.
  9. Run a small chargeable Agent Swarm call. Confirm its debit in the target pool.
  10. Repeat for the remaining approved organizations. Stop the batch on a failed check.

  Bulk apply requires `--all-eligible` with a nonempty `--exclude-slugs` list.
  The task skips a target that has a separate active unlimited grant.
  A repeat apply skips an organization whose legacy grant is already revoked.
  The transition grant uses `cutover:<org_id>` as its top-up idempotency key.

  On a running release, use RPC for an explicitly selected organization.
  The following command prints the result from the release node.

  ```sh
  bin/comma rpc 'IO.inspect(BridgeForTeams.OrgPoolCutover.run({:slug, "acme"}, mode: :apply))'
  ```

  ### Rollback

  1. Stop the remaining batch.
  2. Read the affected organization's `revoked_grant_ids`, `billing_account_id`, and `revoked_at`.
  3. Use BillingCore PostgreSQL for the same environment. Start a transaction and lock the billing account.
  4. Restore only the saved legacy grants that still match the cutover timestamp.
  5. Compare the returned grant IDs with the report. Roll back the transaction if they differ.
  6. Commit the transaction after all expected IDs match.
  7. Verify `BridgeForTeams.Billing.org_billing_summary/1` returns `entitlement_mode: "unlimited_metered"`.
  8. Check that a new Agent Swarm call uses the legacy entitlement.

  Replace the sample values below with those from one cutover report.

  ```sql
  BEGIN;
  SELECT id FROM billing_accounts
  WHERE id = 'bridge-ba-example'
  FOR NO KEY UPDATE;

  UPDATE credit_grants
  SET status = 'active', updated_at = now()
  WHERE billing_account_id = 'bridge-ba-example'
    AND id IN ('grant_example')
    AND package_code = 'bridge_platform_unlimited'
    AND status = 'revoked'
    AND updated_at = TIMESTAMPTZ '2026-12-02T12:00:00Z'
    AND valid_from <= now()
    AND (expires_at IS NULL OR expires_at > now())
  RETURNING id;
  ```

  Keep the pool, purchased credits, and posted ledger entries.
  Review any transition grant with the billing operator before a separate compensation.
  """
  use Mix.Task

  alias BridgeForTeams.OrgPoolCutover

  @switches [
    dry_run: :boolean,
    apply: :boolean,
    org_id: :string,
    slug: :string,
    all_eligible: :boolean,
    exclude_slugs: :string,
    exclude_org_ids: :string,
    seed_prepaid_credits: :integer,
    allow_zero_balance: :boolean
  ]

  @impl Mix.Task
  def run(args) do
    {selection, opts} = parse!(args)
    Mix.Task.run("app.config")

    result =
      with_repo(BridgeForTeams.Repo, fn ->
        with_repo(BillingCore.Repo, fn -> OrgPoolCutover.run(selection, opts) end)
      end)

    case result do
      {:ok, report} ->
        Mix.shell().info(Jason.encode!(report, pretty: true))
        if report.counts.error > 0, do: Mix.raise("Review the cutover errors in the report.")

      {:error, :not_found} ->
        Mix.raise("The selected organization does not exist.")
    end
  end

  defp with_repo(repo, fun) do
    case Ecto.Migrator.with_repo(repo, fn _repo -> fun.() end) do
      {:ok, result, _started_apps} -> result
      {:error, reason} -> Mix.raise("Could not start #{inspect(repo)}. #{inspect(reason)}")
    end
  end

  @doc false
  def parse!(args) do
    opts = OptionParser.parse!(args, strict: @switches) |> flags_only!()
    mode = if opts[:apply], do: :apply, else: :dry_run
    excludes = csv(opts[:exclude_slugs])
    exclude_ids = Enum.map(csv(opts[:exclude_org_ids]), &uuid!/1)
    seed = opts[:seed_prepaid_credits]

    if opts[:apply] && opts[:dry_run], do: Mix.raise("Select either --apply or --dry-run.")

    if mode == :dry_run and (seed || opts[:allow_zero_balance]) do
      Mix.raise("The seed and zero-balance options require --apply.")
    end

    if seed && seed not in 1..9_223_372_036_854_775_807 do
      Mix.raise("--seed-prepaid-credits must be a positive credit count.")
    end

    selection =
      case {opts[:org_id], opts[:slug], opts[:all_eligible]} do
        {id, nil, all} when is_binary(id) and all != true ->
          {:org_id, uuid!(id)}

        {nil, slug, all} when is_binary(slug) and slug != "" and all != true ->
          {:slug, slug}

        {nil, nil, true} when mode == :dry_run or excludes != [] ->
          :all_eligible

        {nil, nil, all} when mode == :dry_run and all != true ->
          :all_eligible

        _ ->
          Mix.raise("Select --org-id, --slug, or --all-eligible with a nonempty --exclude-slugs.")
      end

    {selection,
     [
       mode: mode,
       exclude_slugs: excludes,
       exclude_org_ids: exclude_ids,
       seed_prepaid_credits: seed,
       allow_zero_balance: opts[:allow_zero_balance] == true
     ]}
  end

  defp flags_only!({opts, []}), do: opts
  defp flags_only!({_opts, _args}), do: Mix.raise("Pass flags only.")

  defp csv(nil), do: []

  defp csv(value),
    do: value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp uuid!(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} when byte_size(value) == 36 -> id
      _ -> Mix.raise("Use a UUID for organization IDs.")
    end
  end
end
