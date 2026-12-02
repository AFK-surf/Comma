defmodule BridgeForTeams.OrgPoolCutover do
  @moduledoc """
  Move legacy Comma for Teams entitlements to the organization credit pool.
  """

  import Ecto.Query

  alias BillingCommerce.TeamWorkspacePool
  alias BillingCore.Repo, as: BillingRepo
  alias BillingCore.TeamWorkspacePools
  alias BridgeForTeams.{Billing, Orgs, Repo}
  alias BridgeForTeams.Schema.Organization
  alias Ecto.Adapters.SQL

  @legacy_package "bridge_platform_unlimited"
  @active_unlimited """
  status = 'active' AND valid_from <= $2
    AND (expires_at IS NULL OR expires_at > $2)
    AND policy_snapshot #>> '{usage_credits,mode}' = 'unlimited_metered'
  """

  @doc "Return the cutover report for a validated selection and mode."
  def run(selection, opts) do
    mode = Keyword.fetch!(opts, :mode)

    with {:ok, orgs} <- organizations(selection) do
      results = Enum.map(orgs, &process(&1, mode, opts))

      {:ok,
       %{
         mode: mode,
         counts:
           Map.merge(
             %{eligible: 0, switched: 0, skipped: 0, error: 0},
             Enum.frequencies_by(results, & &1.status)
           ),
         results: results
       }}
    end
  end

  defp organizations({:org_id, id}) do
    with {:ok, org} <- Orgs.get_org(id), do: {:ok, [org]}
  end

  defp organizations({:slug, slug}) do
    with {:ok, org} <- Orgs.get_org_by_slug(slug), do: {:ok, [org]}
  end

  defp organizations(:all_eligible) do
    accounts =
      query!(
        """
        SELECT DISTINCT billing_account_id
        FROM credit_grants
        WHERE package_code = $1 AND #{@active_unlimited}
        """,
        [@legacy_package, SystemsClock.utc_now()]
      ).rows
      |> List.flatten()

    orgs =
      from(o in Organization,
        where: o.billing_account_id in ^accounts,
        order_by: [asc: o.slug]
      )
      |> Repo.all()

    {:ok, orgs}
  end

  defp process(org, mode, opts) do
    at = SystemsClock.utc_now()
    before = snapshot(org, at)

    result =
      cond do
        excluded?(org, opts) ->
          skipped(:excluded)

        org.status != "active" ->
          skipped(:inactive_organization)

        before.legacy_grant_ids == [] ->
          skipped(:no_active_legacy_grant)

        not TeamWorkspacePools.org_account?(org.billing_account_id) ->
          skipped(:unsupported_billing_account)

        before.other_unlimited_grant_ids != [] ->
          skipped(:other_unlimited_grant)

        mode == :dry_run ->
          %{status: :eligible}

        mode == :apply ->
          apply_cutover(org, opts)
      end

    Map.merge(
      %{
        org_id: org.id,
        slug: org.slug,
        billing_account_id: org.billing_account_id,
        before: before
      },
      result
    )
  end

  defp excluded?(org, opts) do
    org.id in Keyword.get(opts, :exclude_org_ids, []) or
      org.slug in Keyword.get(opts, :exclude_slugs, [])
  end

  defp apply_cutover(org, opts) do
    case BillingRepo.transaction(fn -> cutover(org, opts) end) do
      {:ok, change} ->
        verify(org, change)

      {:error, {:skip, reason, before}} ->
        Map.put(skipped(reason), :before, before)

      {:error, reason} ->
        %{status: :error, reason: inspect(reason)}
    end
  end

  defp cutover(org, opts) do
    with :ok <- lock_account(org.billing_account_id, "bridge", "organization", org.id) do
      before = snapshot(org, SystemsClock.utc_now())

      with :ok <- check_grants(before),
           {:ok, pool} <-
             TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id, repo: BillingRepo),
           :ok <-
             lock_account(
               pool.pool_billing_account_id,
               "comma_team_pool",
               "organization_team_pool",
               org.id
             ),
           :ok <- align_pool(org, pool),
           :ok <- check_routing(org, pool),
           {:ok, seed} <- maybe_seed(org.id, Keyword.get(opts, :seed_prepaid_credits)),
           revoked_at = SystemsClock.utc_now(),
           :ok <- check_balance(pool.pool_billing_account_id, revoked_at, opts) do
        revoked_ids =
          query!(
            """
            UPDATE credit_grants SET status = 'revoked', updated_at = $3
            WHERE billing_account_id = $1 AND id = ANY($2) AND status = 'active'
            RETURNING id
            """,
            [org.billing_account_id, before.legacy_grant_ids, revoked_at]
          ).rows
          |> List.flatten()
          |> Enum.sort()

        if revoked_ids != before.legacy_grant_ids,
          do: BillingRepo.rollback(:legacy_grants_changed)

        %{before: before, revoked_grant_ids: revoked_ids, revoked_at: revoked_at, seed: seed}
      else
        {:skip, reason} -> BillingRepo.rollback({:skip, reason, before})
        {:error, reason} -> BillingRepo.rollback(reason)
      end
    else
      {:error, reason} -> BillingRepo.rollback(reason)
    end
  end

  defp check_grants(%{legacy_grant_ids: []}), do: {:skip, :no_active_legacy_grant}
  defp check_grants(%{other_unlimited_grant_ids: []}), do: :ok
  defp check_grants(_before), do: {:skip, :other_unlimited_grant}

  defp align_pool(org, pool) do
    canonical_org_account = TeamWorkspacePools.org_billing_account_id(org.id)

    cond do
      pool.org_billing_account_id == org.billing_account_id ->
        :ok

      pool.org_billing_account_id == canonical_org_account and
          String.starts_with?(org.billing_account_id, "bridge-ba-") ->
        # Older pool issuers derived the canonical account even for legacy organizations.
        query!(
          "UPDATE team_workspace_pools SET org_billing_account_id = $2, updated_at = now() WHERE org_id = $1",
          [org.id, org.billing_account_id]
        )

        :ok

      true ->
        {:error, :pool_account_mismatch}
    end
  end

  defp check_routing(org, pool) do
    case TeamWorkspacePools.find_shared_org_pool(BillingRepo, SQL, org.billing_account_id) do
      {:ok, %{org_id: id, pool_billing_account_id: pool_id}}
      when id == org.id and pool_id == pool.pool_billing_account_id ->
        :ok

      _ ->
        {:error, :pool_not_routable}
    end
  end

  defp maybe_seed(_org_id, nil), do: {:ok, nil}

  defp maybe_seed(org_id, credits) do
    with {:ok, grant} <-
           TeamWorkspacePool.issue_prepaid_topup_grant(%{
             org_id: org_id,
             credits: credits,
             idempotency_key: "cutover:#{org_id}",
             repo: BillingRepo
           }) do
      {:ok, Map.take(grant, [:id, :idempotent, :remaining_credits])}
    end
  end

  defp check_balance(pool_id, at, opts) do
    balance = TeamWorkspacePools.pool_balance_at(BillingRepo, SQL, pool_id, at)

    if balance > 0 or Keyword.get(opts, :allow_zero_balance, false),
      do: :ok,
      else: {:skip, :zero_balance}
  end

  defp verify(org, change) do
    case Billing.org_billing_summary(org.id) do
      {:ok, %{cft_shares_pool: true, entitlement_mode: "metered"} = summary} ->
        Map.merge(change, %{status: :switched, after: summary_fields(summary)})

      {:ok, summary} ->
        Map.merge(change, %{
          status: :error,
          reason: :post_cutover_verification_failed,
          after: summary_fields(summary)
        })

      {:error, reason} ->
        Map.merge(change, %{status: :error, reason: inspect({:post_cutover_verification, reason})})
    end
  end

  defp summary_fields(summary) do
    Map.take(summary, [
      :cft_shares_pool,
      :entitlement_mode,
      :pool_billing_account_id,
      :current_credits,
      :expiring_credits,
      :prepaid_credits
    ])
  end

  defp snapshot(org, at) do
    {legacy, other} =
      query!(
        """
        SELECT id, package_code FROM credit_grants
        WHERE billing_account_id = $1 AND #{@active_unlimited}
        ORDER BY id
        """,
        [org.billing_account_id, at]
      ).rows
      |> Enum.split_with(fn [_id, package] -> package == @legacy_package end)

    pool =
      case query!(
             """
             SELECT p.pool_billing_account_id, p.org_billing_account_id,
               COALESCE(SUM(g.remaining_credits) FILTER (WHERE g.expires_at IS NOT NULL), 0)::bigint,
               COALESCE(SUM(g.remaining_credits) FILTER (WHERE g.expires_at IS NULL), 0)::bigint
             FROM team_workspace_pools p
             LEFT JOIN credit_grants g ON g.billing_account_id = p.pool_billing_account_id
               AND g.status = 'active' AND g.remaining_credits > 0 AND g.valid_from <= $2
               AND (g.expires_at IS NULL OR g.expires_at > $2)
             WHERE p.org_id = $1
             GROUP BY p.pool_billing_account_id, p.org_billing_account_id
             """,
             [org.id, at]
           ).rows do
        [[pool_id, account_id, expiring, prepaid]] ->
          %{
            pool_billing_account_id: pool_id,
            org_billing_account_id: account_id,
            expiring_credits: expiring,
            prepaid_credits: prepaid
          }

        [] ->
          nil
      end

    %{
      entitlement_mode:
        if(legacy == [] and other == [], do: "metered", else: "unlimited_metered"),
      legacy_grant_ids: Enum.map(legacy, &hd/1),
      other_unlimited_grant_ids: Enum.map(other, &hd/1),
      pool: pool
    }
  end

  defp lock_account(account_id, surface, owner_type, owner_id) do
    case query!(
           """
           SELECT id FROM billing_accounts
           WHERE id = $1 AND surface = $2 AND status = 'active'
             AND product_owner_type = $3 AND product_owner_id = $4
           FOR NO KEY UPDATE
           """,
           [account_id, surface, owner_type, owner_id]
         ).rows do
      [[^account_id]] -> :ok
      [] -> {:error, {:inactive_or_missing_billing_account, account_id}}
    end
  end

  defp skipped(reason), do: %{status: :skipped, reason: reason}
  defp query!(sql, params), do: SQL.query!(BillingRepo, sql, params)
end
