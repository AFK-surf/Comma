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
  - Media job end (`BillingCore.MediaJobs`): `billing_media_jobs[id] FOR UPDATE` first,
    then the order of the account's own charge, from the source key on. Reserving a job
    takes its own advisory lock (`media_job_request:`), then the account locks, and
    inserts its row last.
  - Zero external calls inside transactions. Idempotency is enforced by the
    database unique key on `(billing_account_id, source_key)`.
  """

  require Logger

  alias BillingCore.{MediaJobs, Pricing, TeamWorkspacePools, Time}
  alias BillingCore.Entitlements.Policy
  alias BillingCore.Metering.PricingBackfill

  @credits_per_usd 1_000_000
  @grant_page_size 512

  def charge_meter_event(attrs) when is_map(attrs) do
    repo = attrs[:repo] || SystemsRuntime.fetch_env!(:billing_core, :repo)
    sql = attrs[:sql_runner] || Ecto.Adapters.SQL
    validate_required!(attrs, [:billing_account_id, :source_key])

    result =
      repo
      |> transaction(fn ->
        if attrs[:media_job_id],
          do:
            MediaJobs.settle_in_transaction(
              repo,
              sql,
              attrs,
              &charge_in_transaction(repo, sql, &1)
            ),
          else: charge_in_transaction(repo, sql, attrs)
      end)
      |> unwrap_transaction()

    # Emit analytics sink strictly AFTER the DB transaction commits (§1.3).
    case result do
      {:settled, %{status: status} = charge, _settled_event}
      when status in ["waived_pre_pricing", "waived_missing_pricing"] ->
        {:ok, charge}

      {:waived_missing_ingest, charge, settled_event} ->
        Logger.warning(
          "billing meter event missing pricing (waived)" <>
            " provider=#{inspect(to_string(settled_event[:provider] || "unknown"))}" <>
            " sku=#{inspect(to_string(settled_event[:sku] || "unknown"))}" <>
            " resource_kind=#{inspect(to_string(settled_event[:resource_kind] || "unknown"))}"
        )

        BillingTelemetry.emit_missing_pricing(settled_event[:surface] || "system", :ingest)
        {:ok, charge}

      {:settled, charge, settled_event} ->
        dispatch_org_billing_alert(repo, charge, settled_event)
        notify_auto_topup(repo, charge, settled_event)
        emit_charge_event({:ok, Map.delete(charge, :billing_alert_org_id)}, settled_event)

      other ->
        other
    end
  end

  defp notify_auto_topup(
         repo,
         %{billing_alert_org_id: org_id, charged_credits: charged, id: ledger_id},
         _event
       )
       when is_binary(org_id) and charged > 0 do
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

  defp notify_auto_topup(repo, %{charged_credits: charged, id: ledger_id}, %{
         surface: "comma",
         billing_account_id: account_id
       })
       when charged > 0 do
    with callback when is_atom(callback) and not is_nil(callback) <-
           SystemsRuntime.get_env(:billing_core, :org_auto_topup_callback),
         true <- function_exported?(callback, :notify_personal, 2),
         false <- function_exported?(repo, :in_transaction?, 0) and repo.in_transaction?() do
      callback.notify_personal(account_id, ledger_id)
    end
  rescue
    _ -> Logger.warning("Personal auto top-up could not start")
  catch
    _, _ -> Logger.warning("Personal auto top-up could not start")
  end

  defp notify_auto_topup(_repo, _charge, _event), do: :ok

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
        waived = waive(repo, sql, event, "waived_missing_pricing")

        if existed?,
          do: {:settled, waived, event},
          else: {:waived_missing_ingest, waived, event}

      :before_pricing ->
        {:settled, waive(repo, sql, event, "waived_pre_pricing"), event}
    end
  end

  # Terminal zero-credit waiver (`waived_pre_pricing` for usage before a SKU's
  # charging start, or `waived_missing_pricing` when no catalog price exists at
  # metering time): no credits and no ledger entry. An audit snapshot is kept in
  # `pending_meter_charges`, which the sweep does not replay and which
  # `existing_charge/3` answers for a retry of the same source key.
  defp waive(repo, sql, event, status)
       when status in ["waived_pre_pricing", "waived_missing_pricing"] do
    sanitized_event =
      event
      |> Map.delete(:pending_reason)
      |> Map.delete("pending_reason")

    sql.query!(
      repo,
      """
      INSERT INTO pending_meter_charges (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        meter_snapshot, status, metered_at, expires_at, inserted_at
      ) VALUES ($1, $2, $3, $4, $5, $6, $7::text::jsonb, $8, $9, $10, now())
      ON CONFLICT (billing_account_id, source_key)
      DO UPDATE SET status = $8, meter_snapshot = $7::text::jsonb
      """,
      [
        id("pending"),
        event.billing_account_id,
        event.source_key,
        to_string(event.resource_kind),
        event.provider,
        event.sku,
        Jason.encode!(json_decimals(PricingBackfill.meter_snapshot(sanitized_event))),
        status,
        event.metered_at,
        Time.add_one_month(event.metered_at)
      ]
    )

    event
    |> Map.take([:billing_account_id, :source_key, :provider, :sku, :quantity, :metered_at])
    |> Map.merge(%{
      status: status,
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
      # A media job was admitted when it was reserved, before any suspension since.
      if cap.status == "suspended" and is_nil(event[:held_grants]) and
           not pre_suspension_authorized?(event, cap) do
        repo.rollback(:team_workspace_member_suspended)
      end

      # Step 5: Lookup pool window by event.metered_at (no grant status/balance filter).
      window = find_pool_window(repo, sql, cap.org_id, event.metered_at)

      if window && waits_for_planned_grant?(repo, sql, event, window.id) do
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

        # Step 7: Lock active pool grants at event.metered_at in deterministic order.
        # The member cap gates admission only. A completed call can cost more
        # than its estimate; the pool pays the whole charge, with or without a
        # seat window. Only a pool shortfall becomes grace.
        settled =
          settle_grants(repo, sql, event, cap.pool_billing_account_id, calculated, remainder)

        %{
          charged_credits: charged_credits,
          grant_credits: pool_debit,
          grace_credits: grace_credits,
          grant_debits: grant_debits
        } = settled

        status = if grace_credits == 0, do: "charged", else: "grace"
        member_used_after = member_used_before + charged_credits
        ledger_id = id("ledger")

        Enum.each(settled.grant_updates, fn {grant_id, remaining} ->
          sql.query!(
            repo,
            "UPDATE credit_grants SET remaining_credits = $2 + held_credits, updated_at = now() WHERE id = $1",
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

        upsert_remainder!(repo, sql, event, settled.next_remainder)

        balance_snapshot = %{
          available_credits: pool_balance_now,
          entitlement_mode: :metered,
          pool_billing_account_id: cap.pool_billing_account_id,
          pool_window_id: window && window.id,
          pool_debit: pool_debit,
          member_used_after: member_used_after,
          member_cap_credits: cap.cap_credits
        }

        insert_ledger!(repo, sql, event, components, calculated, %{
          id: ledger_id,
          charged_credits: charged_credits,
          grace_credits: grace_credits,
          balance_after: pool_balance_now,
          grant_debits: Jason.encode!(grant_debits),
          balance_snapshot: balance_snapshot,
          status: status,
          org_id: cap.org_id,
          group_id: event[:group_id],
          bft_user_id: cap.bft_user_id
        })

        {:ok,
         %{
           id: ledger_id,
           billing_account_id: event.billing_account_id,
           source_key: event.source_key,
           charged_credits: charged_credits,
           calculated_credits: whole_credits(calculated),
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
    insert_ledger!(repo, sql, event, components, calculated, %{
      id: ledger_id,
      charged_credits: 0,
      grace_credits: 0,
      balance_after: pool_balance,
      grant_debits: [],
      balance_snapshot: %{available_credits: pool_balance, entitlement_mode: :unlimited_metered},
      status: "unlimited_metered",
      org_id: cap.org_id,
      group_id: event[:group_id],
      bft_user_id: cap.bft_user_id
    })

    {:ok,
     %{
       id: ledger_id,
       billing_account_id: event.billing_account_id,
       source_key: event.source_key,
       charged_credits: 0,
       calculated_credits: whole_credits(calculated),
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

  # A media job already holds the credits that pay for it, so it never waits.
  defp waits_for_planned_grant?(repo, sql, event, window_id),
    do:
      is_nil(event[:held_grants]) and
        has_pending_planned_allocation?(repo, sql, window_id, event.metered_at)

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

  @doc false
  def lock_idempotency_key(repo, sql, event) do
    sql.query!(
      repo,
      "SELECT pg_advisory_xact_lock(hashtext($1), hashtext($2))",
      [event.billing_account_id, event.source_key]
    )

    :ok
  end

  # Read the ledger, waiver, or pending facts under the source-key lock.
  defp existing_charge(repo, sql, event) do
    ledger_result =
      sql.query!(
        repo,
        """
        SELECT id, charged_credits, balance_after, status
        FROM credit_ledger
        WHERE billing_account_id = $1 AND source_key = $2
        LIMIT 1
        """,
        [event.billing_account_id, event.source_key]
      )

    case ledger_result.rows do
      [[id, charged_credits, balance_after, status]] ->
        {:settled,
         %{
           id: id,
           charged_credits: charged_credits,
           balance_after: balance_after,
           status: status
         }}

      [] ->
        pending_result =
          sql.query!(
            repo,
            """
            SELECT id, status, resource_kind, provider, sku, meter_snapshot, metered_at
            FROM pending_meter_charges
            WHERE billing_account_id = $1 AND source_key = $2
              AND status IN ('pending', 'expired_unpriced', 'waived_pre_pricing', 'waived_missing_pricing')
            FOR UPDATE
            """,
            [event.billing_account_id, event.source_key]
          )

        case pending_result.rows do
          [[id, status, _resource_kind, _provider, _sku, _snapshot, _metered_at] | _]
          when status in ["waived_pre_pricing", "waived_missing_pricing", "expired_unpriced"] ->
            {:settled, %{id: id, charged_credits: 0, balance_after: nil, status: status}}

          [[id, "pending", resource_kind, provider, sku, snapshot, metered_at] | _] ->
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
              not PricingBackfill.pool_window_grant_pending?(pending) ->
                sql.query!(
                  repo,
                  """
                  UPDATE pending_meter_charges
                  SET status = 'waived_missing_pricing'
                  WHERE id = $1 AND status = 'pending'
                  """,
                  [id]
                )

                {:settled,
                 %{
                   id: id,
                   charged_credits: 0,
                   balance_after: nil,
                   status: "waived_missing_pricing"
                 }}

              Pricing.fenced?(pending) ->
                {pending |> PricingBackfill.pending_event(event) |> normalize_event!(), id, true}

              true ->
                {normalize_event!(event), id, true}
            end

          [] ->
            {normalize_event!(event), nil, false}
        end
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

    if window && waits_for_planned_grant?(repo, sql, event, window.id) do
      {:pending,
       insert_pending(
         repo,
         sql,
         Map.put(event, :pending_reason, "pool_window_grant_pending"),
         ttl_days: 365
       )}
    else
      remainder = lock_remainder(repo, sql, event)

      settled =
        settle_grants(repo, sql, event, pool.pool_billing_account_id, calculated, remainder)

      %{
        charged_credits: charged_credits,
        grant_credits: pool_debit,
        grace_credits: grace_credits,
        grant_debits: grant_debits
      } = settled

      status = if grace_credits == 0, do: "charged", else: "grace"
      ledger_id = id("ledger")

      Enum.each(settled.grant_updates, fn {grant_id, remaining} ->
        sql.query!(
          repo,
          "UPDATE credit_grants SET remaining_credits = $2 + held_credits, updated_at = now() WHERE id = $1",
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

      upsert_remainder!(repo, sql, event, settled.next_remainder)

      balance_snapshot = %{
        available_credits: pool_balance_now,
        entitlement_mode: :metered,
        pool_billing_account_id: pool.pool_billing_account_id,
        pool_window_id: window && window.id,
        pool_debit: pool_debit
      }

      insert_ledger!(repo, sql, event, components, calculated, %{
        id: ledger_id,
        charged_credits: charged_credits,
        grace_credits: grace_credits,
        balance_after: pool_balance_now,
        grant_debits: Jason.encode!(grant_debits),
        balance_snapshot: balance_snapshot,
        status: status,
        org_id: pool.org_id,
        group_id: org_group_id(event),
        bft_user_id: event[:bft_user_id]
      })

      {:ok,
       %{
         id: ledger_id,
         billing_account_id: event.billing_account_id,
         source_key: event.source_key,
         charged_credits: charged_credits,
         calculated_credits: whole_credits(calculated),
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
    settled = settle_grants(repo, sql, event, event.billing_account_id, calculated, remainder)

    %{
      charged_credits: charged_credits,
      grace_credits: grace_credits,
      grant_debits: grant_debits
    } = settled

    status = if grace_credits == 0, do: "charged", else: "grace"
    ledger_id = id("ledger")
    org_id = ledger_org_id(repo, sql, event)

    Enum.each(settled.grant_updates, fn {grant_id, remaining} ->
      sql.query!(
        repo,
        "UPDATE credit_grants SET remaining_credits = $2 + held_credits WHERE id = $1",
        [grant_id, remaining]
      )
    end)

    # A settlement stops at the page that covers the usage, and a charge of
    # nothing locks no grant. An external API call locks only the grants that
    # allow one. The locked grants are then not the whole balance.
    balance_after =
      if settled.every_grant_locked? and not Policy.external_api?(event[:channel]),
        do: available_credits(settled.grants, settled.grant_updates),
        else: account_balance(repo, sql, event)

    update_balance_projection(repo, sql, event.billing_account_id, balance_after)

    upsert_remainder!(repo, sql, event, settled.next_remainder)

    insert_ledger!(repo, sql, event, components, calculated, %{
      id: ledger_id,
      charged_credits: charged_credits,
      grace_credits: grace_credits,
      balance_after: balance_after,
      grant_debits: Jason.encode!(grant_debits),
      balance_snapshot: %{available_credits: balance_after, entitlement_mode: entitlement.mode},
      status: status,
      org_id: org_id,
      group_id: org_id && org_group_id(event),
      bft_user_id: org_id && event[:bft_user_id]
    })

    {:ok,
     %{
       id: ledger_id,
       billing_account_id: event.billing_account_id,
       source_key: event.source_key,
       charged_credits: charged_credits,
       calculated_credits: whole_credits(calculated),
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
    balance_after =
      if Policy.external_api?(event[:channel]),
        do: account_balance(repo, sql, event),
        else: entitlement.balance_snapshot

    ledger_id = id("ledger")
    org_id = ledger_org_id(repo, sql, event)

    update_balance_projection(repo, sql, event.billing_account_id, balance_after)

    insert_ledger!(repo, sql, event, components, calculated, %{
      id: ledger_id,
      charged_credits: 0,
      grace_credits: 0,
      balance_after: balance_after,
      grant_debits: [],
      balance_snapshot: %{available_credits: balance_after, entitlement_mode: entitlement.mode},
      status: "unlimited_metered",
      org_id: org_id,
      group_id: org_id && org_group_id(event),
      bft_user_id: org_id && event[:bft_user_id]
    })

    {:ok,
     %{
       id: ledger_id,
       billing_account_id: event.billing_account_id,
       source_key: event.source_key,
       charged_credits: 0,
       calculated_credits: whole_credits(calculated),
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

  # Shared write statements. They take no lock and open no transaction: each
  # settlement path calls them at its own step of the lock order above.
  defp upsert_remainder!(repo, sql, event, remainder) do
    sql.query!(
      repo,
      """
      INSERT INTO meter_rounding_remainders (
        billing_account_id, resource_kind, provider, sku, remainder_credits, updated_at
      ) VALUES ($1, $2, $3, $4, $5, now())
      ON CONFLICT (billing_account_id, resource_kind, provider, sku)
      DO UPDATE SET remainder_credits = EXCLUDED.remainder_credits, updated_at = now()
      """,
      [event.billing_account_id, event.resource_kind, event.provider, event.sku, remainder]
    )
  end

  # `grant_debits` is bound as given, so each path keeps its stored JSONB shape:
  # a JSON string from the deducting paths, an array from the record-only ones.
  defp insert_ledger!(repo, sql, event, components, calculated, entry) do
    sql.query!(
      repo,
      """
      INSERT INTO credit_ledger (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        pricing_components, credits_per_usd, calculated_credits, charged_credits,
        grace_credits, balance_after, grant_debits, balance_after_snapshot, status, inserted_at,
        org_id, group_id, bft_user_id
      ) VALUES ($1, $2, $3, $4, $5, $6, $7::text::jsonb, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19)
      ON CONFLICT (billing_account_id, source_key) DO NOTHING
      """,
      [
        entry.id,
        event.billing_account_id,
        event.source_key,
        event.resource_kind,
        event[:ledger_provider] || event.provider,
        event.sku,
        Jason.encode!(json_decimals(components)),
        @credits_per_usd,
        whole_credits(calculated),
        entry.charged_credits,
        entry.grace_credits,
        entry.balance_after,
        entry.grant_debits,
        Jason.encode!(entry.balance_snapshot),
        entry.status,
        event.metered_at,
        entry.org_id,
        entry.group_id,
        entry.bft_user_id
      ]
    )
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
    public_charge = Map.update!(charge, :pricing_components, &project_decimals/1)

    case charge_typed_sink(event) do
      nil ->
        {:ok, public_charge}

      sink ->
        row =
          event
          |> project_decimals()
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
            pricing_components: json_decimals(charge.pricing_components),
            credits_per_usd: charge.credits_per_usd
          })
          |> SalixAnalytics.BillingChargeEvent.build()

        _ = safe_sink_insert(sink, [row])
        {:ok, public_charge}
    end
  end

  defp safe_sink_insert(sink, rows) do
    if is_atom(sink) and SystemsRuntime.Proc.ensure_loaded?(sink) and
         function_exported?(sink, :enqueue, 1) do
      case sink.enqueue(rows) do
        :ok -> :ok
        {:error, reason} -> {:error, {:charge_event_sink, reason}}
        other -> {:error, {:charge_event_sink, other}}
      end
    else
      case sink.insert(rows) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, {:charge_event_sink, reason}}
        other -> {:error, {:charge_event_sink, other}}
      end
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

  @doc false
  def active_entitlement(repo, sql, event) do
    result =
      sql.query!(
        repo,
        """
        SELECT
          COALESCE(SUM(GREATEST(remaining_credits - held_credits, 0)), 0),
          COALESCE(jsonb_agg(policy_snapshot) FILTER (WHERE policy_snapshot IS NOT NULL), '[]'::jsonb)
        FROM credit_grants
        WHERE billing_account_id = $1
          AND status = 'active'
          AND valid_from <= $2
          AND (expires_at IS NULL OR expires_at > $2)
          AND #{BillingCore.Credits.pays_for_sql("$3", event[:channel])}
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

  # The balance of every active grant, whatever channel or resource kind it pays
  # for. An external API call must not narrow the projection to its own grants.
  defp account_balance(repo, sql, event),
    do: TeamWorkspacePools.pool_balance_at(repo, sql, event.billing_account_id, event.metered_at)

  # Settles the event's list price (`calculated`, before any multiplier) and the
  # carried `remainder` against the active grants of `payer_id`.
  #
  # The remainder is a fraction of a credit after the multiplier: it is what is
  # owed, whichever grant pays next. A fraction that a grant with credits left
  # does not pay yet is carried, never moved to the next grant. Usage that no
  # grant pays is grace at list price. Amounts are exact ratios throughout.
  #
  # `remaining_credits` of a grant here is what it has left besides the credits
  # held for media jobs. A media job's own holds are released by now and pay first.
  defp settle_grants(repo, sql, event, payer_id, calculated, remainder) do
    unsettled = %{
      list: calculated,
      carry: {remainder, 1},
      covered?: false,
      grant_credits: 0,
      grant_debits: [],
      grant_updates: []
    }

    unsettled = spend_held_grants(repo, sql, event, unsettled)

    {grants, settled, every_grant_locked?} =
      if owed?(unsettled) and not unsettled.covered?,
        do:
          do_lock_active_grants(
            repo,
            sql,
            Map.put(event, :billing_account_id, payer_id),
            unsettled,
            nil,
            []
          ),
        else: {[], unsettled, false}

    # Once a grant covers the rest, `list` is 0 and `carry` is below 1.
    tail = add_amounts(settled.carry, settled.list)
    grace_credits = whole_credits(tail)
    {numerator, denominator} = subtract_credits(tail, grace_credits)

    %{
      every_grant_locked?: every_grant_locked?,
      grants: grants,
      charged_credits: settled.grant_credits + grace_credits,
      grant_credits: settled.grant_credits,
      grace_credits: grace_credits,
      grant_debits: Enum.reverse(settled.grant_debits),
      grant_updates: Enum.reverse(settled.grant_updates),
      next_remainder: Pricing.ratio_decimal(numerator, denominator)
    }
  end

  # Debits the grants that held a media job's credits, each up to its hold and
  # whatever its status is now, before the active grants are read. The holds
  # cover the usage up to the job's `list_credits`; only usage above it is left
  # for the active grants.
  defp spend_held_grants(
         repo,
         sql,
         %{held_grants: %{allocations: [_ | _] = holds} = held} = event,
         unsettled
       ) do
    ids = Enum.map(holds, & &1["grant_id"])
    {within, above} = split_amount(unsettled.list, held.list_credits)

    policies =
      sql.query!(
        repo,
        "SELECT id, policy_snapshot FROM credit_grants WHERE id = ANY($1)",
        [ids]
      ).rows
      |> Map.new(fn [id, policy] -> {id, normalize_policy(policy)} end)

    settled =
      holds
      |> Enum.map(fn %{"grant_id" => id, "credits" => credits} ->
        %{
          id: id,
          remaining_credits: credits,
          policy_snapshot: Map.fetch!(policies, id),
          held?: true
        }
      end)
      |> consume_grants(%{unsettled | list: within}, event)

    Enum.each(settled.grant_debits, fn %{grant_id: id, credits: credits} ->
      sql.query!(
        repo,
        "UPDATE credit_grants SET remaining_credits = remaining_credits - $2, updated_at = now() WHERE id = $1",
        [id, credits]
      )
    end)

    # Before the active grants are read: it can change them.
    TeamWorkspacePools.reconcile_released_holds!(repo, held)

    %{
      settled
      | grant_updates: [],
        list: add_amounts(settled.list, above),
        covered?: settled.covered? and elem(above, 0).coef == 0
    }
  end

  defp spend_held_grants(_repo, _sql, _event, unsettled), do: unsettled

  # The part of `amount` up to `limit` credits and the part above it.
  defp split_amount(amount, limit) do
    limit = {Decimal.new(limit), 1}

    case add_amounts(amount, negate_amount(limit)) do
      {%Decimal{sign: 1, coef: coefficient}, _} = above when coefficient > 0 -> {limit, above}
      _within -> {amount, {Decimal.new(0), 1}}
    end
  end

  defp owed?(%{list: {list, _}, carry: {carry, _}}), do: list.coef > 0 or carry.coef > 0

  defp do_lock_active_grants(repo, sql, event, unsettled, cursor, grants) do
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
        SELECT id, remaining_credits - held_credits, expires_at, priority, valid_from,
               policy_snapshot
        FROM credit_grants
        WHERE billing_account_id = $1
          AND remaining_credits > 0
          AND remaining_credits > held_credits
          AND status = 'active'
          AND valid_from <= $2
          AND (expires_at IS NULL OR expires_at > $2)
          AND #{BillingCore.Credits.pays_for_sql("$3", event[:channel])}
          #{cursor_clause}
        ORDER BY expires_at NULLS LAST, priority, valid_from, id
        LIMIT #{@grant_page_size}
        FOR UPDATE
        """,
        [event.billing_account_id, event.metered_at, to_string(event.resource_kind)] ++
          cursor_params
      )

    page =
      Enum.map(result.rows, fn
        [id, remaining, expires_at, priority, valid_from | policy_snapshot] ->
          %{
            id: id,
            remaining_credits: remaining,
            expires_at: expires_at,
            priority: priority,
            valid_from: valid_from,
            policy_snapshot: policy_snapshot |> List.first() |> normalize_policy()
          }

        [id, remaining, expires_at, priority] ->
          %{
            id: id,
            remaining_credits: remaining,
            expires_at: expires_at,
            priority: priority,
            valid_from: event.metered_at,
            policy_snapshot: nil
          }

        [id, remaining] ->
          %{
            id: id,
            remaining_credits: remaining,
            expires_at: nil,
            priority: 0,
            valid_from: event.metered_at,
            policy_snapshot: nil
          }
      end)

    next_grants = grants ++ page
    unsettled = consume_grants(page, unsettled, event)

    if page == [] or unsettled.covered? or not owed?(unsettled) do
      {next_grants, unsettled, length(page) < @grant_page_size}
    else
      last = List.last(page)

      do_lock_active_grants(
        repo,
        sql,
        event,
        unsettled,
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
      [[value] | _] -> nonnegative_decimal!(value)
      [] -> Decimal.new(0)
    end
  end

  defp resolve_pricing(repo, sql, %{meter_components: components} = event)
       when is_list(components) and components != [] do
    components =
      Enum.map(components, &Map.update!(&1, :quantity, fn qty -> billable_quantity(qty) end))

    event = %{event | meter_components: components}

    Enum.reduce_while(components, {:ok, [], {Decimal.new(0), 1}}, fn component,
                                                                     {:ok, acc, total} ->
      component = Map.merge(Map.take(event, [:resource_kind, :provider, :sku]), component)
      lookup = BillingCore.Pricing.lookup_component(event, component)

      case billable(repo, sql, event, lookup, component[:quantity]) do
        {:ok, quantity, price} ->
          credits = price_quantity(quantity, price.usd_micros_per_unit)

          priced =
            component
            |> Map.take([:resource_kind, :provider, :sku, :meter_unit])
            |> Map.merge(%{
              component: component[:component] || component[:name],
              quantity: component_quantity(quantity),
              pricing_version: price.version,
              usd_micros_per_unit: price.usd_micros_per_unit,
              calculated_credits: decimal_value(credits)
            })

          {:cont, {:ok, [priced | acc], add_amounts(total, credits)}}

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

    case billable(repo, sql, event, lookup, billable_quantity(event.quantity)) do
      {:ok, quantity, price} ->
        credits = price_quantity(quantity, price.usd_micros_per_unit)

        {:ok,
         [
           component
           |> Map.merge(Map.delete(price, :effective_at))
           |> Map.merge(%{
             quantity: component_quantity(quantity),
             calculated_credits: decimal_value(credits)
           })
         ], credits}

      other ->
        other
    end
  end

  # The component's price at the usage's end and the part of its quantity that
  # is charged (`BillingCore.Pricing.billable/5`).
  defp billable(repo, sql, event, component, quantity) do
    resolved = pricing_row(repo, sql, component, BillingCore.Pricing.priced_at(event))

    case Pricing.billable_ratio(resolved, event, quantity, component[:meter_unit], fn ->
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
        candidate = Map.merge(component, %{provider: provider, sku: sku, component: comp_name})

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
               usd_micros_per_unit: nonnegative_decimal!(usd_micros_per_unit),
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
        candidate = Map.merge(component, %{provider: provider, sku: sku, component: comp_name})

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

  defp insert_pending(repo, sql, event, opts) do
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
        Jason.encode!(json_decimals(PricingBackfill.meter_snapshot(event))),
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

  # Debits `grants` in order. A grant that cannot pay all that is owed is spent
  # and pays for as much list price as its multiplier allows; the first grant
  # with credits left covers the rest and ends the settlement. So does the first
  # hold of a media job (`held?`) that pays all whole credits owed, even if that
  # spends it: the fraction is carried. The result then depends on the usage and
  # not on how much more the job holds.
  defp consume_grants(grants, unsettled, event) do
    Enum.reduce_while(grants, unsettled, fn
      %{remaining_credits: remaining}, acc when remaining <= 0 ->
        {:cont, acc}

      %{remaining_credits: remaining} = grant, acc ->
        multiplier =
          Policy.credit_multiplier(
            grant.policy_snapshot,
            event.resource_kind,
            event.sku,
            event[:catalog_model],
            channel: event[:channel]
          )

        owed = add_amounts(acc.carry, multiply_amount(acc.list, multiplier))
        owed_credits = whole_credits(owed)

        if owed_credits > remaining or
             (owed_credits == remaining and grant[:held?] != true) do
          # The carry is below one credit, so the grant always pays it first.
          covered =
            {Decimal.new(remaining), 1}
            |> add_amounts(negate_amount(acc.carry))
            |> divide_amount(multiplier)

          acc = debit_grant(acc, grant, remaining, multiplier, covered)
          list = add_amounts(acc.list, negate_amount(covered))
          {:cont, %{acc | list: list, carry: {Decimal.new(0), 1}}}
        else
          acc = debit_grant(acc, grant, owed_credits, multiplier, acc.list)
          carry = subtract_credits(owed, owed_credits)
          {:halt, %{acc | list: {Decimal.new(0), 1}, carry: carry, covered?: true}}
        end
    end)
  end

  defp debit_grant(acc, _grant, 0, _multiplier, _covered), do: acc

  defp debit_grant(acc, grant, used, multiplier, covered) do
    debit = %{grant_id: grant.id, credits: used}

    debit =
      if Decimal.equal?(multiplier, 1),
        do: debit,
        else:
          Map.merge(debit, %{
            multiplier: Decimal.to_string(multiplier),
            list_credits: plain_decimal(decimal_value(covered))
          })

    %{
      acc
      | grant_credits: acc.grant_credits + used,
        grant_debits: [debit | acc.grant_debits],
        grant_updates: [{grant.id, grant.remaining_credits - used} | acc.grant_updates]
    }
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

  # Preserve the integer meter's whole-unit clipping contract.
  defp billable_quantity(value) when is_integer(value) and value >= 0, do: value
  defp billable_quantity(value), do: nonnegative_decimal!(value)

  defp nonnegative_decimal!(value) when is_integer(value),
    do: nonnegative_decimal!(Decimal.new(value))

  defp nonnegative_decimal!(value) when is_float(value),
    do: nonnegative_decimal!(Decimal.from_float(value))

  defp nonnegative_decimal!(%Decimal{sign: sign, coef: coefficient} = value)
       when is_integer(coefficient) and (sign == 1 or coefficient == 0),
       do: value

  defp nonnegative_decimal!(_value),
    do: raise(ArgumentError, "expected a finite nonnegative billing number")

  defp price_quantity({%Decimal{} = numerator, denominator}, rate),
    do: {Pricing.multiply_decimal(numerator, rate), denominator}

  defp price_quantity(quantity, rate),
    do: {Pricing.multiply_decimal(nonnegative_decimal!(quantity), rate), 1}

  defp component_quantity({%Decimal{}, _denominator} = ratio), do: decimal_value(ratio)
  defp component_quantity(quantity), do: quantity

  defp decimal_value({numerator, denominator}), do: Pricing.ratio_decimal(numerator, denominator)

  defp add_amounts({left, denominator}, {right, denominator}),
    do: {Pricing.add_decimal(left, right), denominator}

  defp add_amounts({left, left_denominator}, {right, right_denominator}) do
    gcd = Integer.gcd(left_denominator, right_denominator)
    left_factor = div(right_denominator, gcd)
    right_factor = div(left_denominator, gcd)

    numerator =
      Pricing.add_decimal(
        Pricing.multiply_decimal(left, Decimal.new(left_factor)),
        Pricing.multiply_decimal(right, Decimal.new(right_factor))
      )

    {numerator, left_denominator * left_factor}
  end

  defp whole_credits({%Decimal{coef: coefficient, exp: exponent}, denominator}) do
    credits =
      if exponent < 0 do
        div(coefficient, denominator * Integer.pow(10, -exponent))
      else
        div(coefficient * Integer.pow(10, exponent), denominator)
      end

    if credits > 9_223_372_036_854_775_807 do
      raise ArgumentError, "billing credits exceed PostgreSQL bigint range"
    end

    credits
  end

  defp multiply_amount({numerator, denominator}, %Decimal{} = factor),
    do: {Pricing.multiply_decimal(numerator, factor), denominator}

  defp divide_amount({numerator, denominator}, %Decimal{coef: coefficient, exp: exponent}),
    do: {%{numerator | exp: numerator.exp - exponent}, denominator * coefficient}

  defp negate_amount({numerator, denominator}),
    do: {%{numerator | sign: -numerator.sign}, denominator}

  defp subtract_credits({numerator, denominator}, credits),
    do: {Pricing.add_decimal(numerator, Decimal.new(-(credits * denominator))), denominator}

  # Without an exponent or trailing zeros, and with every digit kept.
  defp plain_decimal(%Decimal{coef: coefficient} = value) do
    digits = byte_size(Integer.to_string(coefficient))

    Decimal.Context.with(
      %Decimal.Context{precision: digits, emax: :infinity, emin: :infinity},
      fn -> Decimal.normalize(value) end
    )
    |> Decimal.to_string(:normal, max_digits: :infinity)
  end

  defp json_decimals(%Decimal{} = value),
    do: Jason.Fragment.new(Decimal.to_string(value, :scientific, max_digits: :infinity))

  defp json_decimals(list) when is_list(list), do: Enum.map(list, &json_decimals/1)

  defp json_decimals(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, json_decimals(value)} end)

  defp json_decimals(value), do: value

  # The returned charge and analytics schema expose native JSON numbers.
  # The ledger is written from the exact Decimal values before projection.
  defp project_decimals(%Decimal{} = value) do
    if Decimal.integer?(value), do: Decimal.to_integer(value), else: Decimal.to_float(value)
  rescue
    Decimal.Error -> json_decimals(value)
  end

  defp project_decimals(list) when is_list(list), do: Enum.map(list, &project_decimals/1)

  defp project_decimals(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, project_decimals(value)} end)

  defp project_decimals(value), do: value

  defp id(prefix) do
    prefix <> "_" <> (SystemsRuntime.Proc.random_bytes(16) |> Base.encode16(case: :lower))
  end
end
