defmodule BillingCore.RepoCharges do
  @moduledoc """
  Repo-backed charge engine for production billing.

  Global acyclic lock order invariant:
  - Standard accounts: `pg_advisory_xact_lock(account_id, source_key)` ->
    `billing_accounts[account_id] FOR NO KEY UPDATE` ->
    `meter_rounding_remainders[account_id] FOR UPDATE` ->
    `credit_grants[account_id]` ordered by `(expires_at ASC NULLS LAST, priority ASC, id ASC)`.
  - Team workspace accounts (`ba_team_ws_*`):
    1. Read-only lookup of `team_workspace_member_caps` (fail-closed if missing).
    2. `pg_advisory_xact_lock(member_id, source_key)` + idempotent `credit_ledger` fast return.
    3. `billing_accounts[pool_id] FOR NO KEY UPDATE`.
    4. `team_workspace_member_caps[member_id] FOR UPDATE`.
    5. Lookup `team_workspace_pool_windows` at `event.metered_at` and lock/upsert
       `team_workspace_member_usage_windows(org_id, bft_user_id, window_id)`
       or read the member's UTC calendar-month ledger usage.
    6. `meter_rounding_remainders[member_id] FOR UPDATE`.
    7. `credit_grants[pool_id]` ordered by `(expires_at ASC NULLS LAST, priority ASC, id ASC)`.
  - Shared-pool CFT org accounts (`ba_teams_<org>` / `bridge-ba-*` without active
    `unlimited_metered` entitlement):
    1. `pg_advisory_xact_lock(account_id, source_key)` + idempotent `credit_ledger` fast return.
    2. `billing_accounts[account_id] FOR NO KEY UPDATE`.
    3. `billing_accounts[pool_id] FOR NO KEY UPDATE`.
    4. Lookup `team_workspace_pool_windows` at `event.metered_at`.
    5. `meter_rounding_remainders[account_id] FOR UPDATE`.
    6. `credit_grants[pool_id]` ordered by `(expires_at ASC NULLS LAST, priority ASC, id ASC)`.
  - Pool issuance / refund / dispute: `ba_teams_<org>` (`FOR NO KEY UPDATE`) ->
    `billing_subscriptions` -> `billing_subscription_cycles` ->
    `ba_team_pool_<org>` (`FOR NO KEY UPDATE`) -> ordered `credit_grants[pool_id]`.
  - Cap upsert: `billing_accounts[pool_id] FOR NO KEY UPDATE` ->
    `team_workspace_binding_watermarks` -> `team_workspace_member_caps`.
  - Cap update / suspend: locks only `team_workspace_binding_watermarks` /
    `team_workspace_member_caps` (never locks `billing_accounts`).
  - Zero external calls inside transactions. Idempotency is enforced by the
    database unique key on `(billing_account_id, source_key)`.
  """

  require Logger

  alias BillingCore.{Pricing, TeamWorkspacePools, Time}
  alias BillingCore.Entitlements.Policy
  alias BillingCore.Metering.PricingBackfill

  @credits_per_usd 1_000_000
  @meter_fact_statuses ["pending", "expired_unpriced"]

  def charge_meter_event(attrs) when is_map(attrs) do
    repo = attrs[:repo] || SystemsRuntime.fetch_env!(:billing_core, :repo)
    sql = attrs[:sql_runner] || Ecto.Adapters.SQL
    validate_required!(attrs, [:billing_account_id, :source_key])

    result =
      repo
      |> transaction(fn ->
        charge_in_transaction(repo, sql, attrs)
      end)
      |> unwrap_transaction()

    # Emit analytics sink strictly AFTER the DB transaction commits (§1.3).
    case result do
      {:settled, %{status: "waived_pre_pricing"} = charge, _settled_event} ->
        {:ok, charge}

      {:settled, charge, settled_event} ->
        dispatch_org_billing_alert(repo, charge, settled_event)
        notify_auto_topup(repo, charge)
        emit_charge_event({:ok, Map.delete(charge, :billing_alert_org_id)}, settled_event)

      {:pending_ingest, pending, settled_event} ->
        Logger.warning(
          "billing meter event missing pricing" <>
            " provider=#{inspect(to_string(settled_event[:provider] || "unknown"))}" <>
            " sku=#{inspect(to_string(settled_event[:sku] || "unknown"))}" <>
            " resource_kind=#{inspect(to_string(settled_event[:resource_kind] || "unknown"))}"
        )

        BillingTelemetry.emit_missing_pricing(settled_event[:surface] || "system", :ingest)
        {:pending, pending}

      other ->
        other
    end
  end

  defp notify_auto_topup(
         repo,
         %{billing_alert_org_id: org_id, charged_credits: charged, id: ledger_id}
       )
       when charged > 0 do
    with callback when is_atom(callback) and not is_nil(callback) <-
           SystemsRuntime.get_env(:billing_core, :org_auto_topup_callback),
         false <- function_exported?(repo, :in_transaction?, 0) and repo.in_transaction?() do
      case callback.notify(org_id, ledger_id) do
        {:error, _} -> Logger.warning("Organization auto top-up could not start")
        _ -> :ok
      end
    end
  rescue
    _ -> Logger.warning("Organization auto top-up could not start")
  catch
    _, _ -> Logger.warning("Organization auto top-up could not start")
  end

  defp notify_auto_topup(_repo, _charge), do: :ok

  defp charge_in_transaction(repo, sql, attrs) do
    if TeamWorkspacePools.team_workspace_account?(attrs.billing_account_id) do
      charge_team_workspace_in_transaction(repo, sql, attrs)
    else
      lock_idempotency_key(repo, sql, attrs)

      case existing_charge(repo, sql, attrs) do
        {:settled, charge} ->
          {:ok, Map.put(charge, :idempotent, true)}

        {event, pending_id, existed?} ->
          ensure_account(repo, sql, event)
          price_and_settle(repo, sql, event, pending_id, nil, existed?)
      end
    end
  end

  defp ensure_account(repo, sql, event) do
    # The sweep ensures each account once before it replays its charges.
    unless event[:ensure_account] == false do
      :ok = BillingCore.Accounts.ensure_account(Map.merge(event, %{repo: repo, sql_runner: sql}))
    end
  end

  defp price_and_settle(repo, sql, event, pending_id, initial_cap, existed?) do
    case resolve_pricing(repo, sql, event) do
      {:ok, components, calculated} ->
        result =
          if initial_cap do
            commit_team_workspace_charge(repo, sql, event, initial_cap, components, calculated)
          else
            commit_charge(repo, sql, event, components, calculated)
          end

        case result do
          {:ok, charge} ->
            if pending_id do
              sql.query!(repo, "DELETE FROM pending_meter_charges WHERE id = $1", [pending_id])
            end

            {:settled, charge, event}

          other ->
            other
        end

      :missing_pricing ->
        pending = insert_pending(repo, sql, Map.delete(event, :pending_reason))

        if existed?,
          do: {:pending, pending},
          else: {:pending_ingest, pending, event}

      :before_pricing ->
        {:settled, waive(repo, sql, event), event}
    end
  end

  # Usage before its SKU's charging start (`BillingCore.Pricing.billable/5`):
  # no credits and no ledger entry. Its pending charge is kept as
  # `waived_pre_pricing`, which the sweep does not replay and which
  # `existing_charge/3` answers for a retry of the same source key.
  defp waive(repo, sql, event) do
    sql.query!(
      repo,
      """
      INSERT INTO pending_meter_charges (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        meter_snapshot, status, metered_at, expires_at, inserted_at
      ) VALUES ($1, $2, $3, $4, $5, $6, $7::text::jsonb, 'waived_pre_pricing', $8, $9, now())
      ON CONFLICT (billing_account_id, source_key)
      DO UPDATE SET status = 'waived_pre_pricing'
      """,
      [
        id("pending"),
        event.billing_account_id,
        event.source_key,
        to_string(event.resource_kind),
        event.provider,
        event.sku,
        Jason.encode!(PricingBackfill.meter_snapshot(event)),
        event.metered_at,
        Time.add_one_month(event.metered_at)
      ]
    )

    event
    |> Map.take([:billing_account_id, :source_key, :provider, :sku, :quantity, :metered_at])
    |> Map.merge(%{
      status: "waived_pre_pricing",
      calculated_credits: 0,
      charged_credits: 0,
      idempotent: false
    })
  end

  defp charge_team_workspace_in_transaction(repo, sql, event) do
    # Step 1: Read-only lookup of team_workspace_member_caps (fail-closed if missing).
    case read_team_member_cap(repo, sql, event.billing_account_id) do
      nil ->
        repo.rollback(:team_workspace_member_cap_missing)

      initial_cap ->
        # Step 2: Advisory idempotency lock + existing ledger fast return.
        lock_idempotency_key(repo, sql, event)

        case existing_charge(repo, sql, event) do
          {:settled, charge} ->
            {:ok, Map.put(charge, :idempotent, true)}

          {event, pending_id, existed?} ->
            price_and_settle(repo, sql, event, pending_id, initial_cap, existed?)
        end
    end
  end

  defp commit_team_workspace_charge(repo, sql, event, initial_cap, components, calculated) do
    # Step 3: Lock pool billing_accounts row (FOR NO KEY UPDATE avoids AB-BA
    # deadlocks against Postgres FK FOR KEY SHARE locks).
    lock_account(repo, sql, initial_cap.pool_billing_account_id)

    # Step 4: Lock member cap row and verify pool binding did not change.
    cap = lock_team_member_cap!(repo, sql, event.billing_account_id)

    if cap.pool_billing_account_id != initial_cap.pool_billing_account_id do
      repo.rollback(:team_workspace_pool_changed)
    end

    if BillingCore.FeeControl.settlement(event) == "record" do
      pool_balance =
        TeamWorkspacePools.pool_balance_at(
          repo,
          sql,
          cap.pool_billing_account_id,
          SystemsClock.utc_now()
        )

      commit_team_record_charge(repo, sql, event, cap, components, calculated, pool_balance)
    else
      if cap.status == "suspended" and not pre_suspension_authorized?(event, cap) do
        repo.rollback(:team_workspace_member_suspended)
      end

      # Step 5: Lookup pool window by event.metered_at (no grant status/balance filter).
      window = find_pool_window(repo, sql, cap.org_id, event.metered_at)

      if window && has_pending_planned_allocation?(repo, sql, window.id, event.metered_at) do
        {:pending,
         insert_pending(
           repo,
           sql,
           Map.put(event, :pending_reason, "pool_window_grant_pending"),
           ttl_days: 365
         )}
      else
        member_used_before =
          if window do
            lock_or_init_member_usage_window(repo, sql, cap, window)
          else
            [[_bft_user_id, used, _debited]] =
              sql.query!(
                repo,
                TeamWorkspacePools.calendar_month_usage_sql("$1", "$3", "caps.bft_user_id = $2"),
                [cap.org_id, cap.bft_user_id, event.metered_at]
              ).rows

            to_int(used)
          end

        # Step 6: Lock member rounding remainder.
        remainder = lock_remainder(repo, sql, event)
        total = calculated + remainder
        charged_credits = floor(total)
        next_remainder = total - charged_credits

        # The member cap gates admission only. A completed call can cost more
        # than its estimate; the pool pays the whole charge, with or without a
        # seat window. Only a pool shortfall becomes grace.
        debit_limit = charged_credits

        # Step 7: Lock active pool grants at event.metered_at in deterministic order.
        grants =
          lock_active_grants_for_account(
            repo,
            sql,
            cap.pool_billing_account_id,
            event.metered_at,
            event.resource_kind,
            debit_limit
          )

        {pool_debit, grant_debits, grant_updates} = consume_grants(grants, debit_limit)
        grace_credits = charged_credits - pool_debit
        status = if grace_credits == 0, do: "charged", else: "grace"
        member_used_after = member_used_before + charged_credits
        ledger_id = id("ledger")

        Enum.each(grant_updates, fn {grant_id, remaining} ->
          sql.query!(
            repo,
            "UPDATE credit_grants SET remaining_credits = $2, updated_at = now() WHERE id = $1",
            [grant_id, remaining]
          )
        end)

        if window do
          sql.query!(
            repo,
            """
            UPDATE team_workspace_member_usage_windows
            SET member_billing_account_id = $4,
                used_credits = used_credits + $5,
                pool_debited_credits = pool_debited_credits + $6,
                updated_at = now()
            WHERE org_id = $1 AND bft_user_id = $2 AND window_id = $3
            """,
            [
              cap.org_id,
              cap.bft_user_id,
              window.id,
              event.billing_account_id,
              charged_credits,
              pool_debit
            ]
          )
        end

        # Late-bill balance projection rule: recompute credit_balances[pool_id]
        # at commit time `now` across currently active grants so a late Month-1
        # bill never overwrites Month-2's live balance.
        pool_balance_now =
          TeamWorkspacePools.recompute_pool_balance!(
            repo,
            cap.pool_billing_account_id,
            SystemsClock.utc_now(),
            sql
          )

        sql.query!(
          repo,
          """
          INSERT INTO meter_rounding_remainders (
            billing_account_id, resource_kind, provider, sku, remainder_credits, updated_at
          ) VALUES ($1, $2, $3, $4, $5, now())
          ON CONFLICT (billing_account_id, resource_kind, provider, sku)
          DO UPDATE SET remainder_credits = EXCLUDED.remainder_credits, updated_at = now()
          """,
          [
            event.billing_account_id,
            event.resource_kind,
            event.provider,
            event.sku,
            next_remainder
          ]
        )

        balance_snapshot = %{
          available_credits: pool_balance_now,
          entitlement_mode: :metered,
          pool_billing_account_id: cap.pool_billing_account_id,
          pool_window_id: window && window.id,
          pool_debit: pool_debit,
          member_used_after: member_used_after,
          member_cap_credits: cap.cap_credits
        }

        sql.query!(
          repo,
          """
          INSERT INTO credit_ledger (
            id, billing_account_id, source_key, resource_kind, provider, sku,
            pricing_components, credits_per_usd, calculated_credits, charged_credits,
            grace_credits, balance_after, grant_debits, balance_after_snapshot, status, inserted_at,
            org_id, group_id, bft_user_id
          ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19)
          ON CONFLICT (billing_account_id, source_key) DO NOTHING
          """,
          [
            ledger_id,
            event.billing_account_id,
            event.source_key,
            event.resource_kind,
            event.provider,
            event.sku,
            Jason.encode!(components),
            @credits_per_usd,
            floor(calculated),
            charged_credits,
            grace_credits,
            pool_balance_now,
            Jason.encode!(grant_debits),
            Jason.encode!(balance_snapshot),
            status,
            event.metered_at,
            cap.org_id,
            event[:group_id],
            cap.bft_user_id
          ]
        )

        {:ok,
         %{
           id: ledger_id,
           billing_account_id: event.billing_account_id,
           source_key: event.source_key,
           charged_credits: charged_credits,
           calculated_credits: floor(calculated),
           grace_credits: grace_credits,
           pool_debit: pool_debit,
           billing_alert_org_id: cap.org_id,
           pool_window_id: window && window.id,
           member_used_after: member_used_after,
           balance_after: pool_balance_now,
           balance_after_snapshot: balance_snapshot,
           grant_debits: grant_debits,
           entitlement_mode: :metered,
           status: status,
           pricing_components: components,
           credits_per_usd: @credits_per_usd,
           idempotent: false
         }}
      end
    end
  end

  defp commit_team_record_charge(repo, sql, event, cap, components, calculated, pool_balance) do
    ledger_id = id("ledger")

    # Record-only settlement writes only the ledger row and never copies the
    # shared pool balance into credit_balances[member_id].
    sql.query!(
      repo,
      """
      INSERT INTO credit_ledger (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        pricing_components, credits_per_usd, calculated_credits, charged_credits,
        grace_credits, balance_after, grant_debits, balance_after_snapshot, status, inserted_at,
        org_id, group_id, bft_user_id
      ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, 0, 0, $10, '[]'::jsonb, $11, 'unlimited_metered', $12, $13, $14, $15)
      ON CONFLICT (billing_account_id, source_key) DO NOTHING
      """,
      [
        ledger_id,
        event.billing_account_id,
        event.source_key,
        event.resource_kind,
        event.provider,
        event.sku,
        Jason.encode!(components),
        @credits_per_usd,
        floor(calculated),
        pool_balance,
        Jason.encode!(%{available_credits: pool_balance, entitlement_mode: :unlimited_metered}),
        event.metered_at,
        cap.org_id,
        event[:group_id],
        cap.bft_user_id
      ]
    )

    {:ok,
     %{
       id: ledger_id,
       billing_account_id: event.billing_account_id,
       source_key: event.source_key,
       charged_credits: 0,
       calculated_credits: floor(calculated),
       grace_credits: 0,
       balance_after: pool_balance,
       balance_after_snapshot: %{
         available_credits: pool_balance,
         entitlement_mode: :unlimited_metered
       },
       grant_debits: [],
       entitlement_mode: :unlimited_metered,
       status: "unlimited_metered",
       pricing_components: components,
       credits_per_usd: @credits_per_usd,
       idempotent: false
     }}
  end

  defp read_team_member_cap(repo, sql, member_id) do
    case sql.query!(
           repo,
           """
           SELECT member_billing_account_id, pool_billing_account_id, org_id, bft_user_id,
                  binding_id, binding_version, cap_credits, status, suspended_at, version_history
           FROM team_workspace_member_caps
           WHERE member_billing_account_id = $1
           LIMIT 1
           """,
           [member_id]
         ).rows do
      [[mid, pool_id, org_id, bft_uid, bid, bver, cap, status, suspended_at, vhist]] ->
        %{
          member_billing_account_id: mid,
          pool_billing_account_id: pool_id,
          org_id: org_id,
          bft_user_id: bft_uid,
          binding_id: bid,
          binding_version: to_int(bver),
          cap_credits: to_int(cap),
          status: status,
          suspended_at: suspended_at,
          version_history: normalize_version_history(vhist)
        }

      [] ->
        nil
    end
  end

  defp lock_team_member_cap!(repo, sql, member_id) do
    case sql.query!(
           repo,
           """
           SELECT member_billing_account_id, pool_billing_account_id, org_id, bft_user_id,
                  binding_id, binding_version, cap_credits, status, suspended_at, version_history
           FROM team_workspace_member_caps
           WHERE member_billing_account_id = $1
           FOR UPDATE
           """,
           [member_id]
         ).rows do
      [[mid, pool_id, org_id, bft_uid, bid, bver, cap, status, suspended_at, vhist]] ->
        %{
          member_billing_account_id: mid,
          pool_billing_account_id: pool_id,
          org_id: org_id,
          bft_user_id: bft_uid,
          binding_id: bid,
          binding_version: to_int(bver),
          cap_credits: to_int(cap),
          status: status,
          suspended_at: suspended_at,
          version_history: normalize_version_history(vhist)
        }

      [] ->
        repo.rollback(:team_workspace_member_cap_missing)
    end
  end

  defp pre_suspension_authorized?(event, %{version_history: history})
       when is_list(history) and history != [] do
    auth_at = parse_optional_datetime(event[:authorized_at] || event["authorized_at"])
    auth_ver = parse_optional_int(event[:binding_version] || event["binding_version"])

    with %DateTime{} <- auth_at,
         ver when is_integer(ver) and ver > 0 <- auth_ver,
         %{} = entry <- Enum.find(history, &(Map.get(&1, "version") == ver)),
         %DateTime{} = prov_at <- parse_optional_datetime(Map.get(entry, "provisioned_at")) do
      susp_at = parse_optional_datetime(Map.get(entry, "suspended_at"))

      DateTime.compare(auth_at, prov_at) != :lt and
        (is_nil(susp_at) or DateTime.compare(auth_at, susp_at) != :gt)
    else
      _ -> false
    end
  end

  defp pre_suspension_authorized?(_event, _cap), do: false

  defp normalize_version_history(list) when is_list(list), do: list

  defp normalize_version_history(raw) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, list} when is_list(list) -> list
      _ -> []
    end
  end

  defp normalize_version_history(_), do: []

  defp find_pool_window(repo, sql, org_id, metered_at) do
    case sql.query!(
           repo,
           """
           SELECT id, period_start, period_end
           FROM team_workspace_pool_windows
           WHERE org_id = $1
             AND period_start <= $2
             AND period_end > $2
           ORDER BY period_start DESC
           LIMIT 1
           """,
           [org_id, metered_at]
         ).rows do
      [[id, p_start, p_end]] -> %{id: id, period_start: p_start, period_end: p_end}
      [] -> nil
    end
  end

  @doc """
  Whether organization `org_id`'s pool window at `at` has a planned
  allocation due by then and not yet granted: a charge at `at` waits for it
  (`pool_window_grant_pending`), and the fee control does not decide an
  empty pool then (`BillingCore.FeeControl`).
  """
  def pool_window_grant_pending?(repo, sql, org_id, at) do
    case find_pool_window(repo, sql, org_id, at) do
      %{id: window_id} -> has_pending_planned_allocation?(repo, sql, window_id, at)
      nil -> false
    end
  end

  defp has_pending_planned_allocation?(repo, sql, window_id, metered_at) do
    sql.query!(
      repo,
      """
      SELECT 1
      FROM team_workspace_pool_allocations a
      JOIN team_workspace_pool_windows w ON w.id = a.window_id
      LEFT JOIN billing_subscription_cycles c ON c.id = a.cycle_id
      WHERE a.window_id = $1
        AND a.status = 'planned'
        AND GREATEST(
          w.period_start,
          COALESCE(c.period_start, w.period_start),
          COALESCE(
            NULLIF(c.source_metadata->'payment_sources'->a.invoice_id->>'coverage_start', '')::timestamptz,
            NULLIF(c.source_metadata->'payment_sources'->a.invoice_id->>'effective_at', '')::timestamptz,
            w.period_start
          )
        ) <= $2
      LIMIT 1
      """,
      [window_id, metered_at]
    ).rows != []
  end

  defp lock_or_init_member_usage_window(repo, sql, cap, window) do
    sql.query!(
      repo,
      """
      INSERT INTO team_workspace_member_usage_windows (
        org_id, bft_user_id, window_id, member_billing_account_id,
        period_start, period_end, used_credits, pool_debited_credits, updated_at
      ) VALUES ($1, $2, $3, $4, $5, $6, 0, 0, now())
      ON CONFLICT (org_id, bft_user_id, window_id) DO NOTHING
      """,
      [
        cap.org_id,
        cap.bft_user_id,
        window.id,
        cap.member_billing_account_id,
        window.period_start,
        window.period_end
      ]
    )

    [[used]] =
      sql.query!(
        repo,
        """
        SELECT used_credits
        FROM team_workspace_member_usage_windows
        WHERE org_id = $1 AND bft_user_id = $2 AND window_id = $3
        FOR UPDATE
        """,
        [cap.org_id, cap.bft_user_id, window.id]
      ).rows

    to_int(used)
  end

  defp lock_active_grants_for_account(repo, sql, account_id, at, resource_kind, required_credits) do
    do_lock_active_grants(
      repo,
      sql,
      %{billing_account_id: account_id, metered_at: at, resource_kind: resource_kind},
      required_credits,
      nil,
      []
    )
  end

  defp parse_optional_datetime(%DateTime{} = dt), do: dt

  defp parse_optional_datetime(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_optional_datetime(_), do: nil

  defp parse_optional_int(val) when is_integer(val), do: val

  defp parse_optional_int(val) when is_binary(val) do
    case Integer.parse(val) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp parse_optional_int(_), do: nil

  defp lock_idempotency_key(repo, sql, event) do
    sql.query!(
      repo,
      "SELECT pg_advisory_xact_lock(hashtext($1), hashtext($2))",
      [event.billing_account_id, event.source_key]
    )

    :ok
  end

  # Read the ledger, waiver, or pending facts under the source-key lock.
  defp existing_charge(repo, sql, event) do
    result =
      sql.query!(
        repo,
        """
        SELECT id, charged_credits, balance_after, status,
               NULL AS resource_kind, NULL AS provider, NULL AS sku,
               NULL::jsonb AS meter_snapshot, NULL::timestamptz AS metered_at
        FROM credit_ledger
        WHERE billing_account_id = $1 AND source_key = $2
        UNION ALL
        SELECT id, 0, NULL, status, resource_kind, provider, sku, meter_snapshot, metered_at
        FROM pending_meter_charges
        WHERE billing_account_id = $1 AND source_key = $2
          AND status IN ('pending', 'expired_unpriced', 'waived_pre_pricing')
        """,
        [event.billing_account_id, event.source_key]
      )

    # A sweep can leave a pending row until after the ledger commits.
    rows =
      Enum.sort_by(result.rows, fn [_, _, _, status | _] -> status in @meter_fact_statuses end)

    case rows do
      [[id, charged_credits, balance_after, status | _] | _]
      when status not in @meter_fact_statuses ->
        {:settled,
         %{
           id: id,
           charged_credits: charged_credits,
           balance_after: balance_after,
           status: status
         }}

      [[id, _, _, status, resource_kind, provider, sku, snapshot, metered_at]] ->
        pending = %{
          billing_account_id: event.billing_account_id,
          source_key: event.source_key,
          resource_kind: resource_kind,
          provider: provider,
          sku: sku,
          meter_snapshot: snapshot,
          metered_at: metered_at
        }

        cond do
          not Pricing.fenced?(pending) ->
            {normalize_event!(event), nil, true}

          status == "expired_unpriced" ->
            {:settled, %{id: id, charged_credits: 0, balance_after: nil, status: status}}

          true ->
            {pending |> PricingBackfill.pending_event(event) |> normalize_event!(), id, true}
        end

      [] ->
        {normalize_event!(event), nil, false}
    end
  end

  defp commit_charge(repo, sql, event, components, calculated) do
    lock_account(repo, sql, event.billing_account_id)
    raw_entitlement = active_entitlement(repo, sql, event)

    entitlement = %{
      raw_entitlement
      | mode:
          BillingCore.FeeControl.settle(
            raw_entitlement.mode,
            BillingCore.FeeControl.settlement(event)
          )
    }

    cond do
      entitlement.mode == :unlimited_metered ->
        commit_unlimited_charge(repo, sql, event, components, calculated, entitlement)

      raw_entitlement.mode != :unlimited_metered and
          TeamWorkspacePools.org_account?(event.billing_account_id) ->
        case TeamWorkspacePools.find_shared_org_pool(repo, sql, event.billing_account_id) do
          {:ok, pool} ->
            commit_shared_org_pool_charge(repo, sql, event, pool, components, calculated)

          :not_shared ->
            commit_metered_charge(repo, sql, event, components, calculated, entitlement)
        end

      true ->
        commit_metered_charge(repo, sql, event, components, calculated, entitlement)
    end
  end

  defp commit_shared_org_pool_charge(repo, sql, event, pool, components, calculated) do
    # Step 3 (after locking ba_teams_<org>): lock pool billing_accounts row.
    lock_account(repo, sql, pool.pool_billing_account_id)

    window = find_pool_window(repo, sql, pool.org_id, event.metered_at)

    if window && has_pending_planned_allocation?(repo, sql, window.id, event.metered_at) do
      {:pending,
       insert_pending(
         repo,
         sql,
         Map.put(event, :pending_reason, "pool_window_grant_pending"),
         ttl_days: 365
       )}
    else
      remainder = lock_remainder(repo, sql, event)
      total = calculated + remainder
      charged_credits = floor(total)
      next_remainder = total - charged_credits

      grants =
        lock_active_grants_for_account(
          repo,
          sql,
          pool.pool_billing_account_id,
          event.metered_at,
          event.resource_kind,
          charged_credits
        )

      {pool_debit, grant_debits, grant_updates} = consume_grants(grants, charged_credits)
      grace_credits = charged_credits - pool_debit
      status = if grace_credits == 0, do: "charged", else: "grace"
      ledger_id = id("ledger")

      Enum.each(grant_updates, fn {grant_id, remaining} ->
        sql.query!(
          repo,
          "UPDATE credit_grants SET remaining_credits = $2, updated_at = now() WHERE id = $1",
          [grant_id, remaining]
        )
      end)

      pool_balance_now =
        TeamWorkspacePools.recompute_pool_balance!(
          repo,
          pool.pool_billing_account_id,
          SystemsClock.utc_now(),
          sql
        )

      sql.query!(
        repo,
        """
        INSERT INTO meter_rounding_remainders (
          billing_account_id, resource_kind, provider, sku, remainder_credits, updated_at
        ) VALUES ($1, $2, $3, $4, $5, now())
        ON CONFLICT (billing_account_id, resource_kind, provider, sku)
        DO UPDATE SET remainder_credits = EXCLUDED.remainder_credits, updated_at = now()
        """,
        [
          event.billing_account_id,
          event.resource_kind,
          event.provider,
          event.sku,
          next_remainder
        ]
      )

      balance_snapshot = %{
        available_credits: pool_balance_now,
        entitlement_mode: :metered,
        pool_billing_account_id: pool.pool_billing_account_id,
        pool_window_id: window && window.id,
        pool_debit: pool_debit
      }

      sql.query!(
        repo,
        """
        INSERT INTO credit_ledger (
          id, billing_account_id, source_key, resource_kind, provider, sku,
          pricing_components, credits_per_usd, calculated_credits, charged_credits,
          grace_credits, balance_after, grant_debits, balance_after_snapshot, status, inserted_at,
          org_id, group_id, bft_user_id
        ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19)
        ON CONFLICT (billing_account_id, source_key) DO NOTHING
        """,
        [
          ledger_id,
          event.billing_account_id,
          event.source_key,
          event.resource_kind,
          event.provider,
          event.sku,
          Jason.encode!(components),
          @credits_per_usd,
          floor(calculated),
          charged_credits,
          grace_credits,
          pool_balance_now,
          Jason.encode!(grant_debits),
          Jason.encode!(balance_snapshot),
          status,
          event.metered_at,
          pool.org_id,
          org_group_id(event),
          event[:bft_user_id]
        ]
      )

      {:ok,
       %{
         id: ledger_id,
         billing_account_id: event.billing_account_id,
         source_key: event.source_key,
         charged_credits: charged_credits,
         calculated_credits: floor(calculated),
         grace_credits: grace_credits,
         pool_debit: pool_debit,
         billing_alert_org_id: pool.org_id,
         pool_window_id: window && window.id,
         balance_after: pool_balance_now,
         balance_after_snapshot: balance_snapshot,
         grant_debits: grant_debits,
         entitlement_mode: :metered,
         status: status,
         pricing_components: components,
         credits_per_usd: @credits_per_usd,
         idempotent: false
       }}
    end
  end

  defp commit_metered_charge(repo, sql, event, components, calculated, entitlement) do
    remainder = lock_remainder(repo, sql, event)
    total = calculated + remainder
    charged_credits = floor(total)
    next_remainder = total - charged_credits
    grants = lock_active_grants(repo, sql, event, charged_credits)

    {grant_credits, grant_debits, grant_updates} = consume_grants(grants, charged_credits)
    balance_after = available_credits(grants, grant_updates)
    grace_credits = charged_credits - grant_credits
    status = if grace_credits == 0, do: "charged", else: "grace"
    ledger_id = id("ledger")
    org_id = ledger_org_id(repo, sql, event)

    Enum.each(grant_updates, fn {grant_id, remaining} ->
      sql.query!(
        repo,
        "UPDATE credit_grants SET remaining_credits = $2 WHERE id = $1",
        [grant_id, remaining]
      )
    end)

    update_balance_projection(repo, sql, event.billing_account_id, balance_after)

    sql.query!(
      repo,
      """
      INSERT INTO meter_rounding_remainders (
        billing_account_id, resource_kind, provider, sku, remainder_credits, updated_at
      ) VALUES ($1, $2, $3, $4, $5, now())
      ON CONFLICT (billing_account_id, resource_kind, provider, sku)
      DO UPDATE SET remainder_credits = EXCLUDED.remainder_credits, updated_at = now()
      """,
      [
        event.billing_account_id,
        event.resource_kind,
        event.provider,
        event.sku,
        next_remainder
      ]
    )

    sql.query!(
      repo,
      """
      INSERT INTO credit_ledger (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        pricing_components, credits_per_usd, calculated_credits, charged_credits,
        grace_credits, balance_after, grant_debits, balance_after_snapshot, status, inserted_at,
        org_id, group_id, bft_user_id
      ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19)
      ON CONFLICT (billing_account_id, source_key) DO NOTHING
      """,
      [
        ledger_id,
        event.billing_account_id,
        event.source_key,
        event.resource_kind,
        event.provider,
        event.sku,
        Jason.encode!(components),
        @credits_per_usd,
        floor(calculated),
        charged_credits,
        grace_credits,
        balance_after,
        Jason.encode!(grant_debits),
        Jason.encode!(%{available_credits: balance_after, entitlement_mode: entitlement.mode}),
        status,
        event.metered_at,
        org_id,
        org_id && org_group_id(event),
        org_id && event[:bft_user_id]
      ]
    )

    {:ok,
     %{
       id: ledger_id,
       billing_account_id: event.billing_account_id,
       source_key: event.source_key,
       charged_credits: charged_credits,
       calculated_credits: floor(calculated),
       grace_credits: grace_credits,
       balance_after: balance_after,
       balance_after_snapshot: %{
         available_credits: balance_after,
         entitlement_mode: entitlement.mode
       },
       grant_debits: grant_debits,
       entitlement_mode: entitlement.mode,
       status: status,
       pricing_components: components,
       credits_per_usd: @credits_per_usd,
       idempotent: false
     }}
  end

  defp commit_unlimited_charge(repo, sql, event, components, calculated, entitlement) do
    balance_after = entitlement.balance_snapshot
    ledger_id = id("ledger")
    org_id = ledger_org_id(repo, sql, event)

    update_balance_projection(repo, sql, event.billing_account_id, balance_after)

    sql.query!(
      repo,
      """
      INSERT INTO credit_ledger (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        pricing_components, credits_per_usd, calculated_credits, charged_credits,
        grace_credits, balance_after, grant_debits, balance_after_snapshot, status, inserted_at,
        org_id, group_id, bft_user_id
      ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, 0, 0, $10, '[]'::jsonb, $11, 'unlimited_metered', $12, $13, $14, $15)
      ON CONFLICT (billing_account_id, source_key) DO NOTHING
      """,
      [
        ledger_id,
        event.billing_account_id,
        event.source_key,
        event.resource_kind,
        event.provider,
        event.sku,
        Jason.encode!(components),
        @credits_per_usd,
        floor(calculated),
        balance_after,
        Jason.encode!(%{available_credits: balance_after, entitlement_mode: entitlement.mode}),
        event.metered_at,
        org_id,
        org_id && org_group_id(event),
        org_id && event[:bft_user_id]
      ]
    )

    {:ok,
     %{
       id: ledger_id,
       billing_account_id: event.billing_account_id,
       source_key: event.source_key,
       charged_credits: 0,
       calculated_credits: floor(calculated),
       grace_credits: 0,
       balance_after: balance_after,
       balance_after_snapshot: %{
         available_credits: balance_after,
         entitlement_mode: entitlement.mode
       },
       grant_debits: [],
       entitlement_mode: entitlement.mode,
       status: "unlimited_metered",
       pricing_components: components,
       credits_per_usd: @credits_per_usd,
       idempotent: false
     }}
  end

  defp ledger_org_id(repo, sql, event) do
    case TeamWorkspacePools.org_id_from_teams_account(event.billing_account_id) do
      {:ok, org_id} -> org_id
      :error -> legacy_ledger_org_id(repo, sql, event)
    end
  end

  defp legacy_ledger_org_id(repo, sql, %{billing_account_id: "bridge-ba-" <> _ = account} = event) do
    owner = event[:owner_snapshot] || %{}

    case owner["product_owner_id"] || owner[:product_owner_id] || event[:product_owner_id] do
      id when is_binary(id) and id not in ["", "unknown"] ->
        id

      _ ->
        case sql.query!(
               repo,
               """
               SELECT product_owner_id FROM billing_accounts
               WHERE id = $1 AND surface = 'bridge' AND product_owner_type = 'organization'
               """,
               [account]
             ).rows do
          [[id]] when id not in ["", "unknown"] -> id
          _ -> nil
        end
    end
  end

  defp legacy_ledger_org_id(_repo, _sql, _event), do: nil

  defp org_group_id(event) do
    owner = event[:owner_snapshot] || %{}
    event[:group_id] || owner["salix_group_id"] || owner[:salix_group_id]
  end

  defp dispatch_org_billing_alert(
         repo,
         %{billing_alert_org_id: org_id, charged_credits: charged},
         event
       )
       when charged > 0 do
    # In a nested Repo transaction the enclosing caller still owns the commit.
    with {supervisor, module, function} <-
           SystemsRuntime.get_env(:billing_core, :org_billing_alert_callback),
         false <- function_exported?(repo, :in_transaction?, 0) and repo.in_transaction?() do
      payload = %{org_id: org_id, metered_at: event.metered_at}

      case SystemsRuntime.TaskSupervisor.start_child(supervisor, fn ->
             apply_org_billing_alert(module, function, payload)
           end) do
        {:ok, _pid} -> :ok
        {:error, _reason} -> Logger.warning("Organization billing alert task could not start")
      end
    end
  rescue
    _ -> Logger.warning("Organization billing alert task could not start")
  catch
    _, _ -> Logger.warning("Organization billing alert task could not start")
  end

  defp dispatch_org_billing_alert(_repo, _charge, _event), do: :ok

  defp apply_org_billing_alert(module, function, payload) do
    apply(module, function, [payload])
  rescue
    _ -> Logger.warning("Organization billing alert evaluation failed")
  catch
    _, _ -> Logger.warning("Organization billing alert evaluation failed")
  end

  defp emit_charge_event({:ok, charge}, event) do
    case charge_typed_sink(event) do
      nil ->
        {:ok, charge}

      sink ->
        row =
          event
          |> Map.merge(%{
            source: "billing_core.ledger",
            source_key: event.source_key,
            status: charge.status,
            charge_status: charge.status,
            pricing_status: "priced",
            calculated_credits: charge.calculated_credits,
            charged_credits: charge.charged_credits,
            grace_credits: charge.grace_credits,
            balance_after: charge.balance_after,
            entitlement_mode: Atom.to_string(charge.entitlement_mode || :metered),
            pricing_components: charge.pricing_components,
            credits_per_usd: charge.credits_per_usd
          })
          |> SalixAnalytics.BillingChargeEvent.build()

        _ = safe_sink_insert(sink, [row])
        {:ok, charge}
    end
  end

  defp safe_sink_insert(sink, rows) do
    case sink.insert(rows) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:charge_event_sink, reason}}
      other -> {:error, {:charge_event_sink, other}}
    end
  rescue
    exception ->
      {:error, {:charge_event_sink, {exception.__struct__, Exception.message(exception)}}}
  catch
    kind, reason -> {:error, {:charge_event_sink, {kind, reason}}}
  end

  defp charge_typed_sink(%{typed_sink: false}), do: nil

  defp charge_typed_sink(event),
    do: event[:typed_sink] || SystemsRuntime.get_env(:billing_core, :charge_typed_sink)

  defp transaction(repo, fun), do: repo.transaction(fun)
  defp unwrap_transaction({:ok, result}), do: result
  defp unwrap_transaction({:error, reason}), do: {:error, reason}
  defp unwrap_transaction(result), do: result

  defp lock_account(repo, sql, account_id) do
    sql.query!(
      repo,
      """
      SELECT id
      FROM billing_accounts
      WHERE id = $1
      FOR NO KEY UPDATE
      """,
      [account_id]
    )

    :ok
  end

  defp lock_active_grants(repo, sql, event, required_credits) do
    do_lock_active_grants(repo, sql, event, required_credits, nil, [])
  end

  defp active_entitlement(repo, sql, event) do
    result =
      sql.query!(
        repo,
        """
        SELECT
          COALESCE(SUM(GREATEST(remaining_credits, 0)), 0),
          COALESCE(jsonb_agg(policy_snapshot) FILTER (WHERE policy_snapshot IS NOT NULL), '[]'::jsonb)
        FROM credit_grants
        WHERE billing_account_id = $1
          AND status = 'active'
          AND valid_from <= $2
          AND (expires_at IS NULL OR expires_at > $2)
          AND #{BillingCore.Credits.pays_for_sql("$3")}
        """,
        [event.billing_account_id, event.metered_at, to_string(event.resource_kind)]
      )

    {balance, policies} =
      case result.rows do
        [[balance, policies] | _] -> {normalize_number(balance), normalize_policies(policies)}
        [[balance] | _] -> {normalize_number(balance), []}
        _ -> {0, []}
      end

    policy = Policy.merge_active(policies)

    %{
      balance_snapshot: balance,
      mode: Policy.usage_mode(policy),
      policy: policy
    }
  end

  defp do_lock_active_grants(_repo, _sql, _event, required_credits, _cursor, grants)
       when required_credits <= 0 do
    grants
  end

  defp do_lock_active_grants(repo, sql, event, required_credits, cursor, grants) do
    {cursor_clause, cursor_params} =
      case cursor do
        nil ->
          {"", []}

        {expires_at, priority, valid_from, id} ->
          {
            """
            AND (COALESCE(expires_at, 'infinity'::timestamptz), priority, valid_from, id)
                > (COALESCE($4::timestamptz, 'infinity'::timestamptz), $5, $6, $7)
            """,
            [expires_at, priority, valid_from, id]
          }
      end

    result =
      sql.query!(
        repo,
        """
        SELECT id, remaining_credits, expires_at, priority, valid_from
        FROM credit_grants
        WHERE billing_account_id = $1
          AND remaining_credits > 0
          AND status = 'active'
          AND valid_from <= $2
          AND (expires_at IS NULL OR expires_at > $2)
          AND #{BillingCore.Credits.pays_for_sql("$3")}
          #{cursor_clause}
        ORDER BY expires_at NULLS LAST, priority, valid_from, id
        LIMIT 512
        FOR UPDATE
        """,
        [event.billing_account_id, event.metered_at, to_string(event.resource_kind)] ++
          cursor_params
      )

    page =
      Enum.map(result.rows, fn
        [id, remaining, expires_at, priority, valid_from] ->
          %{
            id: id,
            remaining_credits: remaining,
            expires_at: expires_at,
            priority: priority,
            valid_from: valid_from
          }

        [id, remaining, expires_at, priority] ->
          %{
            id: id,
            remaining_credits: remaining,
            expires_at: expires_at,
            priority: priority,
            valid_from: event.metered_at
          }

        [id, remaining] ->
          %{
            id: id,
            remaining_credits: remaining,
            expires_at: nil,
            priority: 0,
            valid_from: event.metered_at
          }
      end)

    next_grants = grants ++ page
    next_required = required_credits - Enum.sum(Enum.map(page, & &1.remaining_credits))

    if page == [] or next_required <= 0 do
      next_grants
    else
      last = List.last(page)

      do_lock_active_grants(
        repo,
        sql,
        event,
        next_required,
        {last.expires_at, last.priority, last.valid_from, last.id},
        next_grants
      )
    end
  end

  defp lock_remainder(repo, sql, event) do
    result =
      sql.query!(
        repo,
        """
        SELECT remainder_credits
        FROM meter_rounding_remainders
        WHERE billing_account_id = $1
          AND resource_kind = $2
          AND provider = $3
          AND sku = $4
        FOR UPDATE
        """,
        [event.billing_account_id, event.resource_kind, event.provider, event.sku]
      )

    case result.rows do
      [[value] | _] -> numeric(value)
      [] -> 0.0
    end
  end

  defp resolve_pricing(repo, sql, %{meter_components: components} = event)
       when is_list(components) and components != [] do
    Enum.reduce_while(components, {:ok, [], 0.0}, fn component, {:ok, acc, total} ->
      component = Map.merge(Map.take(event, [:resource_kind, :provider, :sku]), component)
      lookup = BillingCore.Pricing.lookup_component(event, component)

      case billable(repo, sql, event, lookup, component[:quantity]) do
        {:ok, quantity, price} ->
          credits = quantity * numeric(price.usd_micros_per_unit)

          priced =
            component
            |> Map.take([:resource_kind, :provider, :sku, :component, :meter_unit])
            |> Map.merge(%{
              quantity: quantity,
              pricing_version: price.version,
              usd_micros_per_unit: price.usd_micros_per_unit,
              calculated_credits: credits
            })

          {:cont, {:ok, [priced | acc], total + credits}}

        :before_pricing ->
          {:cont, {:ok, acc, total}}

        :missing_pricing ->
          {:halt, :missing_pricing}
      end
    end)
    |> case do
      {:ok, [], _total} -> :before_pricing
      {:ok, priced, total} -> {:ok, Enum.reverse(priced), total}
      :missing_pricing -> :missing_pricing
    end
  end

  defp resolve_pricing(repo, sql, event) do
    component = %{
      resource_kind: event.resource_kind,
      provider: event.provider,
      sku: event.sku,
      component: event[:component] || :runtime,
      quantity: event.quantity,
      meter_unit: event[:meter_unit]
    }

    lookup = BillingCore.Pricing.lookup_component(event, component)

    case billable(repo, sql, event, lookup, event.quantity) do
      {:ok, quantity, price} ->
        credits = quantity * numeric(price.usd_micros_per_unit)

        {:ok,
         [
           component
           |> Map.merge(Map.delete(price, :effective_at))
           |> Map.merge(%{quantity: quantity, calculated_credits: credits})
         ], credits}

      other ->
        other
    end
  end

  # The component's price at the usage's end and the part of its quantity that
  # is charged (`BillingCore.Pricing.billable/5`).
  defp billable(repo, sql, event, component, quantity) do
    resolved = pricing_row(repo, sql, component, BillingCore.Pricing.priced_at(event))

    case BillingCore.Pricing.billable(resolved, event, quantity, component[:meter_unit], fn ->
           charging_start(repo, sql, component)
         end) do
      {:ok, billed} ->
        {:ok, price} = resolved
        {:ok, billed, price}

      other ->
        other
    end
  end

  defp pricing_row(repo, sql, component, metered_at) do
    Enum.find_value(
      Pricing.component_candidates(component),
      :missing_pricing,
      fn {provider, sku, comp_name} ->
        candidate = %{component | provider: provider, sku: sku, component: comp_name}

        result =
          sql.query!(
            repo,
            """
            SELECT version, usd_micros_per_unit, meter_unit, effective_at
            FROM meter_pricing_catalog
            WHERE resource_kind = $1
              AND provider = $2
              AND sku = $3
              AND component = $4
              AND effective_at <= $5
              AND (expires_at IS NULL OR expires_at > $5)
            ORDER BY effective_at DESC, version DESC
            LIMIT 1
            """,
            catalog_params(candidate) ++ [metered_at]
          )

        case result.rows do
          [[version, usd_micros_per_unit, meter_unit, effective_at] | _] ->
            {:ok,
             %{
               version: version,
               usd_micros_per_unit: numeric(usd_micros_per_unit),
               meter_unit: meter_unit,
               effective_at: effective_at
             }}

          [] ->
            nil
        end
      end
    )
  end

  defp charging_start(repo, sql, component) do
    starts =
      Pricing.component_candidates(component)
      |> Enum.flat_map(fn {provider, sku, comp_name} ->
        candidate = %{component | provider: provider, sku: sku, component: comp_name}

        result =
          sql.query!(
            repo,
            """
            SELECT MIN(effective_at)
            FROM meter_pricing_catalog
            WHERE resource_kind = $1 AND provider = $2 AND sku = $3 AND component = $4
            """,
            catalog_params(candidate)
          )

        case result.rows do
          [[%DateTime{} = start] | _] -> [start]
          _ -> []
        end
      end)

    if starts == [], do: nil, else: Enum.min(starts, DateTime)
  end

  defp catalog_params(component) do
    [
      to_string(component.resource_kind),
      component.provider,
      component.sku,
      to_string(component.component)
    ]
  end

  defp insert_pending(repo, sql, event, opts \\ []) do
    pending_id = id("pending")

    expires_at =
      case Keyword.get(opts, :ttl_days) do
        days when is_integer(days) and days > 0 ->
          DateTime.add(event.metered_at, days * 86_400, :second)

        _ ->
          Time.add_one_month(event.metered_at)
      end

    sql.query!(
      repo,
      """
      INSERT INTO pending_meter_charges (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        meter_snapshot, status, metered_at, expires_at, inserted_at
      ) VALUES ($1, $2, $3, $4, $5, $6, $7::text::jsonb, 'pending', $8, $9, now())
      ON CONFLICT (billing_account_id, source_key)
      DO UPDATE SET meter_snapshot = EXCLUDED.meter_snapshot, expires_at = EXCLUDED.expires_at
      """,
      [
        pending_id,
        event.billing_account_id,
        event.source_key,
        event.resource_kind,
        event.provider,
        event.sku,
        Jason.encode!(PricingBackfill.meter_snapshot(event)),
        event.metered_at,
        expires_at
      ]
    )

    pending = %{
      id: pending_id,
      billing_account_id: event.billing_account_id,
      source_key: event.source_key,
      status: "pending",
      expires_at: expires_at
    }

    case Map.get(event, :pending_reason) do
      reason when is_binary(reason) and reason != "" ->
        Map.put(pending, :pending_reason, reason)

      _ ->
        pending
    end
  end

  defp consume_grants(grants, required) do
    {consumed, _remaining, debits, updates} =
      Enum.reduce(grants, {0, required, [], []}, fn grant,
                                                    {consumed, remaining, debits, updates} ->
        used = min(grant.remaining_credits, max(remaining, 0))
        next_remaining = grant.remaining_credits - used

        if used > 0 do
          debit = %{grant_id: grant.id, credits: used}

          {consumed + used, remaining - used, [debit | debits],
           [{grant.id, next_remaining} | updates]}
        else
          {consumed, remaining, debits, updates}
        end
      end)

    {consumed, Enum.reverse(debits), Enum.reverse(updates)}
  end

  defp available_credits(grants, updates) do
    remaining_by_id = Map.new(updates)

    grants
    |> Enum.map(fn grant -> Map.get(remaining_by_id, grant.id, grant.remaining_credits) end)
    |> Enum.sum()
  end

  defp update_balance_projection(repo, sql, account_id, balance_after) do
    # Projection/cache row only; active credit_grants remain the balance truth.
    sql.query!(
      repo,
      """
      INSERT INTO credit_balances (billing_account_id, balance_credits, updated_at)
      VALUES ($1, $2, now())
      ON CONFLICT (billing_account_id)
      DO UPDATE SET balance_credits = EXCLUDED.balance_credits, updated_at = now()
      """,
      [account_id, balance_after]
    )
  end

  defp normalize_policies(policies) when is_list(policies) do
    policies
    |> Enum.map(&normalize_policy/1)
    |> Enum.filter(&is_map/1)
  end

  defp normalize_policies(policies) when is_binary(policies) do
    case Jason.decode(policies) do
      {:ok, decoded} when is_list(decoded) -> normalize_policies(decoded)
      _ -> []
    end
  end

  defp normalize_policies(_policies), do: []

  defp normalize_policy(%{} = policy), do: policy

  defp normalize_policy(policy) when is_binary(policy) do
    case Jason.decode(policy) do
      {:ok, %{} = decoded} -> decoded
      _ -> nil
    end
  end

  defp normalize_policy(_policy), do: nil

  defp to_int(%Decimal{} = value) do
    if Decimal.integer?(value) do
      Decimal.to_integer(value)
    else
      raise ArgumentError, "expected whole integer/decimal, got fractional: #{inspect(value)}"
    end
  end

  defp to_int(value) when is_integer(value), do: value

  defp to_int(value),
    do: raise(ArgumentError, "expected integer/decimal, got: #{inspect(value)}")

  defp normalize_number(%Decimal{} = value), do: to_int(value)
  defp normalize_number(value) when is_integer(value), do: value
  defp normalize_number(value) when is_float(value), do: floor(value)
  defp normalize_number(_value), do: 0

  defp normalize_event!(attrs) do
    validate_required!(attrs, [:resource_kind, :provider, :sku, :metered_at])
    Map.put_new(attrs, :quantity, 0)
  end

  defp validate_required!(attrs, keys) do
    Enum.each(keys, fn key ->
      if is_nil(attrs[key]), do: raise(ArgumentError, "missing charge field #{key}")
    end)
  end

  defp numeric(%Decimal{} = value), do: Decimal.to_float(value)
  defp numeric(value) when is_integer(value), do: value * 1.0
  defp numeric(value) when is_float(value), do: value

  defp id(prefix) do
    prefix <> "_" <> (SystemsRuntime.Proc.random_bytes(16) |> Base.encode16(case: :lower))
  end
end
