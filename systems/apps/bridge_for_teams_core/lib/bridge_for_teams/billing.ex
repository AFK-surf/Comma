defmodule BridgeForTeams.Billing do
  @moduledoc """
  Thin Bridge billing surface over BillingCore/BillingCommerce facts.
  """

  alias BridgeForTeams.Orgs
  alias BridgeForTeams.Schema.Organization
  alias BillingCore.Entitlements.Policy
  alias BillingCore.TeamWorkspacePools

  @spec issue_manual_contract_grant(Ecto.UUID.t(), map()) :: {:ok, map()} | {:error, term()}
  def issue_manual_contract_grant(org_id, attrs) when is_map(attrs) do
    with {:ok, %Organization{} = org} <- Orgs.get_org(org_id) do
      attrs
      |> Map.merge(%{
        billing_account_id: org.billing_account_id,
        organization_id: org.id,
        source_type: "manual_contract",
        product_owner_type: "organization",
        product_owner_id: org.id
      })
      |> BillingCommerce.issue_bridge_org_grant()
    end
  end

  @spec issue_license_grant(Ecto.UUID.t(), map()) :: {:ok, map()} | {:error, term()}
  def issue_license_grant(org_id, attrs) when is_map(attrs) do
    with {:ok, %Organization{} = org} <- Orgs.get_org(org_id),
         {:ok, license} <- license_payload(attrs),
         {:ok, period} <- period(attrs) do
      grant_attrs =
        attrs
        |> Map.merge(%{
          billing_account_id: org.billing_account_id,
          organization_id: org.id,
          source_type: "license_period",
          source_id: license.id,
          source_event_id: license.event_id,
          idempotency_key: license_idempotency_key(license.id, period.valid_from),
          valid_from: period.valid_from,
          expires_at: period.expires_at,
          product_owner_type: "organization",
          product_owner_id: org.id,
          metadata: Map.merge(attrs[:metadata] || attrs["metadata"] || %{}, license.metadata)
        })

      BillingCommerce.issue_bridge_org_grant(grant_attrs)
    end
  end

  @spec org_billing_summary(Ecto.UUID.t(), keyword() | map()) :: {:ok, map()} | {:error, term()}
  def org_billing_summary(org_id, opts \\ []) do
    with {:ok, %Organization{} = org} <- Orgs.get_org(org_id) do
      at =
        cond do
          is_map(opts) -> Map.get(opts, :at) || Map.get(opts, "at")
          is_list(opts) -> Keyword.get(opts, :at)
          true -> nil
        end || SystemsClock.utc_now()

      rows = active_account_grants(org.billing_account_id, at)
      credits = Enum.sum_by(rows, fn [_, _, _, remaining | _] -> max(remaining, 0) end)
      mode = entitlement_mode(rows)

      if mode != "unlimited_metered" and TeamWorkspacePools.org_account?(org.billing_account_id) do
        case TeamWorkspacePools.find_shared_org_pool(
               BillingCore.Repo,
               Ecto.Adapters.SQL,
               org.billing_account_id
             ) do
          {:ok, %{pool_billing_account_id: pool_id}} ->
            pool_rows = active_account_grants(pool_id, at)

            pool_grants =
              pool_rows
              |> Enum.map(&grant_row/1)
              |> Enum.filter(&(&1.remaining_credits > 0))

            prepaid_credits =
              pool_grants
              |> Enum.filter(&is_nil(&1.expires_at))
              |> Enum.sum_by(& &1.remaining_credits)

            pool_credits = Enum.sum_by(pool_grants, & &1.remaining_credits)

            {:ok,
             %{
               billing_account_id: org.billing_account_id,
               pool_billing_account_id: pool_id,
               cft_shares_pool: true,
               current_credits: pool_credits,
               expiring_credits: pool_credits - prepaid_credits,
               prepaid_credits: prepaid_credits,
               entitlement_mode: "metered",
               active_grants: pool_grants
             }}

          :not_shared ->
            {:ok,
             %{
               billing_account_id: org.billing_account_id,
               current_credits: credits,
               entitlement_mode: mode,
               active_grants: Enum.map(rows, &grant_row/1)
             }}
        end
      else
        {:ok,
         %{
           billing_account_id: org.billing_account_id,
           current_credits: credits,
           entitlement_mode: mode,
           active_grants: Enum.map(rows, &grant_row/1)
         }}
      end
    end
  end

  @doc """
  Batch-loads billing summaries (`current_credits`, `entitlement_mode`,
  `billing_account_id`) for a list of `%Organization{}` structs in O(1) SQL
  queries (1-3 queries total regardless of org count), matching
  `org_billing_summary/2` semantics including shared Team Workspace pools.
  """
  @spec batch_org_billing_summaries([Organization.t()], keyword() | map()) ::
          {:ok, %{Ecto.UUID.t() => map()}} | {:error, :timeout}
  def batch_org_billing_summaries(orgs, opts \\ [])

  def batch_org_billing_summaries([], _opts), do: {:ok, %{}}

  def batch_org_billing_summaries(orgs, opts) when is_list(orgs) do
    at =
      cond do
        is_map(opts) -> Map.get(opts, :at) || Map.get(opts, "at")
        is_list(opts) -> Keyword.get(opts, :at)
        true -> nil
      end || SystemsClock.utc_now()

    deadline_ms =
      cond do
        is_map(opts) -> Map.get(opts, :deadline_ms) || Map.get(opts, "deadline_ms")
        is_list(opts) -> Keyword.get(opts, :deadline_ms)
        true -> nil
      end

    fallback_timeout =
      cond do
        is_map(opts) -> Map.get(opts, :timeout) || Map.get(opts, "timeout")
        is_list(opts) -> Keyword.get(opts, :timeout)
        true -> nil
      end

    account_ids =
      orgs
      |> Enum.map(& &1.billing_account_id)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    with {:ok, q1_opts} <- remaining_query_opts(deadline_ms, fallback_timeout),
         grants_by_account = batch_active_account_grants(account_ids, at, q1_opts),
         initial =
           Map.new(orgs, fn %Organization{} = org ->
             rows = Map.get(grants_by_account, org.billing_account_id, [])
             credits = Enum.sum_by(rows, fn [_, remaining, _] -> max(remaining, 0) end)
             mode = entitlement_mode(rows)
             {org.id, %{org: org, credits: credits, mode: mode}}
           end),
         pool_candidates =
           initial
           |> Map.values()
           |> Enum.filter(fn %{org: org, mode: mode} ->
             mode != "unlimited_metered" and
               TeamWorkspacePools.org_account?(org.billing_account_id)
           end),
         {:ok, shared_pools_by_account} <-
           batch_find_shared_org_pools_bounded(pool_candidates, deadline_ms, fallback_timeout),
         pool_ids = shared_pools_by_account |> Map.values() |> Enum.uniq(),
         {:ok, pool_grants_by_id} <-
           batch_active_account_grants_bounded(pool_ids, at, deadline_ms, fallback_timeout) do
      summaries =
        Map.new(initial, fn {org_id, %{org: org, credits: credits, mode: mode}} ->
          case Map.get(shared_pools_by_account, org.billing_account_id) do
            nil ->
              {org_id,
               %{
                 billing_account_id: org.billing_account_id,
                 current_credits: credits,
                 entitlement_mode: mode
               }}

            pool_id ->
              pool_rows = Map.get(pool_grants_by_id, pool_id, [])
              pool_credits = Enum.sum_by(pool_rows, fn [_, remaining, _] -> max(remaining, 0) end)

              {org_id,
               %{
                 billing_account_id: org.billing_account_id,
                 pool_billing_account_id: pool_id,
                 cft_shares_pool: true,
                 current_credits: pool_credits,
                 entitlement_mode: "metered"
               }}
          end
        end)

      {:ok, summaries}
    end
  end

  defp remaining_query_opts(deadline_ms, _fallback_timeout) when is_integer(deadline_ms) do
    remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)
    if remaining <= 0, do: {:error, :timeout}, else: {:ok, [timeout: remaining]}
  end

  defp remaining_query_opts(_deadline_ms, timeout) when is_integer(timeout),
    do: {:ok, [timeout: max(timeout, 1)]}

  defp remaining_query_opts(_deadline_ms, _fallback_timeout), do: {:ok, []}

  defp batch_active_account_grants_bounded([], _at, _deadline_ms, _fallback_timeout),
    do: {:ok, %{}}

  defp batch_active_account_grants_bounded(account_ids, at, deadline_ms, fallback_timeout) do
    with {:ok, opts} <- remaining_query_opts(deadline_ms, fallback_timeout) do
      {:ok, batch_active_account_grants(account_ids, at, opts)}
    end
  end

  defp batch_find_shared_org_pools_bounded([], _deadline_ms, _fallback_timeout), do: {:ok, %{}}

  defp batch_find_shared_org_pools_bounded(candidates, deadline_ms, fallback_timeout) do
    with {:ok, opts} <- remaining_query_opts(deadline_ms, fallback_timeout) do
      {:ok, batch_find_shared_org_pools(candidates, opts)}
    end
  end

  defp batch_active_account_grants([], _at, _query_opts), do: %{}

  defp batch_active_account_grants(billing_account_ids, at, query_opts) do
    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        SELECT billing_account_id, remaining_credits, policy_snapshot
        FROM credit_grants
        WHERE billing_account_id = ANY($1::text[])
          AND status = 'active'
          AND valid_from <= $2
          AND (expires_at IS NULL OR expires_at > $2)
        """,
        [billing_account_ids, at],
        query_opts
      )

    Enum.group_by(rows, fn [account_id, _, _] -> account_id end)
  end

  defp batch_find_shared_org_pools(candidates, query_opts) do
    {teams_pairs, legacy_accounts} =
      Enum.reduce(candidates, {[], []}, fn %{org: org}, {teams, legacy} ->
        case TeamWorkspacePools.org_id_from_teams_account(org.billing_account_id) do
          {:ok, org_id} ->
            {[{org.billing_account_id, org_id} | teams], legacy}

          :error ->
            if is_binary(org.billing_account_id) and
                 String.starts_with?(org.billing_account_id, "bridge-ba-") do
              {teams, [org.billing_account_id | legacy]}
            else
              {teams, legacy}
            end
        end
      end)

    teams_accounts = teams_pairs |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    legacy_accounts = Enum.uniq(legacy_accounts)
    all_accounts = Enum.uniq(teams_accounts ++ legacy_accounts)

    if all_accounts == [] do
      %{}
    else
      %{rows: rows} =
        Ecto.Adapters.SQL.query!(
          BillingCore.Repo,
          """
          SELECT a.id, p.pool_billing_account_id
          FROM billing_accounts a
          JOIN team_workspace_pools p
            ON (
              (a.id = ANY($1::text[]) AND p.org_id = SUBSTRING(a.id FROM 10))
              OR
              (a.id = ANY($2::text[]) AND p.org_billing_account_id = a.id)
            )
          WHERE a.id = ANY($3::text[])
            AND a.surface = 'bridge'
          """,
          [teams_accounts, legacy_accounts, all_accounts],
          query_opts
        )

      Map.new(rows, fn [account_id, pool_id] -> {account_id, pool_id} end)
    end
  end

  defp active_account_grants(billing_account_id, at) do
    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        SELECT id, package_code, package_version, remaining_credits, valid_from,
          expires_at, source_type, source_id, policy_snapshot
        FROM credit_grants
        WHERE billing_account_id = $1
          AND status = 'active'
          AND valid_from <= $2
          AND (expires_at IS NULL OR expires_at > $2)
        ORDER BY expires_at NULLS LAST, priority, valid_from, id
        """,
        [billing_account_id, at]
      )

    rows
  end

  defp entitlement_mode(rows) do
    rows
    |> Enum.map(fn row -> row |> List.last() |> decode_json() end)
    |> Policy.active_usage_mode()
    |> Atom.to_string()
  end

  defp license_payload(attrs) do
    license_id = required(attrs, :license_id)

    {:ok,
     %{
       id: license_id,
       event_id:
         attrs[:license_event_id] || attrs["license_event_id"] ||
           attrs[:source_event_id] || attrs["source_event_id"] || license_id,
       metadata: %{
         "license_id" => license_id,
         "license_issuer" => attrs[:license_issuer] || attrs["license_issuer"]
       }
     }}
  rescue
    KeyError -> {:error, :license_id_required}
  end

  defp period(attrs) do
    valid_from = required(attrs, :valid_from)
    expires_at = required(attrs, :expires_at)

    if match?(%DateTime{}, valid_from) and match?(%DateTime{}, expires_at) and
         DateTime.compare(valid_from, expires_at) == :lt do
      {:ok, %{valid_from: valid_from, expires_at: expires_at}}
    else
      {:error, :explicit_valid_from_and_expires_at_required}
    end
  rescue
    KeyError -> {:error, :explicit_valid_from_and_expires_at_required}
  end

  defp license_idempotency_key(license_id, %DateTime{} = valid_from),
    do: "license:#{license_id}:#{DateTime.to_iso8601(valid_from)}"

  defp grant_row([
         id,
         package_code,
         package_version,
         remaining,
         valid_from,
         expires_at,
         source_type,
         source_id,
         policy_snapshot
       ]) do
    policy_snapshot = decode_json(policy_snapshot)

    %{
      id: id,
      package_code: package_code,
      package_version: package_version,
      remaining_credits: remaining,
      valid_from: valid_from,
      expires_at: expires_at,
      source_type: source_type,
      source_id: source_id,
      entitlement_mode: Policy.usage_mode(policy_snapshot) |> Atom.to_string()
    }
  end

  defp decode_json(value) when is_binary(value), do: Jason.decode!(value)
  defp decode_json(value), do: value || %{}

  defp required(attrs, key) do
    value = attrs[key] || attrs[to_string(key)]

    if is_nil(value), do: raise(KeyError, key: key, term: attrs), else: value
  end
end
