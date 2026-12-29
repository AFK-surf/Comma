defmodule BillingCore.Metering.PricingBackfill do
  @moduledoc """
  Replays `pool_window_grant_pending` meter charges once planned pool grants
  land, and sweeps legacy unpriced `status = 'pending'` rows to terminal
  `:waived_missing_pricing` without retroactive charging.
  """

  require Logger

  alias BillingCore.Pricing

  # Exponential backoff (seconds) applied to a charge that stays grant-pending
  # or errors on a sweep. Index n-1 is the delay after the n-th attempt;
  # attempts past the schedule are capped.
  @backoff_schedule [60, 300, 1800, 7200]
  @backoff_cap 21_600
  # How long a claimed row stays out of other sweeps while one replays it.
  @claim_lease_seconds 300

  @pool_window_grant_pending_sql """
  (
    COALESCE(
      CASE
        WHEN jsonb_typeof(meter_snapshot) = 'object' THEN meter_snapshot->>'pending_reason'
        WHEN jsonb_typeof(meter_snapshot) = 'string' THEN
          CASE
            WHEN pg_input_is_valid(meter_snapshot #>> '{}', 'jsonb')
              THEN ((meter_snapshot #>> '{}')::jsonb)->>'pending_reason'
            ELSE NULL
          END
        ELSE NULL
      END,
      ''
    ) = 'pool_window_grant_pending'
  )
  """

  @doc false
  def pool_window_grant_pending_sql, do: @pool_window_grant_pending_sql

  @doc false
  def pool_window_grant_pending?(pending) when is_map(pending) do
    direct =
      Map.get(pending, :pending_reason) == "pool_window_grant_pending" or
        Map.get(pending, "pending_reason") == "pool_window_grant_pending"

    direct or
      snapshot_grant_pending?(
        Map.get(pending, :meter_snapshot) || Map.get(pending, "meter_snapshot")
      )
  end

  def pool_window_grant_pending?(_), do: false

  defp snapshot_grant_pending?(snapshot) when is_map(snapshot) do
    Map.get(snapshot, "pending_reason") == "pool_window_grant_pending" or
      Map.get(snapshot, :pending_reason) == "pool_window_grant_pending"
  end

  defp snapshot_grant_pending?(snapshot) when is_binary(snapshot) do
    case Jason.decode(snapshot) do
      {:ok, decoded} when is_map(decoded) -> snapshot_grant_pending?(decoded)
      _ -> false
    end
  end

  defp snapshot_grant_pending?(_), do: false

  @spec run(map()) :: map() | {:error, term()}
  def run(attrs) when is_map(attrs) do
    repo = attrs[:repo] || SystemsRuntime.fetch_env!(:billing_core, :repo)
    sql = attrs[:sql_runner] || Ecto.Adapters.SQL
    now = attrs[:now] || SystemsClock.utc_now()
    limit = attrs[:limit] || 100

    with {:ok, %{waived_missing_count: waived_missing_count, active: active}} <-
           transaction(repo, fn ->
             %{
               waived_missing_count: waive_legacy_pending(repo, sql, limit),
               active: claim_pending(repo, sql, now, limit)
             }
           end) do
      acc = %{
        charged: [],
        still_pending: [],
        backed_off: 0,
        failed: 0,
        waived: 0,
        waived_missing: 0,
        ensured: %{},
        failed_reasons: %{}
      }

      acc =
        Enum.reduce(active, acc, fn pending, acc ->
          replay_one(repo, sql, attrs, now, pending, acc)
        end)

      %{
        charged_count: length(acc.charged),
        pending_count: length(acc.still_pending),
        waived_count: waived_missing_count + acc.waived,
        waived_missing_count: waived_missing_count + acc.waived_missing,
        selected_count: length(active),
        backed_off_count: acc.backed_off,
        failed_count: acc.failed,
        failed_reasons: acc.failed_reasons,
        charged: Enum.reverse(acc.charged),
        pending: Enum.reverse(acc.still_pending)
      }
    else
      {:error, reason} -> {:error, reason}
    end
  end

  # One claimed row. A row that raises (an undecodable snapshot, a database
  # error) is backed off like any other failure instead of aborting the sweep,
  # so it cannot hold back every row claimed after it.
  defp replay_one(repo, sql, attrs, now, pending, acc) do
    event =
      pending_event(pending, %{
        repo: repo,
        sql_runner: sql,
        typed_sink: Map.get(attrs, :typed_sink, false),
        # Account is ensured once per (account, surface) below, hoisted out
        # of the per-charge transaction to avoid same-row contention.
        ensure_account: false
      })

    {ensure_result, ensured} = ensure_account_once(repo, sql, event, acc.ensured)
    acc = %{acc | ensured: ensured}

    case ensure_result do
      :ok ->
        case BillingCore.RepoCharges.charge_meter_event(event) do
          # RepoCharges marked the row waived_pre_pricing or waived_missing_pricing, out of the sweep.
          {:ok, %{status: "waived_pre_pricing"}} ->
            %{acc | waived: acc.waived + 1}

          {:ok, %{status: "waived_missing_pricing"}} ->
            %{acc | waived: acc.waived + 1, waived_missing: acc.waived_missing + 1}

          {:ok, charge} ->
            delete_pending(repo, sql, pending.id)
            %{acc | charged: [charge | acc.charged]}

          {:pending, next_pending} ->
            schedule_retry(repo, sql, pending, now)

            %{
              acc
              | still_pending: [next_pending | acc.still_pending],
                backed_off: acc.backed_off + 1
            }

          {:error, reason}
          when reason in [
                 :team_workspace_member_cap_missing,
                 :team_workspace_member_suspended
               ] ->
            Logger.warning(
              "pricing backfill dropping terminal team workspace charge reason=#{inspect(reason)} source_key=#{inspect(pending.source_key)}"
            )

            delete_pending(repo, sql, pending.id)
            acc

          {:error, reason} ->
            fail(repo, sql, now, pending, reason, acc)
        end

      {:error, reason} ->
        fail(repo, sql, now, pending, reason, acc)
    end
  rescue
    exception ->
      fail(repo, sql, now, pending, {:exception, exception.__struct__}, acc)
  end

  defp fail(repo, sql, now, pending, reason, acc) do
    schedule_retry(repo, sql, pending, now)

    %{
      acc
      | still_pending: [pending | acc.still_pending],
        failed: acc.failed + 1,
        failed_reasons: tally(acc.failed_reasons, reason_key(reason))
    }
  end

  defp tally(counts, key), do: Map.update(counts, key, 1, &(&1 + 1))

  # Summary keys name the error class, never an account or a source key.
  defp reason_key({:exception, module}), do: "exception:" <> inspect(module)
  defp reason_key(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_key({reason, _detail}) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_key(_reason), do: "other"

  defp waive_legacy_pending(repo, sql, limit) do
    result =
      sql.query!(
        repo,
        """
        WITH legacy_unpriced AS (
          SELECT id
          FROM pending_meter_charges
          WHERE status = 'pending'
            AND NOT #{@pool_window_grant_pending_sql}
          ORDER BY expires_at, id
          LIMIT $1
          FOR UPDATE SKIP LOCKED
        )
        UPDATE pending_meter_charges p
        SET status = 'waived_missing_pricing'
        FROM legacy_unpriced
        WHERE p.id = legacy_unpriced.id
        """,
        [limit],
        log: false
      )

    result.num_rows || 0
  end

  # Claims due `pool_window_grant_pending` rows by moving them past a lease in
  # the same statement that locks them. Every replica runs this worker: the row
  # locks end when the claim commits, before any row is charged, so without the
  # lease the other replicas would select and replay the same rows. A row whose
  # replay is interrupted becomes due again when its lease ends.
  defp claim_pending(repo, sql, now, limit) do
    result =
      sql.query!(
        repo,
        """
        WITH due AS (
          SELECT id, next_attempt_at AS due_at
          FROM pending_meter_charges
          WHERE status = 'pending'
            AND #{@pool_window_grant_pending_sql}
            AND (next_attempt_at IS NULL OR next_attempt_at <= $1)
          ORDER BY next_attempt_at NULLS FIRST, expires_at, id
          LIMIT $2
          FOR UPDATE SKIP LOCKED
        ),
        claimed AS (
          UPDATE pending_meter_charges p
          SET next_attempt_at = $3
          FROM due
          WHERE p.id = due.id
          RETURNING p.id, p.billing_account_id, p.source_key, p.resource_kind, p.provider,
                    p.sku, p.meter_snapshot, p.metered_at, p.attempts, p.next_attempt_at,
                    p.expires_at, due.due_at
        )
        SELECT id, billing_account_id, source_key, resource_kind, provider, sku,
               meter_snapshot, metered_at, attempts, next_attempt_at
        FROM claimed
        ORDER BY due_at NULLS FIRST, expires_at, id
        """,
        [now, limit, DateTime.add(now, @claim_lease_seconds, :second)],
        log: false
      )

    Enum.map(result.rows, fn [
                               id,
                               billing_account_id,
                               source_key,
                               resource_kind,
                               provider,
                               sku,
                               meter_snapshot,
                               metered_at,
                               attempts,
                               next_attempt_at
                             ] ->
      %{
        id: id,
        billing_account_id: billing_account_id,
        source_key: source_key,
        resource_kind: resource_kind,
        provider: provider,
        sku: sku,
        meter_snapshot: meter_snapshot,
        metered_at: metered_at,
        attempts: attempts || 0,
        next_attempt_at: next_attempt_at
      }
    end)
  end

  defp delete_pending(repo, sql, pending_id) do
    sql.query!(repo, "DELETE FROM pending_meter_charges WHERE id = $1", [pending_id], log: false)
  end

  # Ensures a billing account exists at most once per (account, surface) per
  # sweep, memoising the result so a failure (e.g. surface mismatch) is not
  # re-attempted for every charge of the same account.
  defp ensure_account_once(repo, sql, event, ensured) do
    if BillingCore.TeamWorkspacePools.team_workspace_account?(event.billing_account_id) do
      {:ok, ensured}
    else
      key = {event.billing_account_id, event[:surface] || "unknown"}

      case Map.fetch(ensured, key) do
        {:ok, result} ->
          {result, ensured}

        :error ->
          result =
            BillingCore.Accounts.ensure_account(Map.merge(event, %{repo: repo, sql_runner: sql}))

          {result, Map.put(ensured, key, result)}
      end
    end
  end

  # Counts the attempt and picks its backoff from the row itself, in one
  # statement, so the count does not depend on what this sweep read when it
  # claimed the row.
  defp schedule_retry(repo, sql, pending, now) do
    sql.query!(
      repo,
      """
      UPDATE pending_meter_charges
      SET attempts = COALESCE(attempts, 0) + 1,
          next_attempt_at = $2::timestamptz + make_interval(
            secs => COALESCE(
              (ARRAY[#{Enum.join(@backoff_schedule, ",")}])[COALESCE(attempts, 0) + 1],
              #{@backoff_cap}
            )
          )
      WHERE id = $1
      """,
      [pending.id, now],
      log: false
    )

    :ok
  end

  defp transaction(repo, fun), do: repo.transaction(fun)

  @runtime_keys [:state, :repo, :sql_runner, :typed_sink, :ensure_account, :held_grants]
  @pending_columns [
    :billing_account_id,
    :source_key,
    :resource_kind,
    :provider,
    :sku,
    :metered_at
  ]

  @doc false
  def pending_event(pending, runtime) do
    pending
    |> pending_facts()
    |> without_runtime()
    |> Map.merge(Map.take(runtime, @runtime_keys))
  end

  @doc false
  def without_runtime(event), do: Map.drop(event, @runtime_keys)

  @doc false
  def meter_snapshot(event) do
    facts = without_runtime(event)

    # Preserve the snapshot shape used by other providers.
    if Pricing.fenced?(facts), do: Map.drop(facts, @pending_columns), else: facts
  end

  defp pending_facts(%{meter_snapshot: snapshot} = pending) do
    snapshot
    |> decode_snapshot()
    |> atomize_known()
    |> Map.merge(Map.take(pending, @pending_columns))
  end

  defp decode_snapshot(value) when is_binary(value), do: Jason.decode!(value)
  defp decode_snapshot(value) when is_map(value), do: value

  defp atomize_known(map) do
    Map.new(map, fn
      {"meter_components", value} -> {:meter_components, Enum.map(value, &atomize_known/1)}
      {"component", value} when is_binary(value) -> {:component, String.to_atom(value)}
      {"component", nil} -> {:component, nil}
      {"component", _value} -> raise ArgumentError, "invalid component in meter snapshot"
      {"meter_unit", value} when is_binary(value) -> {:meter_unit, String.to_atom(value)}
      {"meter_unit", nil} -> {:meter_unit, nil}
      {"quantity", value} -> {:quantity, value}
      {"owner_snapshot", value} -> {:owner_snapshot, value}
      {key, value} -> {String.to_atom(key), value}
    end)
  end
end
