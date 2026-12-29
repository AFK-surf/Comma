defmodule BillingCommerce.TeamWorkspacePool do
  @moduledoc """
  Shared Team Comma Workspace credit pool issuance, proration, due-window
  scheduling, backfill, manual grants, and refund/dispute compensation.

  Invariants:
  - Lock order: the organization billing account (`ba_teams_<org>` or legacy
    `bridge-ba-*`, `FOR NO KEY UPDATE`) -> `billing_subscriptions`
    -> `billing_subscription_cycles` -> `ba_team_pool_<org>` (`FOR NO KEY UPDATE`)
    -> `credit_grants` ordered by `(expires_at ASC NULLS LAST, priority ASC, id ASC)`.
  - `issued <= due` (TLA+ `StripeCredits.tla`): monthly windows and `planned`
    allocations are pre-created for a paid cycle, and `credit_grants` are only
    issued once `window.period_start <= now` with `grant.valid_from = window.period_start`.
  - Seat grants use payment attribution on the allocation. Prepaid grants can
    carry their own Stripe PaymentIntent attribution in metadata.
  """

  require Logger

  alias BillingCommerce.TeamWorkspacePool.MonthlyWindows
  alias BillingCore.{Credits, Metadata, TeamWorkspacePools}

  @default_limit 50
  # A due `planned` allocation older than this after a sweep is stuck: the
  # scheduler sweeps every minute, so a healthy backlog drains well before it.
  @planned_stale_after_seconds 900
  @max_limit 200
  @backfill_batch_size 100
  @monthly_max_seats 10_000
  @monthly_max_months 36
  @monthly_max_lead_months 24

  @doc """
  Issue a non-expiring grant to an organization's shared pool. The idempotency
  key identifies one top-up within the pool. Pass the returned grant ID to
  `Credits.payment_rights/1` to compensate that payment.
  """
  @spec issue_prepaid_topup_grant(map()) :: {:ok, map()} | {:error, term()}
  def issue_prepaid_topup_grant(%{org_id: org_id, credits: credits, idempotency_key: key} = attrs)
      when is_binary(org_id) and org_id != "" and is_integer(credits) and credits > 0 and
             is_binary(key) and key != "" do
    repo = attrs[:repo] || default_repo()

    run_tx(repo, fn ->
      org_account_id =
        case Ecto.Adapters.SQL.query!(
               repo,
               """
               SELECT id FROM billing_accounts
               WHERE surface = 'bridge' AND product_owner_type = 'organization'
                 AND product_owner_id = $1
               FOR NO KEY UPDATE
               """,
               [org_id]
             ).rows do
          [[id]] -> id
          [] -> TeamWorkspacePools.org_billing_account_id(org_id)
        end

      with {:ok, %{pool_billing_account_id: pool_id}} <-
             TeamWorkspacePools.ensure_pool(org_id, org_account_id, repo: repo) do
        lock_account!(repo, pool_id)
        now = SystemsClock.utc_now()

        with {:ok, grant} <-
               Credits.issue_grant(%{
                 repo: repo,
                 billing_account_id: pool_id,
                 credits: credits,
                 valid_from: now,
                 expires_at: nil,
                 source_type: "team_workspace_pool_prepaid",
                 source_id: attrs[:source_id] || key,
                 source_event_id: attrs[:source_event_id],
                 idempotency_key: "team_pool:prepaid:" <> key,
                 metadata: attrs[:metadata] || %{},
                 now: now
               }) do
          unless grant.idempotent, do: recompute_pool_balance!(repo, pool_id, now)
          {:ok, grant}
        end
      end
    end)
  end

  def issue_prepaid_topup_grant(_attrs), do: {:error, :invalid_prepaid_topup}

  @doc """
  Normalizes a cycle payment source into `{provider, payment_key}`.

  Handles Stripe (`payment_intent_id` / `invoice_key`) and M2Square (both
  explicit `"provider" => "m2square"` and production `"m2square:<mch_order_id>"`
  stored under `"payment_intent_id"` or `invoice_key`).
  """
  @spec payment_identity(String.t(), map()) :: {String.t(), String.t()}
  def payment_identity(invoice_key, source) when is_binary(invoice_key) and is_map(source) do
    raw_provider = source["provider"]
    raw_payment_id = source["payment_id"]
    raw_pi = source["payment_intent_id"]

    cond do
      raw_provider == "m2square" or
        (is_binary(raw_payment_id) and String.starts_with?(raw_payment_id, "m2square:")) or
        (is_binary(raw_pi) and String.starts_with?(raw_pi, "m2square:")) or
          String.starts_with?(invoice_key, "m2square:") ->
        key =
          cond do
            is_binary(raw_payment_id) and String.starts_with?(raw_payment_id, "m2square:") ->
              raw_payment_id

            is_binary(raw_pi) and String.starts_with?(raw_pi, "m2square:") ->
              raw_pi

            is_binary(raw_payment_id) and raw_payment_id != "" ->
              "m2square:" <> raw_payment_id

            String.starts_with?(invoice_key, "m2square:") ->
              invoice_key

            true ->
              "m2square:" <> invoice_key
          end

        {"m2square", key}

      true ->
        key = raw_pi || raw_payment_id || invoice_key
        {"stripe", key}
    end
  end

  @doc """
  Computes the order-independent total entitled credits for a physical window
  `[window_start, window_end)` across a set of confirmed paid sources.

  Each source is expanded along its own service months
  (`MonthlyWindows.slice(cycle_start, cycle_end)`), where each service month
  `m_k = [ms_k, me_k)` has full entitlement `T = seats * credits_per_seat` and
  duration `D = me_k - ms_k`. On each elementary sweep-line sub-interval
  `[a, b)` inside `[window_start, window_end)`, the winning source's
  contribution uses the telescoping cumulative difference:

      div(T * (b - ms_k), D) - div(T * (a - ms_k), D)

  This guarantees exact zero-error conservation (`sum == seats * credits_per_seat`)
  for every service month across arbitrary physical window splits (repurchase
  boundary shifts, overlapping manual windows, multi-month manual windows).
  """
  @spec compute_window_entitlement(
          [%{target_seats: integer(), coverage_start: DateTime.t(), coverage_end: DateTime.t()}],
          DateTime.t(),
          DateTime.t(),
          non_neg_integer()
        ) :: non_neg_integer()
  def compute_window_entitlement(
        sources,
        %DateTime{} = window_start,
        %DateTime{} = window_end,
        credits_per_seat
      )
      when is_list(sources) and is_integer(credits_per_seat) and credits_per_seat >= 0 do
    window_seconds = DateTime.diff(window_end, window_start, :second)

    if window_seconds <= 0 do
      0
    else
      pieces =
        Enum.flat_map(sources, fn s ->
          seats = s.target_seats || 0

          if seats > 0 do
            cov_start = s.coverage_start || window_start
            cov_end = s.coverage_end || window_end
            c_start = Map.get(s, :cycle_start) || cov_start
            c_end = Map.get(s, :cycle_end) || cov_end

            if DateTime.compare(c_start, c_end) == :lt and
                 DateTime.compare(cov_start, cov_end) == :lt do
              MonthlyWindows.slice(c_start, c_end)
              |> Enum.flat_map(fn %{period_start: ms, period_end: me} ->
                d_sec = DateTime.diff(me, ms, :second)

                if d_sec > 0 do
                  eff_start = ms |> max_dt(cov_start) |> max_dt(window_start)
                  eff_end = me |> min_dt(cov_end) |> min_dt(window_end)

                  if DateTime.compare(eff_start, eff_end) == :lt do
                    [
                      %{
                        seats: seats,
                        start: eff_start,
                        stop: eff_end,
                        ms: ms,
                        me: me,
                        d_sec: d_sec
                      }
                    ]
                  else
                    []
                  end
                else
                  []
                end
              end)
            else
              []
            end
          else
            []
          end
        end)

      if pieces == [] do
        0
      else
        points =
          ([window_start, window_end] ++ Enum.flat_map(pieces, &[&1.start, &1.stop]))
          |> Enum.uniq_by(&DateTime.to_unix(&1, :microsecond))
          |> Enum.sort(DateTime)

        points
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.reduce(0, fn [t1, t2], acc ->
          if DateTime.compare(t1, t2) == :lt do
            covering =
              Enum.filter(pieces, fn p ->
                DateTime.compare(p.start, t1) != :gt and DateTime.compare(p.stop, t2) != :lt
              end)

            case covering do
              [] ->
                acc

              list ->
                winner =
                  Enum.max_by(list, fn p ->
                    {p.seats, -DateTime.to_unix(p.ms, :microsecond),
                     -DateTime.to_unix(p.me, :microsecond)}
                  end)

                t_full = winner.seats * credits_per_seat
                off_b = DateTime.diff(t2, winner.ms, :second)
                off_a = DateTime.diff(t1, winner.ms, :second)
                acc + (div(t_full * off_b, winner.d_sec) - div(t_full * off_a, winner.d_sec))
            end
          else
            acc
          end
        end)
      end
    end
  end

  @doc """
  Synchronizes team workspace pool windows and allocations for a paid Teams cycle
  inside an existing transaction that already holds locks on
  `ba_teams_<org>` -> `billing_subscriptions` -> `billing_subscription_cycles`.

  Always uses `SystemsClock.utc_now()` to decide due issuance and recompute
  `credit_balances[pool_id]` so replaying a historical webhook never overwrites
  the current month's balance projection.
  """
  @spec sync_cycle_in_tx(Ecto.Repo.t(), String.t(), String.t(), DateTime.t(), DateTime.t()) :: :ok
  def sync_cycle_in_tx(
        repo,
        org_billing_account_id,
        cycle_id,
        %DateTime{} = cycle_start,
        %DateTime{} = cycle_end
      ) do
    case TeamWorkspacePools.resolve_org_id_for_billing_account(repo, org_billing_account_id) do
      {:ok, org_id} ->
        now = SystemsClock.utc_now()

        case Ecto.Adapters.SQL.query!(
               repo,
               """
               SELECT status, period_start, period_end, source_metadata
               FROM billing_subscription_cycles
               WHERE id = $1
               """,
               [cycle_id]
             ).rows do
          [[cycle_status, db_start, db_end, raw_meta]] when cycle_status != "replaced" ->
            actual_start = db_start || cycle_start
            actual_end = db_end || cycle_end
            sources = Metadata.object(raw_meta)
            paid_team_sources = extract_paid_team_sources(sources, actual_start, actual_end)

            if paid_team_sources == [] do
              :ok
            else
              {:ok, pool} =
                TeamWorkspacePools.ensure_pool(org_id, org_billing_account_id, repo: repo)

              lock_account!(repo, pool.pool_billing_account_id)

              windows =
                ensure_cycle_windows!(
                  repo,
                  org_id,
                  pool.pool_billing_account_id,
                  cycle_id,
                  actual_start,
                  actual_end
                )

              Enum.each(windows, fn window ->
                if DateTime.compare(window.period_start, actual_end) == :lt do
                  all_window_sources =
                    collect_org_paid_sources_for_window(
                      repo,
                      org_billing_account_id,
                      window.period_start,
                      window.period_end
                    )

                  sync_window_sources!(
                    repo,
                    org_id,
                    pool,
                    cycle_id,
                    window,
                    paid_team_sources,
                    all_window_sources,
                    now
                  )
                end
              end)

              recompute_pool_balance!(repo, pool.pool_billing_account_id, now)
              :ok
            end

          _ ->
            :ok
        end

      :error ->
        :ok
    end
  end

  @doc """
  Dedicated scheduler sweep for due (`status = 'planned' AND period_start <= at`)
  team workspace pool allocations. Required because `run_due_cycles` does not
  re-scan already-`issued` quarterly cycles.
  """
  @spec run_due_team_pool_allocations(map()) ::
          {:ok,
           %{
             processed: non_neg_integer(),
             issued: non_neg_integer(),
             failed: non_neg_integer()
           }}
  def run_due_team_pool_allocations(attrs \\ %{}) when is_map(attrs) do
    repo = attrs[:repo] || attrs["repo"] || default_repo()
    server_now = SystemsClock.utc_now()

    # Never allow a caller-supplied `at` ahead of `SystemsClock.utc_now()` to
    # release future windows early (`issued <= due`).
    at =
      case attrs[:at] || attrs["at"] do
        %DateTime{} = requested -> min_dt(requested, server_now)
        _ -> server_now
      end

    limit = clamp_limit(attrs[:limit] || attrs["limit"] || @default_limit)

    due_rows =
      Ecto.Adapters.SQL.query!(
        repo,
        """
        SELECT a.id, a.org_id, a.pool_billing_account_id, a.window_id, a.cycle_id
        FROM team_workspace_pool_allocations a
        JOIN team_workspace_pool_windows w ON w.id = a.window_id
        LEFT JOIN billing_subscription_cycles c ON c.id = a.cycle_id
        WHERE a.status = 'planned'
          AND GREATEST(
            w.period_start,
            COALESCE(c.period_start, w.period_start),
            COALESCE(
              NULLIF(c.source_metadata->'payment_sources'->a.invoice_id->>'coverage_start', '')::timestamptz,
              NULLIF(c.source_metadata->'payment_sources'->a.invoice_id->>'effective_at', '')::timestamptz,
              w.period_start
            )
          ) <= $1
        ORDER BY a.updated_at ASC, w.period_start ASC, a.id ASC
        LIMIT $2
        """,
        [at, limit]
      ).rows

    {processed, issued, failed} =
      Enum.reduce(due_rows, {0, 0, 0}, fn [alloc_id, org_id, _pool_id, _window_id, _cycle_id],
                                          {p, i, f} ->
        try do
          case materialize_due_allocation(repo, org_id, alloc_id, at) do
            {:ok, :issued} ->
              {p + 1, i + 1, f}

            {:ok, _other} ->
              {p + 1, i, f}

            {:error, reason} ->
              Logger.error(
                "team workspace pool due allocation failed alloc_id=#{alloc_id} reason=#{inspect(reason)}"
              )

              bump_failed_allocation_order(repo, alloc_id, server_now)
              {p, i, f + 1}
          end
        rescue
          error ->
            Logger.error(
              "team workspace pool due allocation crashed alloc_id=#{alloc_id}: #{Exception.message(error)}"
            )

            bump_failed_allocation_order(repo, alloc_id, server_now)
            {p, i, f + 1}
        end
      end)

    report_planned_backlog(repo, at, failed, attrs)

    {:ok, %{processed: processed, issued: issued, failed: failed}}
  end

  # Observation only: one bounded read after the sweep, outside its locks. It
  # never changes the sweep result. The warning log names the oldest stuck
  # allocation.
  defp report_planned_backlog(repo, at, failed, attrs) do
    stale_after =
      case attrs[:stale_after_seconds] || attrs["stale_after_seconds"] do
        seconds when is_integer(seconds) and seconds >= 0 -> seconds
        _ -> @planned_stale_after_seconds
      end

    {due_count, oldest} =
      case Ecto.Adapters.SQL.query!(
             repo,
             """
             WITH due AS (
               SELECT a.id, a.org_id, a.window_id,
                 GREATEST(
                   w.period_start,
                   COALESCE(c.period_start, w.period_start),
                   COALESCE(
                     NULLIF(c.source_metadata->'payment_sources'->a.invoice_id->>'coverage_start', '')::timestamptz,
                     NULLIF(c.source_metadata->'payment_sources'->a.invoice_id->>'effective_at', '')::timestamptz,
                     w.period_start
                   )
                 ) AS due_at
               FROM team_workspace_pool_allocations a
               JOIN team_workspace_pool_windows w ON w.id = a.window_id
               LEFT JOIN billing_subscription_cycles c ON c.id = a.cycle_id
               WHERE a.status = 'planned'
             )
             SELECT id, org_id, window_id, due_at, COUNT(*) OVER ()
             FROM due
             WHERE due_at <= $1
             ORDER BY due_at ASC, id ASC
             LIMIT 1
             """,
             [at]
           ).rows do
        [[alloc_id, org_id, window_id, due_at, count]] ->
          {count, %{alloc_id: alloc_id, org_id: org_id, window_id: window_id, due_at: due_at}}

        [] ->
          {0, nil}
      end

    oldest_age_seconds =
      if oldest, do: max(DateTime.diff(at, to_utc(oldest.due_at), :second), 0), else: 0

    if oldest && (failed > 0 or oldest_age_seconds >= stale_after) do
      Logger.warning(
        "team workspace pool planned allocation stuck org_id=#{oldest.org_id} " <>
          "window_id=#{oldest.window_id} alloc_id=#{oldest.alloc_id} " <>
          "oldest_age_seconds=#{oldest_age_seconds} due_planned=#{due_count} failed=#{failed}"
      )
    end

    :ok
  rescue
    error ->
      Logger.warning(
        "team workspace pool planned backlog check failed: #{Exception.message(error)}"
      )

      :ok
  end

  defp to_utc(%DateTime{} = dt), do: dt
  defp to_utc(%NaiveDateTime{} = dt), do: DateTime.from_naive!(dt, "Etc/UTC")

  defp bump_failed_allocation_order(repo, alloc_id, server_now) do
    Ecto.Adapters.SQL.query!(
      repo,
      """
      UPDATE team_workspace_pool_allocations
      SET updated_at = GREATEST(updated_at + interval '1 second', $2)
      WHERE id = $1 AND status = 'planned'
      """,
      [alloc_id, server_now]
    )

    :ok
  rescue
    _ -> :ok
  end

  @doc """
  Idempotent cursor-paginated backfill for existing paid Teams organizations
  from their current and future paid `billing_subscription_cycles`, with
  per-cycle failure isolation.
  """
  @spec backfill_active_orgs(map()) ::
          {:ok,
           %{
             orgs_processed: non_neg_integer(),
             cycles_processed: non_neg_integer(),
             failed_cycles: non_neg_integer()
           }}
  def backfill_active_orgs(attrs \\ %{}) when is_map(attrs) do
    repo = attrs[:repo] || attrs["repo"] || default_repo()
    server_now = SystemsClock.utc_now()

    # Clamp `at` to `server_now` so callers cannot activate future manual windows early (`issued <= due`).
    at =
      case attrs[:at] || attrs["at"] do
        %DateTime{} = requested -> min_dt(requested, server_now)
        _ -> server_now
      end

    org_filter = attrs[:org_id] || attrs["org_id"]
    batch_size = clamp_limit(attrs[:batch_size] || attrs["batch_size"] || @backfill_batch_size)

    {orgs, processed, failed} =
      backfill_pages(repo, at, org_filter, batch_size, nil, MapSet.new(), 0, 0)

    {:ok,
     %{
       orgs_processed: MapSet.size(orgs),
       cycles_processed: processed,
       failed_cycles: failed
     }}
  end

  defp backfill_pages(repo, at, org_filter, batch_size, cursor, org_set, processed, failed) do
    rows = fetch_backfill_page(repo, at, org_filter, batch_size, cursor)

    if rows == [] do
      {org_set, processed, failed}
    else
      {next_orgs, next_processed, next_failed} =
        Enum.reduce(rows, {org_set, processed, failed}, fn [
                                                             cycle_id,
                                                             account_id,
                                                             sub_id,
                                                             starts,
                                                             ends
                                                           ],
                                                           {os, proc, fail} ->
          try do
            {:ok, :ok} =
              repo.transaction(fn ->
                lock_account!(repo, account_id)

                Ecto.Adapters.SQL.query!(
                  repo,
                  "SELECT id FROM billing_subscriptions WHERE id = $1 FOR UPDATE",
                  [sub_id]
                )

                Ecto.Adapters.SQL.query!(
                  repo,
                  "SELECT id FROM billing_subscription_cycles WHERE id = $1 FOR UPDATE",
                  [cycle_id]
                )

                sync_cycle_in_tx(repo, account_id, cycle_id, starts, ends)
              end)

            {MapSet.put(os, account_id), proc + 1, fail}
          rescue
            error ->
              Logger.error(
                "team workspace pool backfill failed cycle_id=#{cycle_id}: #{Exception.message(error)}"
              )

              {os, proc, fail + 1}
          end
        end)

      if length(rows) < batch_size do
        {next_orgs, next_processed, next_failed}
      else
        [last_cycle_id, last_ba, _sub_id, last_starts, _ends] = List.last(rows)

        backfill_pages(
          repo,
          at,
          org_filter,
          batch_size,
          {last_ba, last_starts, last_cycle_id},
          next_orgs,
          next_processed,
          next_failed
        )
      end
    end
  end

  defp fetch_backfill_page(repo, at, org_filter, batch_size, cursor) do
    {filter_sql, base_params} =
      if is_binary(org_filter) and org_filter != "" do
        {"AND a.product_owner_id = $2", [at, org_filter]}
      else
        {"", [at]}
      end

    {cursor_sql, params} =
      case cursor do
        nil ->
          limit_idx = length(base_params) + 1
          {"", base_params ++ [batch_size], limit_idx}

        {last_ba, last_starts, last_id} ->
          p1 = length(base_params) + 1
          p2 = p1 + 1
          p3 = p2 + 1
          p4 = p3 + 1

          {"AND (c.billing_account_id, c.period_start, c.id) > ($#{p1}, $#{p2}, $#{p3})",
           base_params ++ [last_ba, last_starts, last_id, batch_size], p4}
      end
      |> then(fn {csql, ps, lidx} ->
        {csql <> " ORDER BY c.billing_account_id ASC, c.period_start ASC, c.id ASC LIMIT $#{lidx}",
         ps}
      end)

    Ecto.Adapters.SQL.query!(
      repo,
      """
      SELECT c.id, c.billing_account_id, c.subscription_id, c.period_start, c.period_end
      FROM billing_subscription_cycles c
      JOIN billing_accounts a ON a.id = c.billing_account_id
      WHERE a.teams_subscription_required = true
        AND a.surface = 'bridge' AND a.product_owner_type = 'organization'
        AND (a.id LIKE 'ba_teams_%' OR a.id LIKE 'bridge-ba-%')
        AND c.status <> 'replaced'
        AND c.period_end > $1
        #{filter_sql}
        AND EXISTS (
          SELECT 1
          FROM jsonb_each(COALESCE(c.source_metadata->'payment_sources', '{}'::jsonb)) p
          WHERE p.value->>'state' = 'paid'
            AND p.value->>'teams_seats' IS NOT NULL
            AND (p.value->>'teams_seats')::bigint > 0
        )
        #{cursor_sql}
      """,
      params
    ).rows
  end

  @doc """
  Explicit manual pool grant for any organization (including unmanaged orgs,
  which have no pool by default). Slices `[valid_from, expires_at)` into
  monthly windows via `MonthlyWindows.slice/2` and distributes `credits` across
  each monthly slice with zero-error telescoping proration so every window
  maintains monthly granularity and per-member cap reset boundaries.
  Rejects overlapping windows unless attaching to exact existing slices.

  `org_billing_account_id` is optional. By default it is the account that the
  organization owns (`TeamWorkspacePools.resolve_org_billing_account_id/2`).
  A pool still recorded on the derived `ba_teams_<org>` placeholder is aligned
  to the owned legacy `bridge-ba-*` account.

  A replay of `manual_ref` returns the original allocations with
  `idempotent: true` when its slices and credits match them, and
  `{:error, :idempotency_conflict}` otherwise.
  """
  @spec grant_manual_pool(map()) :: {:ok, map()} | {:error, term()}
  def grant_manual_pool(attrs) when is_map(attrs) do
    repo = attrs[:repo] || attrs["repo"] || default_repo()
    org_id = attrs[:org_id] || attrs["org_id"]
    credits = attrs[:credits] || attrs["credits"]
    valid_from = attrs[:valid_from] || attrs["valid_from"]
    expires_at = attrs[:expires_at] || attrs["expires_at"]
    requested_org_ba = attrs[:org_billing_account_id] || attrs["org_billing_account_id"]

    manual_ref =
      attrs[:manual_ref] || attrs["manual_ref"] || attrs[:idempotency_key] ||
        attrs["idempotency_key"]

    server_now = SystemsClock.utc_now()

    # Clamp `at` to `server_now` so callers cannot activate future manual windows early (`issued <= due`).
    at =
      case attrs[:at] || attrs["at"] do
        %DateTime{} = requested -> min_dt(requested, server_now)
        _ -> server_now
      end

    with :ok <- validate_manual_pool_args(org_id, credits, valid_from, expires_at, manual_ref) do
      total_sec = DateTime.diff(expires_at, valid_from, :second)

      plan =
        valid_from
        |> MonthlyWindows.slice(expires_at)
        |> Enum.map(fn %{period_start: w_start, period_end: w_end} = slice ->
          Map.merge(slice, %{
            payment_key: manual_ref,
            target_seats: 0,
            credits:
              div(credits * DateTime.diff(w_end, valid_from, :second), total_sec) -
                div(credits * DateTime.diff(w_start, valid_from, :second), total_sec)
          })
        end)

      run_tx(repo, fn ->
        with {:ok, org_ba_id, pool} <- lock_org_pool(repo, org_id, requested_org_ba),
             {:ok, entries} <-
               replay_or_write_manual_plan(
                 repo,
                 org_id,
                 pool,
                 plan,
                 {:keys, [manual_ref]},
                 # Pre-check ALL slices BEFORE writing any window/grant so
                 # multi-month manual grants stay atomic.
                 fn ->
                   with :ok <- precheck_manual_slices_no_overlap(repo, org_id, plan),
                        :ok <- precheck_slices_unfunded(repo, org_id, plan, :monthly_manual) do
                     precheck_keys_unused(repo, org_id, plan)
                   end
                 end,
                 at
               ) do
          first = hd(entries)

          {:ok,
           %{
             allocation_id: first.allocation_id,
             window_id: first.window_id,
             pool_billing_account_id: pool.pool_billing_account_id,
             org_billing_account_id: org_ba_id,
             grant_id: first.grant_id,
             credits: Enum.sum(Enum.map(entries, & &1.credits)),
             status: first.status,
             idempotent: first.idempotent,
             allocations: entries
           }}
        end
      end)
    end
  end

  def grant_manual_pool(_), do: {:error, :invalid_manual_pool_request}

  @doc """
  Grants `seats * credits_per_seat` pool credits for each of `months` UTC
  calendar months from `start_month` (`"YYYY-MM"`, not before the current
  month). Each month is the window `[YYYY-MM-01T00:00:00Z, next month)` with
  the full monthly amount, whatever the month length.

  Attributes: `org_id`, `seats` (1..10_000), `start_month` (at most 24 months
  after the current month), `months` (1..36), `manual_ref_prefix`, and optional
  `org_billing_account_id`. A legacy org account that billing does not know yet
  (`bridge-ba-*`) is created for the org.

  Month `YYYY-MM` gets the allocation key `"<manual_ref_prefix>:YYYY-MM"` and
  `target_seats = seats`. That key is the durable attribution of every month,
  issued now or later. The caller keeps the operator, reason, and other audit
  data under its own command ID. Grants carry no caller metadata.

  In one transaction it issues the grant of the current month (`active`) and
  writes later months as `planned` allocations without a grant, which
  `run_due_team_pool_allocations/1` issues when they are due (`issued <= due`).

  Errors, all with no change:
    * `:month_already_funded` - a target month already has a planned, active,
      or suspended allocation.
    * `:overlapping_pool_window` - a window partially overlaps a target month.
    * `:org_has_paid_coverage` - the org has current or future paid Teams seats
      or an active Stripe subscription.
    * `:start_month_in_past`, `:start_month_too_far`, `:invalid_credits_per_seat`.
    * `:org_billing_account_mismatch` - the given org account belongs to
      another org, or the pool records another account.
    * `:idempotency_conflict` - the prefix was used with other months or seats.

  A replay with the same prefix, months, and seats returns the original
  allocations with `idempotent: true`.
  """
  @spec grant_monthly_manual_pool(map()) :: {:ok, map()} | {:error, term()}
  def grant_monthly_manual_pool(attrs) when is_map(attrs) do
    repo = attrs[:repo] || attrs["repo"] || default_repo()
    org_id = attrs[:org_id] || attrs["org_id"]
    seats = attrs[:seats] || attrs["seats"]
    months = attrs[:months] || attrs["months"]
    prefix = attrs[:manual_ref_prefix] || attrs["manual_ref_prefix"]
    requested_org_ba = attrs[:org_billing_account_id] || attrs["org_billing_account_id"]

    with {:ok, first_month} <-
           validate_monthly_args(
             org_id,
             seats,
             attrs[:start_month] || attrs["start_month"],
             months,
             prefix
           ) do
      run_tx(repo, fn ->
        now = SystemsClock.utc_now()

        with {:ok, org_ba_id, pool} <- lock_org_pool(repo, org_id, requested_org_ba) do
          credits = seats * pool.credits_per_seat
          plan = monthly_plan(first_month, months, prefix, seats, credits)

          precheck = fn ->
            with :ok <- positive_credits_per_seat(pool),
                 :ok <- start_month_in_range(first_month, now),
                 :ok <- ensure_no_paid_coverage(repo, org_ba_id, now),
                 :ok <- precheck_manual_slices_no_overlap(repo, org_id, plan),
                 :ok <- precheck_slices_unfunded(repo, org_id, plan, :any) do
              precheck_keys_unused(repo, org_id, plan)
            end
          end

          with {:ok, entries} <-
                 replay_or_write_manual_plan(
                   repo,
                   org_id,
                   pool,
                   plan,
                   {:prefix, prefix},
                   precheck,
                   now
                 ) do
            {:ok,
             %{
               org_id: org_id,
               org_billing_account_id: org_ba_id,
               pool_billing_account_id: pool.pool_billing_account_id,
               manual_ref_prefix: prefix,
               seats: seats,
               credits_per_month: hd(entries).credits,
               start_month: month_label(first_month),
               months: months,
               idempotent: hd(entries).idempotent,
               allocations: Enum.map(entries, &Map.put(&1, :month, month_label(&1.period_start)))
             }}
          end
        end
      end)
    end
  end

  def grant_monthly_manual_pool(_), do: {:error, :invalid_manual_pool_request}

  @doc """
  Voids the org's future manual months: `planned` manual allocations without a
  grant whose window starts after now. It selects them by `manual_ref_prefix`
  (only allocations of `grant_monthly_manual_pool/1`) or by `allocation_ids`
  (at most 100). It sets them to `revoked`. It never changes an allocation that
  is active, has a grant, or is already due (the due sweep issues it).

  Returns `voided` (every selected allocation now revoked without a grant,
  including those revoked by an earlier call), `preserved_active` (all other
  selected allocations), `newly_voided` (count changed by this call), and
  `unknown_allocation_ids` (requested ids that are not manual allocations of
  this org). A replay returns the same lists with `newly_voided: 0`.
  """
  @spec void_planned_manual_allocations(map()) :: {:ok, map()} | {:error, term()}
  def void_planned_manual_allocations(attrs) when is_map(attrs) do
    repo = attrs[:repo] || attrs["repo"] || default_repo()
    org_id = attrs[:org_id] || attrs["org_id"]
    prefix = attrs[:manual_ref_prefix] || attrs["manual_ref_prefix"]
    ids = attrs[:allocation_ids] || attrs["allocation_ids"]

    selector =
      cond do
        valid_prefix?(prefix) and is_nil(ids) ->
          {:prefix, prefix}

        is_nil(prefix) and is_list(ids) and ids != [] and length(ids) <= 100 and
            Enum.all?(ids, &(is_binary(&1) and &1 != "")) ->
          {:ids, Enum.uniq(ids)}

        true ->
          nil
      end

    cond do
      not (is_binary(org_id) and org_id != "") ->
        {:error, :invalid_org_id}

      is_nil(selector) ->
        {:error, :invalid_void_selector}

      true ->
        run_tx(repo, fn ->
          rows =
            case TeamWorkspacePools.pool_org_billing_account_id(repo, org_id) do
              nil ->
                []

              org_ba_id ->
                lock_account!(repo, org_ba_id)
                lock_account!(repo, TeamWorkspacePools.pool_billing_account_id(org_id))
                manual_allocations(repo, org_id, selector)
            end

          now = SystemsClock.utc_now()

          voidable =
            Enum.filter(rows, fn row ->
              row.status == "planned" and is_nil(row.grant_id) and
                DateTime.compare(row.period_start, now) == :gt
            end)

          if voidable != [] do
            Ecto.Adapters.SQL.query!(
              repo,
              """
              UPDATE team_workspace_pool_allocations
              SET status = 'revoked', updated_at = now()
              WHERE id = ANY($1::text[]) AND status = 'planned' AND grant_id IS NULL
              """,
              [Enum.map(voidable, & &1.id)]
            )
          end

          voidable_ids = MapSet.new(voidable, & &1.id)

          rows =
            Enum.map(rows, fn row ->
              row = if row.id in voidable_ids, do: %{row | status: "revoked"}, else: row

              %{
                allocation_id: row.id,
                window_id: row.window_id,
                payment_key: row.payment_key,
                month: month_label(row.period_start),
                period_start: row.period_start,
                period_end: row.period_end,
                credits: row.credits,
                status: row.status,
                grant_id: row.grant_id
              }
            end)

          {voided, other} =
            Enum.split_with(rows, &(&1.status == "revoked" and is_nil(&1.grant_id)))

          unknown =
            case selector do
              {:ids, requested} -> requested -- Enum.map(rows, & &1.allocation_id)
              _ -> []
            end

          {:ok,
           %{
             org_id: org_id,
             voided: voided,
             preserved_active: other,
             newly_voided: length(voidable),
             unknown_allocation_ids: unknown
           }}
        end)
    end
  end

  def void_planned_manual_allocations(_), do: {:error, :invalid_void_selector}

  # Lock order: org account -> pool account (module invariant). Resolves and
  # checks the org account, creates a given legacy account billing does not
  # know yet, and provisions the pool. `ensure_pool/3` moves a pool still on
  # the derived `ba_teams_<org>` placeholder to the org's `bridge-ba-*` account.
  defp lock_org_pool(repo, org_id, requested) do
    # The one decision the Comma Admin reads also make; the pool check after
    # `ensure_pool/3` below still guards a concurrent change.
    resolved =
      case TeamWorkspacePools.read_org_billing_account_decision(org_id, requested, repo: repo) do
        {:ok, account_id, :existing} -> {:ok, account_id}
        {:ok, account_id, :create_legacy_bridge} -> ensure_org_account(repo, org_id, account_id)
        {:error, _reason} = error -> error
      end

    with {:ok, org_ba_id} <- resolved do
      lock_account!(repo, org_ba_id)
      {:ok, pool} = TeamWorkspacePools.ensure_pool(org_id, org_ba_id, repo: repo)

      if pool.org_billing_account_id == org_ba_id do
        lock_account!(repo, pool.pool_billing_account_id)
        {:ok, org_ba_id, pool}
      else
        {:error, :org_billing_account_mismatch}
      end
    end
  end

  defp ensure_org_account(repo, org_id, account_id) do
    case BillingCore.Accounts.ensure_account(%{
           repo: repo,
           billing_account_id: account_id,
           surface: "bridge",
           product_owner_type: "organization",
           product_owner_id: org_id,
           enforce_product_owner_identity: true
         }) do
      :ok -> {:ok, account_id}
      {:error, _} -> {:error, :org_billing_account_mismatch}
    end
  end

  # A replay must match the stored slices exactly: keys, window bounds, and
  # the requested amount (`target_seats` for monthly grants, so a later
  # `credits_per_seat` change does not alter replay; `credits` for single
  # grants). A new request runs `precheck` and then writes every slice.
  defp replay_or_write_manual_plan(repo, org_id, pool, plan, selector, precheck, at) do
    case manual_allocations(repo, org_id, selector) do
      [] ->
        with :ok <- precheck.() do
          write_manual_plan(repo, org_id, pool, plan, at)
        end

      existing ->
        amount = if match?({:prefix, _}, selector), do: :target_seats, else: :credits
        identity = &slice_identity(&1, amount)

        if MapSet.new(existing, identity) == MapSet.new(plan, identity) and
             length(existing) == length(plan) do
          {:ok,
           Enum.map(existing, fn row ->
             %{
               allocation_id: row.id,
               window_id: row.window_id,
               pool_billing_account_id: pool.pool_billing_account_id,
               payment_key: row.payment_key,
               period_start: row.period_start,
               period_end: row.period_end,
               grant_id: row.grant_id,
               credits: row.credits,
               status: row.status,
               idempotent: true
             }
           end)}
        else
          {:error, :idempotency_conflict}
        end
    end
  end

  defp slice_identity(slice, amount) do
    {slice.payment_key, DateTime.to_unix(slice.period_start, :microsecond),
     DateTime.to_unix(slice.period_end, :microsecond), Map.fetch!(slice, amount)}
  end

  defp write_manual_plan(repo, org_id, pool, plan, at) do
    pool_id = pool.pool_billing_account_id

    result =
      Enum.reduce_while(plan, {:ok, []}, fn slice, {:ok, acc} ->
        case find_or_create_exact_window(
               repo,
               org_id,
               pool_id,
               nil,
               slice.window_index,
               slice.period_start,
               slice.period_end
             ) do
          {:ok, window} ->
            alloc_id = id("tpa")

            Ecto.Adapters.SQL.query!(
              repo,
              """
              INSERT INTO team_workspace_pool_allocations (
                id, org_id, pool_billing_account_id, window_id, cycle_id,
                provider, payment_key, invoice_id, grant_id, target_seats,
                delta_credits, status, disputes, refunded, inserted_at, updated_at
              ) VALUES (
                $1, $2, $3, $4, NULL,
                'manual', $5, NULL, NULL, $6,
                $7, 'planned', '{}'::jsonb, false, now(), now()
              )
              """,
              [
                alloc_id,
                org_id,
                pool_id,
                window.id,
                slice.payment_key,
                slice.target_seats,
                slice.credits
              ]
            )

            due? = DateTime.compare(window.period_start, at) != :gt

            {grant_id, status} =
              cond do
                due? and slice.credits > 0 ->
                  grant =
                    issue_pool_grant!(
                      repo,
                      org_id,
                      pool_id,
                      window,
                      alloc_id,
                      nil,
                      "manual",
                      slice.payment_key,
                      nil,
                      slice.credits,
                      at
                    )

                  Ecto.Adapters.SQL.query!(
                    repo,
                    """
                    UPDATE team_workspace_pool_allocations
                    SET grant_id = $2, status = 'active', updated_at = now()
                    WHERE id = $1
                    """,
                    [alloc_id, grant.id]
                  )

                  {grant.id, "active"}

                # A due slice with nothing to issue is settled now, as the due
                # sweep would settle it, so no due `planned` row is left.
                due? ->
                  Ecto.Adapters.SQL.query!(
                    repo,
                    "UPDATE team_workspace_pool_allocations SET status = 'active', updated_at = now() WHERE id = $1",
                    [alloc_id]
                  )

                  {nil, "active"}

                true ->
                  {nil, "planned"}
              end

            entry = %{
              allocation_id: alloc_id,
              window_id: window.id,
              pool_billing_account_id: pool_id,
              payment_key: slice.payment_key,
              period_start: window.period_start,
              period_end: window.period_end,
              grant_id: grant_id,
              credits: slice.credits,
              status: status,
              idempotent: false
            }

            {:cont, {:ok, [entry | acc]}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)

    with {:ok, entries_rev} <- result do
      entries = Enum.reverse(entries_rev)

      if Enum.any?(entries, &(&1.status == "active")) do
        recompute_pool_balance!(repo, pool_id, SystemsClock.utc_now())
      end

      {:ok, entries}
    end
  end

  # Manual allocations of one org, locked, in window order. `{:keys, k}` selects
  # `grant_manual_pool/1` allocations (`target_seats = 0`); `{:prefix, p}`
  # selects exactly the monthly allocations `"<p>:YYYY-MM"` (`target_seats > 0`).
  defp manual_allocations(repo, org_id, selector) do
    {filter, param} =
      case selector do
        {:keys, keys} ->
          {"a.target_seats = 0 AND a.payment_key = ANY($2::text[])", keys}

        {:ids, ids} ->
          {"a.id = ANY($2::text[])", ids}

        {:prefix, prefix} ->
          {"a.target_seats > 0 AND left(a.payment_key, char_length($2)) = $2 " <>
             "AND substr(a.payment_key, char_length($2) + 1) ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'",
           prefix <> ":"}
      end

    Ecto.Adapters.SQL.query!(
      repo,
      """
      SELECT a.id, a.window_id, a.payment_key, a.delta_credits, a.target_seats, a.status,
             a.grant_id, w.period_start, w.period_end
      FROM team_workspace_pool_allocations a
      JOIN team_workspace_pool_windows w ON w.id = a.window_id
      WHERE a.org_id = $1 AND a.provider = 'manual' AND #{filter}
      ORDER BY w.period_start ASC, a.id ASC
      FOR UPDATE OF a
      """,
      [org_id, param]
    ).rows
    |> Enum.map(fn [id, window_id, payment_key, delta, seats, status, grant_id, p_start, p_end] ->
      %{
        id: id,
        window_id: window_id,
        payment_key: payment_key,
        credits: to_int(delta),
        target_seats: seats,
        status: status,
        grant_id: grant_id,
        period_start: p_start,
        period_end: p_end
      }
    end)
  end

  # `:any` rejects a slice whose exact window has any planned, active, or
  # suspended allocation; `:monthly_manual` only one from
  # `grant_monthly_manual_pool/1`.
  defp precheck_slices_unfunded(repo, org_id, plan, scope) do
    scope_sql =
      case scope do
        :any -> ""
        :monthly_manual -> "AND a.provider = 'manual' AND a.target_seats > 0"
      end

    funded? =
      Enum.any?(plan, fn %{period_start: w_start, period_end: w_end} ->
        Ecto.Adapters.SQL.query!(
          repo,
          """
          SELECT 1
          FROM team_workspace_pool_windows w
          JOIN team_workspace_pool_allocations a ON a.window_id = w.id
          WHERE w.org_id = $1 AND w.period_start = $2 AND w.period_end = $3
            AND a.status IN ('planned', 'active', 'suspended') #{scope_sql}
          LIMIT 1
          """,
          [org_id, w_start, w_end]
        ).rows != []
      end)

    if funded?, do: {:error, :month_already_funded}, else: :ok
  end

  # A manual key is unique per window; a revoked allocation of the other entry
  # point can still hold it.
  defp precheck_keys_unused(repo, org_id, plan) do
    used? =
      Enum.any?(plan, fn slice ->
        Ecto.Adapters.SQL.query!(
          repo,
          """
          SELECT 1
          FROM team_workspace_pool_windows w
          JOIN team_workspace_pool_allocations a ON a.window_id = w.id
          WHERE w.org_id = $1 AND w.period_start = $2 AND w.period_end = $3
            AND a.provider = 'manual' AND a.payment_key = $4
          LIMIT 1
          """,
          [org_id, slice.period_start, slice.period_end, slice.payment_key]
        ).rows != []
      end)

    if used?, do: {:error, :idempotency_conflict}, else: :ok
  end

  defp ensure_no_paid_coverage(repo, org_ba_id, now) do
    case BillingCore.TeamsAccess.coverage_in_repo(repo, org_ba_id, now) do
      {:ok, coverage} ->
        if BillingCore.TeamsAccess.blocks_manual_grant?(coverage),
          do: {:error, :org_has_paid_coverage},
          else: :ok

      {:error, :billing_account_not_found} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp start_month_in_range(%Date{} = first_month, now) do
    current = now |> DateTime.to_date() |> Date.beginning_of_month()

    cond do
      Date.compare(first_month, current) == :lt ->
        {:error, :start_month_in_past}

      Date.compare(first_month, add_months(current, @monthly_max_lead_months)) == :gt ->
        {:error, :start_month_too_far}

      true ->
        :ok
    end
  end

  defp positive_credits_per_seat(%{credits_per_seat: cps}) when is_integer(cps) and cps > 0,
    do: :ok

  defp positive_credits_per_seat(_), do: {:error, :invalid_credits_per_seat}

  defp monthly_plan(%Date{} = first_month, months, prefix, seats, credits) do
    Enum.map(0..(months - 1), fn idx ->
      month_start = add_months(first_month, idx)

      %{
        window_index: idx,
        period_start: DateTime.new!(month_start, ~T[00:00:00], "Etc/UTC"),
        period_end: DateTime.new!(add_months(month_start, 1), ~T[00:00:00], "Etc/UTC"),
        payment_key: prefix <> ":" <> month_label(month_start),
        target_seats: seats,
        credits: credits
      }
    end)
  end

  defp add_months(%Date{year: y, month: m}, n) do
    total = y * 12 + (m - 1) + n
    Date.new!(div(total, 12), rem(total, 12) + 1, 1)
  end

  defp month_label(%{year: y, month: m}),
    do:
      "#{String.pad_leading(Integer.to_string(y), 4, "0")}-#{String.pad_leading(Integer.to_string(m), 2, "0")}"

  defp validate_monthly_args(org_id, seats, start_month, months, prefix) do
    cond do
      not (is_binary(org_id) and org_id != "") ->
        {:error, :invalid_org_id}

      not (is_integer(seats) and seats in 1..@monthly_max_seats) ->
        {:error, :invalid_seats}

      not (is_integer(months) and months in 1..@monthly_max_months) ->
        {:error, :invalid_months}

      not valid_prefix?(prefix) ->
        {:error, :invalid_manual_ref_prefix}

      true ->
        with true <- is_binary(start_month),
             [_, y, m] <- Regex.run(~r/\A(\d{4})-(\d{2})\z/, start_month),
             {:ok, date} <- Date.new(String.to_integer(y), String.to_integer(m), 1) do
          {:ok, date}
        else
          _ -> {:error, :invalid_start_month}
        end
    end
  end

  defp valid_prefix?(prefix),
    do:
      is_binary(prefix) and String.trim(prefix) == prefix and prefix != "" and
        byte_size(prefix) <= 200

  @doc """
  Applies a refund or dispute payment-rights transition to all pool allocations
  for `(org_id, provider, payment_key)` inside the caller's transaction.

  Assumes caller already locked `ba_teams_<org>` -> `billing_subscriptions` ->
  `billing_subscription_cycles`. This function locks `ba_team_pool_<org>`, then
  pre-locks all involved pool `credit_grants` in
  `(expires_at ASC NULLS LAST, priority ASC, id ASC)` order before mutating.
  """
  @spec apply_payment_rights_in_tx(
          Ecto.Repo.t(),
          String.t(),
          String.t(),
          String.t(),
          map(),
          String.t(),
          DateTime.t()
        ) :: :ok
  def apply_payment_rights_in_tx(
        repo,
        org_id,
        provider,
        payment_key,
        action,
        event_id,
        %DateTime{} = now
      ) do
    pool_id = TeamWorkspacePools.pool_billing_account_id(org_id)

    case Ecto.Adapters.SQL.query!(
           repo,
           "SELECT id FROM billing_accounts WHERE id = $1 FOR NO KEY UPDATE",
           [pool_id]
         ).rows do
      [] ->
        :ok

      [[_]] ->
        allocs =
          Ecto.Adapters.SQL.query!(
            repo,
            """
            SELECT a.id, a.window_id, a.cycle_id, a.provider, a.payment_key, a.invoice_id,
                   a.grant_id, a.delta_credits, a.status, a.disputes, a.refunded,
                   w.period_start, w.period_end
            FROM team_workspace_pool_allocations a
            JOIN team_workspace_pool_windows w ON w.id = a.window_id
            WHERE a.org_id = $1 AND a.provider = $2 AND a.payment_key = $3
            ORDER BY a.id ASC
            FOR UPDATE OF a
            """,
            [org_id, provider, payment_key]
          ).rows

        affected_window_ids =
          allocs
          |> Enum.map(&Enum.at(&1, 1))
          |> Enum.uniq()

        # Pre-lock ALL pool credit_grants referenced by ANY allocation on the
        # affected windows (both target allocations and surviving sibling
        # allocations that may be topped up) in global deterministic order.
        if affected_window_ids != [] do
          Ecto.Adapters.SQL.query!(
            repo,
            """
            SELECT g.id
            FROM credit_grants g
            WHERE g.billing_account_id = $1
              AND g.id IN (
                SELECT a.grant_id
                FROM team_workspace_pool_allocations a
                WHERE a.window_id = ANY($2::text[])
                  AND a.grant_id IS NOT NULL
              )
            ORDER BY g.expires_at ASC NULLS LAST, g.priority ASC, g.id ASC
            FOR UPDATE
            """,
            [pool_id, affected_window_ids]
          )
        end

        reconcile_window_ids =
          Enum.reduce(allocs, [], fn [
                                       alloc_id,
                                       window_id,
                                       cycle_id,
                                       alloc_provider,
                                       p_key,
                                       invoice_id,
                                       grant_id,
                                       delta_credits,
                                       status,
                                       raw_disputes,
                                       refunded,
                                       w_start,
                                       w_end
                                     ],
                                     reconcile_acc ->
            disputes = Metadata.object(raw_disputes)

            disputes =
              if action.type == :dispute do
                Map.put(disputes, action.id, action.status)
              else
                disputes
              end

            already_revoked? = refunded == true or status == "revoked"

            should_revoke? =
              already_revoked? or
                (action.type == :refund and action.full == true) or
                "lost" in Map.values(disputes)

            has_open_dispute? =
              Enum.any?(Map.values(disputes), &(&1 not in ["won", "warning_closed"]))

            cond do
              should_revoke? ->
                if is_binary(grant_id) and not already_revoked? do
                  revoke_pool_grant!(repo, pool_id, grant_id, to_int(delta_credits), event_id)
                end

                Ecto.Adapters.SQL.query!(
                  repo,
                  """
                  UPDATE team_workspace_pool_allocations
                  SET status = 'revoked', refunded = true, disputes = $2, updated_at = now()
                  WHERE id = $1
                  """,
                  [alloc_id, disputes]
                )

                if already_revoked?, do: reconcile_acc, else: [window_id | reconcile_acc]

              has_open_dispute? ->
                if is_binary(grant_id) do
                  Ecto.Adapters.SQL.query!(
                    repo,
                    """
                    UPDATE credit_grants
                    SET status = 'suspended', updated_at = now()
                    WHERE id = $1 AND billing_account_id = $2 AND status = 'active'
                    """,
                    [grant_id, pool_id]
                  )
                end

                Ecto.Adapters.SQL.query!(
                  repo,
                  """
                  UPDATE team_workspace_pool_allocations
                  SET status = 'suspended', disputes = $2, updated_at = now()
                  WHERE id = $1
                  """,
                  [alloc_id, disputes]
                )

                [window_id | reconcile_acc]

              action.type == :refund ->
                # Partial refund preserves credits and allocation status.
                Ecto.Adapters.SQL.query!(
                  repo,
                  """
                  UPDATE team_workspace_pool_allocations
                  SET disputes = $2, updated_at = now()
                  WHERE id = $1
                  """,
                  [alloc_id, disputes]
                )

                reconcile_acc

              true ->
                # All disputes won / warning_closed, and not refunded.
                restore_allocation!(
                  repo,
                  org_id,
                  pool_id,
                  %{
                    id: alloc_id,
                    window_id: window_id,
                    cycle_id: cycle_id,
                    provider: alloc_provider,
                    payment_key: p_key,
                    invoice_id: invoice_id,
                    grant_id: grant_id,
                    delta_credits: to_int(delta_credits),
                    status: status,
                    disputes: disputes
                  },
                  %{id: window_id, period_start: w_start, period_end: w_end},
                  now,
                  event_id
                )

                [window_id | reconcile_acc]
            end
          end)

        reconcile_window_ids
        |> Enum.uniq()
        |> Enum.each(fn window_id ->
          reconcile_window_entitlements!(repo, org_id, pool_id, window_id, now, event_id)
        end)

        recompute_pool_balance!(repo, pool_id, SystemsClock.utc_now())
        :ok
    end
  end

  @doc """
  Reconciles the windows of `grant_ids` after a media job released its holds on
  them. `reconcile_window_entitlements!/6` marked those grants: it counted the
  holds as spent (inactive grants) or could not trim them (active grants).
  The caller owns the pool's account lock and projects the balance.
  """
  def reconcile_released_holds!(repo, pool_id, grant_ids, event_id, %DateTime{} = now) do
    rows =
      Ecto.Adapters.SQL.query!(
        repo,
        """
        SELECT a.id, a.org_id, a.provider, a.grant_id, a.delta_credits, a.status,
               w.id, w.period_start, w.period_end
        FROM team_workspace_pool_allocations a
        JOIN team_workspace_pool_windows w ON w.id = a.window_id
        WHERE a.pool_billing_account_id = $1 AND a.grant_id = ANY($2::text[])
        ORDER BY a.id ASC
        FOR UPDATE OF a
        """,
        [pool_id, grant_ids]
      ).rows

    for [id, org_id, provider, grant_id, delta, "active", window_id, w_start, w_end] <- rows do
      alloc = %{id: id, provider: provider, grant_id: grant_id, delta_credits: to_int(delta)}
      window = %{id: window_id, period_start: w_start, period_end: w_end}
      delta = trim_to_window!(repo, org_id, pool_id, alloc, window, now, event_id)

      Ecto.Adapters.SQL.query!(
        repo,
        "UPDATE team_workspace_pool_allocations SET delta_credits = $2, updated_at = now() WHERE id = $1",
        [id, delta]
      )
    end

    rows
    |> Enum.map(fn row -> {Enum.at(row, 1), Enum.at(row, 6)} end)
    |> Enum.uniq()
    |> Enum.each(fn {org_id, window_id} ->
      reconcile_window_entitlements!(repo, org_id, pool_id, window_id, now, event_id)
    end)
  end

  @doc false
  defdelegate recompute_pool_balance!(repo, pool_id, now), to: TeamWorkspacePools

  defp materialize_due_allocation(repo, org_id, alloc_id, now) do
    org_ba_id = pool_org_account_id(repo, org_id)
    pool_id = TeamWorkspacePools.pool_billing_account_id(org_id)

    repo.transaction(fn ->
      # Lock order: ba_teams_<org> -> subscriptions -> cycles -> ba_team_pool_<org> -> allocations/grants
      lock_account!(repo, org_ba_id)

      cycle_id =
        case Ecto.Adapters.SQL.query!(
               repo,
               "SELECT cycle_id FROM team_workspace_pool_allocations WHERE id = $1",
               [alloc_id]
             ).rows do
          [[cid]] -> cid
          _ -> nil
        end

      if is_binary(cycle_id) do
        case Ecto.Adapters.SQL.query!(
               repo,
               "SELECT subscription_id FROM billing_subscription_cycles WHERE id = $1",
               [cycle_id]
             ).rows do
          [[sub_id]] ->
            Ecto.Adapters.SQL.query!(
              repo,
              "SELECT id FROM billing_subscriptions WHERE id = $1 FOR UPDATE",
              [sub_id]
            )

            Ecto.Adapters.SQL.query!(
              repo,
              "SELECT id FROM billing_subscription_cycles WHERE id = $1 FOR UPDATE",
              [cycle_id]
            )

          [] ->
            :ok
        end
      end

      lock_account!(repo, pool_id)

      case Ecto.Adapters.SQL.query!(
             repo,
             """
             SELECT a.id, a.org_id, a.pool_billing_account_id, a.window_id, a.cycle_id,
                    a.provider, a.payment_key, a.invoice_id, a.grant_id, a.delta_credits,
                    a.status, a.refunded, a.disputes, w.period_start, w.period_end,
                    c.period_start
             FROM team_workspace_pool_allocations a
             JOIN team_workspace_pool_windows w ON w.id = a.window_id
             LEFT JOIN billing_subscription_cycles c ON c.id = a.cycle_id
             WHERE a.id = $1
             FOR UPDATE OF a
             """,
             [alloc_id]
           ).rows do
        [
          [
            id,
            r_org_id,
            r_pool_id,
            window_id,
            r_cycle_id,
            provider,
            payment_key,
            invoice_id,
            nil,
            delta_credits,
            "planned",
            refunded,
            raw_disputes,
            w_start,
            w_end,
            _c_start
          ]
        ] ->
          effective_start =
            allocation_effective_start(repo, w_start, r_cycle_id, invoice_id, payment_key)

          if DateTime.compare(effective_start, now) == :gt do
            :not_due
          else
            disputes = Metadata.object(raw_disputes)

            source_verdict =
              verify_allocation_source(
                repo,
                provider,
                r_cycle_id,
                invoice_id,
                payment_key,
                w_start,
                refunded,
                disputes
              )

            case source_verdict do
              :revoked ->
                Ecto.Adapters.SQL.query!(
                  repo,
                  "UPDATE team_workspace_pool_allocations SET status = 'revoked', refunded = true, updated_at = now() WHERE id = $1",
                  [id]
                )

                reconcile_window_entitlements!(
                  repo,
                  r_org_id,
                  r_pool_id,
                  window_id,
                  now,
                  "materialize_revoke:" <> id
                )

                recompute_pool_balance!(repo, r_pool_id, SystemsClock.utc_now())
                :revoked

              :suspended ->
                Ecto.Adapters.SQL.query!(
                  repo,
                  "UPDATE team_workspace_pool_allocations SET status = 'suspended', updated_at = now() WHERE id = $1",
                  [id]
                )

                reconcile_window_entitlements!(
                  repo,
                  r_org_id,
                  r_pool_id,
                  window_id,
                  now,
                  "materialize_suspend:" <> id
                )

                recompute_pool_balance!(repo, r_pool_id, SystemsClock.utc_now())
                :suspended

              :valid ->
                delta = to_int(delta_credits)

                if delta > 0 do
                  grant =
                    issue_pool_grant!(
                      repo,
                      r_org_id,
                      r_pool_id,
                      %{id: window_id, period_start: effective_start, period_end: w_end},
                      id,
                      r_cycle_id,
                      provider,
                      payment_key,
                      invoice_id,
                      delta,
                      now
                    )

                  Ecto.Adapters.SQL.query!(
                    repo,
                    """
                    UPDATE team_workspace_pool_allocations
                    SET grant_id = $2, status = 'active', updated_at = now()
                    WHERE id = $1
                    """,
                    [id, grant.id]
                  )

                  recompute_pool_balance!(repo, r_pool_id, SystemsClock.utc_now())
                  :issued
                else
                  Ecto.Adapters.SQL.query!(
                    repo,
                    "UPDATE team_workspace_pool_allocations SET status = 'active', updated_at = now() WHERE id = $1",
                    [id]
                  )

                  :noop_zero
                end
            end
          end

        _ ->
          :already_handled
      end
    end)
  end

  defp verify_allocation_source(
         _repo,
         _provider,
         _cycle_id,
         _invoice_id,
         _payment_key,
         _w_start,
         true,
         _disputes
       ),
       do: :revoked

  defp verify_allocation_source(
         repo,
         provider,
         cycle_id,
         invoice_id,
         payment_key,
         w_start,
         false,
         disputes
       ) do
    cond do
      "lost" in Map.values(disputes) ->
        :revoked

      Enum.any?(Map.values(disputes), &(&1 not in ["won", "warning_closed"])) ->
        :suspended

      provider == "manual" or is_nil(cycle_id) ->
        :valid

      true ->
        case Ecto.Adapters.SQL.query!(
               repo,
               "SELECT status, period_end, source_metadata FROM billing_subscription_cycles WHERE id = $1",
               [cycle_id]
             ).rows do
          [["replaced", _p_end, _]] ->
            :revoked

          [[_status, cycle_end, raw_meta]] ->
            if DateTime.compare(w_start, cycle_end) != :lt do
              :revoked
            else
              sources = Metadata.object(raw_meta)["payment_sources"] || %{}
              source = find_matching_cycle_source(sources, invoice_id, payment_key)

              case source do
                %{"state" => "paid"} -> :valid
                %{"state" => "disputed"} -> :suspended
                %{"state" => "refunded"} -> :revoked
                _ -> :revoked
              end
            end

          [] ->
            :revoked
        end
    end
  end

  defp find_matching_cycle_source(sources, invoice_id, payment_key) do
    case Map.get(sources, invoice_id) do
      %{} = src ->
        src

      nil ->
        sources
        |> Enum.find_value(fn {inv, src} ->
          {_prov, key} = payment_identity(inv, src)
          if key == payment_key, do: src, else: nil
        end)
    end
  end

  defp sync_window_sources!(
         repo,
         org_id,
         pool,
         cycle_id,
         window,
         cycle_paid_sources,
         all_window_paid_sources,
         now
       ) do
    # First prune any stale `planned` allocations belonging to replaced/revoked/
    # refunded/disputed cycles so they cannot occupy window entitlement.
    prune_stale_planned_allocations!(repo, window.id, window.period_start)

    existing_allocs =
      Ecto.Adapters.SQL.query!(
        repo,
        """
        SELECT a.id, a.cycle_id, a.provider, a.payment_key, a.invoice_id, a.grant_id,
               a.target_seats, a.delta_credits, a.status, c.period_start
        FROM team_workspace_pool_allocations a
        LEFT JOIN billing_subscription_cycles c ON c.id = a.cycle_id
        WHERE a.window_id = $1
        ORDER BY a.id ASC
        FOR UPDATE OF a
        """,
        [window.id]
      ).rows

    existing_by_key =
      Map.new(existing_allocs, fn [id, cid, prov, pkey, inv, gid, seats, delta, status, _cs] ->
        {{prov, pkey},
         %{
           id: id,
           cycle_id: cid,
           provider: prov,
           payment_key: pkey,
           invoice_id: inv,
           grant_id: gid,
           target_seats: to_int(seats),
           delta_credits: to_int(delta),
           status: status
         }}
      end)

    total_entitled =
      compute_window_entitlement(
        all_window_paid_sources,
        window.period_start,
        window.period_end,
        pool.credits_per_seat
      )

    # Reuse consumed-aware accounting so late-arriving base payments never
    # double-grant credits already consumed from a disputed/revoked sibling.
    {window_consumed, active_remaining, planned_total} =
      window_paid_accounting(repo, pool.pool_billing_account_id, window.id, nil)

    target_remaining = max(total_entitled - window_consumed, 0)
    remaining_entitlement = max(target_remaining - (active_remaining + planned_total), 0)

    new_sources =
      Enum.reject(cycle_paid_sources, fn src ->
        Map.has_key?(existing_by_key, {src.provider, src.payment_key})
      end)

    Enum.reduce(new_sources, remaining_entitlement, fn src, rem_delta ->
      alloc_id = id("tpa")

      src_single_max =
        compute_window_entitlement(
          [src],
          window.period_start,
          window.period_end,
          pool.credits_per_seat
        )

      delta = min(rem_delta, src_single_max)

      Ecto.Adapters.SQL.query!(
        repo,
        """
        INSERT INTO team_workspace_pool_allocations (
          id, org_id, pool_billing_account_id, window_id, cycle_id,
          provider, payment_key, invoice_id, grant_id, target_seats,
          delta_credits, status, disputes, refunded, inserted_at, updated_at
        ) VALUES (
          $1, $2, $3, $4, $5,
          $6, $7, $8, NULL, $9,
          $10, 'planned', '{}'::jsonb, false, now(), now()
        )
        ON CONFLICT (provider, payment_key, window_id) DO NOTHING
        """,
        [
          alloc_id,
          org_id,
          pool.pool_billing_account_id,
          window.id,
          cycle_id,
          src.provider,
          src.payment_key,
          src.invoice_id,
          src.target_seats,
          delta
        ]
      )

      effective_start =
        effective_start_dt(window.period_start, [src.cycle_start, src.coverage_start])

      if DateTime.compare(effective_start, now) != :gt do
        maybe_issue_alloc_in_tx!(
          repo,
          org_id,
          pool.pool_billing_account_id,
          %{window | period_start: effective_start},
          alloc_id,
          cycle_id,
          src.provider,
          src.payment_key,
          src.invoice_id,
          delta,
          now
        )
      end

      max(rem_delta - delta, 0)
    end)

    # Also issue any previously `planned` allocations on this window that are now due,
    # using each row's own `alloc_cycle_id` and 3-way `effective_start = max(w_start, cycle_start, coverage_start)`.
    Enum.each(existing_allocs, fn [
                                    alloc_id,
                                    alloc_cycle_id,
                                    prov,
                                    pkey,
                                    inv,
                                    gid,
                                    _seats,
                                    delta,
                                    status,
                                    _alloc_c_start
                                  ] ->
      if status == "planned" and is_nil(gid) and prov != "manual" do
        effective_start =
          allocation_effective_start(repo, window.period_start, alloc_cycle_id, inv, pkey)

        if DateTime.compare(effective_start, now) != :gt do
          if cycle_active_for_window?(repo, alloc_cycle_id, window.period_start) do
            maybe_issue_alloc_in_tx!(
              repo,
              org_id,
              pool.pool_billing_account_id,
              %{window | period_start: effective_start},
              alloc_id,
              alloc_cycle_id,
              prov,
              pkey,
              inv,
              to_int(delta),
              now
            )
          else
            Ecto.Adapters.SQL.query!(
              repo,
              "UPDATE team_workspace_pool_allocations SET status = 'revoked', updated_at = now() WHERE id = $1",
              [alloc_id]
            )
          end
        end
      end
    end)
  end

  defp cycle_active_for_window?(_repo, nil, _w_start), do: true

  defp cycle_active_for_window?(repo, cycle_id, w_start) do
    case Ecto.Adapters.SQL.query!(
           repo,
           "SELECT status, period_end FROM billing_subscription_cycles WHERE id = $1",
           [cycle_id]
         ).rows do
      [[status, cycle_end]] ->
        status != "replaced" and DateTime.compare(w_start, cycle_end) == :lt

      [] ->
        false
    end
  end

  defp maybe_issue_alloc_in_tx!(
         repo,
         org_id,
         pool_id,
         window,
         alloc_id,
         cycle_id,
         provider,
         payment_key,
         invoice_id,
         delta_credits,
         now
       ) do
    if delta_credits > 0 do
      grant =
        issue_pool_grant!(
          repo,
          org_id,
          pool_id,
          window,
          alloc_id,
          cycle_id,
          provider,
          payment_key,
          invoice_id,
          delta_credits,
          now
        )

      Ecto.Adapters.SQL.query!(
        repo,
        """
        UPDATE team_workspace_pool_allocations
        SET grant_id = $2, status = 'active', updated_at = now()
        WHERE id = $1 AND grant_id IS NULL
        """,
        [alloc_id, grant.id]
      )
    else
      Ecto.Adapters.SQL.query!(
        repo,
        """
        UPDATE team_workspace_pool_allocations
        SET status = 'active', updated_at = now()
        WHERE id = $1 AND status = 'planned'
        """,
        [alloc_id]
      )
    end
  end

  defp prune_stale_planned_allocations!(repo, window_id, w_start) do
    planned_rows =
      Ecto.Adapters.SQL.query!(
        repo,
        """
        SELECT id, cycle_id, provider, payment_key, invoice_id, refunded, disputes
        FROM team_workspace_pool_allocations
        WHERE window_id = $1
          AND provider <> 'manual'
          AND status = 'planned'
        ORDER BY id ASC
        FOR UPDATE
        """,
        [window_id]
      ).rows

    Enum.each(planned_rows, fn [alloc_id, cid, prov, pkey, inv, refunded, raw_disputes] ->
      disputes = Metadata.object(raw_disputes)

      case verify_allocation_source(repo, prov, cid, inv, pkey, w_start, refunded, disputes) do
        :revoked ->
          Ecto.Adapters.SQL.query!(
            repo,
            "UPDATE team_workspace_pool_allocations SET status = 'revoked', updated_at = now() WHERE id = $1",
            [alloc_id]
          )

        :suspended ->
          Ecto.Adapters.SQL.query!(
            repo,
            "UPDATE team_workspace_pool_allocations SET status = 'suspended', updated_at = now() WHERE id = $1",
            [alloc_id]
          )

        :valid ->
          :ok
      end
    end)

    :ok
  end

  defp reconcile_window_entitlements!(
         repo,
         org_id,
         pool_id,
         window_id,
         now,
         event_id
       ) do
    org_ba_id = pool_org_account_id(repo, org_id)

    with [[w_start, w_end]] <-
           Ecto.Adapters.SQL.query!(
             repo,
             "SELECT period_start, period_end FROM team_workspace_pool_windows WHERE id = $1",
             [window_id]
           ).rows,
         [[credits_per_seat]] <-
           Ecto.Adapters.SQL.query!(
             repo,
             "SELECT credits_per_seat FROM team_workspace_pools WHERE org_id = $1",
             [org_id]
           ).rows do
      prune_stale_planned_allocations!(repo, window_id, w_start)

      cps = to_int(credits_per_seat)
      paid_sources = collect_org_paid_sources_for_window(repo, org_ba_id, w_start, w_end)
      sources_by_key = Map.new(paid_sources, &{{&1.provider, &1.payment_key}, &1})
      entitled = compute_window_entitlement(paid_sources, w_start, w_end, cps)

      # Only count active/planned paid allocations (exclude manual and suspended).
      remaining_paid_allocs =
        Ecto.Adapters.SQL.query!(
          repo,
          """
          SELECT id, cycle_id, provider, payment_key, invoice_id, grant_id, delta_credits, status
          FROM team_workspace_pool_allocations
          WHERE window_id = $1
            AND provider <> 'manual'
            AND status IN ('planned', 'active')
          ORDER BY id ASC
          FOR UPDATE
          """,
          [window_id]
        ).rows

      # Consumed-aware conservation invariant:
      # `window_consumed + active_remaining + planned_total <= entitled`.
      # `window_consumed` counts actual member debits across ALL non-manual
      # grants on this window (active, suspended, and revoked).
      {window_consumed, active_remaining, planned_total} =
        window_paid_accounting(repo, pool_id, window_id, nil)

      # The end of a media job changes what is counted here.
      Ecto.Adapters.SQL.query!(
        repo,
        """
        UPDATE credit_grants g
        SET metadata = COALESCE(g.metadata, '{}'::jsonb) || '{"reconcile_on_release": true}'::jsonb
        FROM team_workspace_pool_allocations a
        WHERE a.window_id = $1 AND a.provider <> 'manual'
          AND g.id = a.grant_id AND g.billing_account_id = $2 AND g.held_credits > 0
        """,
        [window_id, pool_id]
      )

      target_remaining = max(entitled - window_consumed, 0)
      shortfall = max(target_remaining - (active_remaining + planned_total), 0)

      if shortfall > 0 do
        Enum.reduce(remaining_paid_allocs, shortfall, fn
          _row, 0 ->
            0

          [alloc_id, cycle_id, prov, pkey, inv, gid, old_delta_raw, st], rem_shortfall ->
            old_delta = to_int(old_delta_raw)

            src_cap =
              case Map.get(sources_by_key, {prov, pkey}) do
                nil -> 0
                src -> compute_window_entitlement([src], w_start, w_end, cps)
              end

            room = max(src_cap - old_delta, 0)
            add = min(rem_shortfall, room)

            if add > 0 do
              new_delta = old_delta + add

              Ecto.Adapters.SQL.query!(
                repo,
                "UPDATE team_workspace_pool_allocations SET delta_credits = $2, updated_at = now() WHERE id = $1",
                [alloc_id, new_delta]
              )

              effective_start =
                allocation_effective_start(
                  repo,
                  w_start,
                  cycle_id,
                  inv,
                  pkey,
                  Map.get(sources_by_key, {prov, pkey})
                )

              cond do
                is_binary(gid) ->
                  topup_existing_pool_grant!(
                    repo,
                    pool_id,
                    gid,
                    alloc_id,
                    add,
                    new_delta,
                    now,
                    event_id
                  )

                DateTime.compare(effective_start, now) != :gt and
                  DateTime.compare(w_end, now) == :gt and
                    st in ["planned", "active"] ->
                  maybe_issue_alloc_in_tx!(
                    repo,
                    org_id,
                    pool_id,
                    %{id: window_id, period_start: effective_start, period_end: w_end},
                    alloc_id,
                    cycle_id,
                    prov,
                    pkey,
                    inv,
                    new_delta,
                    now
                  )

                true ->
                  :ok
              end

              rem_shortfall - add
            else
              rem_shortfall
            end
        end)
      end
    else
      _ -> :ok
    end
  end

  defp topup_existing_pool_grant!(
         repo,
         pool_id,
         grant_id,
         alloc_id,
         add_delta,
         new_delta,
         now,
         event_id
       ) do
    idem_key = "team_pool:topup:#{alloc_id}:#{event_id}:#{new_delta}"

    already_applied? =
      Ecto.Adapters.SQL.query!(
        repo,
        """
        SELECT 1
        FROM credit_grant_events
        WHERE billing_account_id = $1 AND idempotency_key = $2
        LIMIT 1
        """,
        [pool_id, idem_key]
      ).rows != []

    unless already_applied? do
      Ecto.Adapters.SQL.query!(
        repo,
        """
        INSERT INTO credit_grant_events (
          id, billing_account_id, credit_grant_id, event_type, source_type,
          source_id, source_event_id, idempotency_key, credits_delta,
          snapshot, inserted_at
        ) VALUES (
          $1, $2, $3, 'adjusted', 'team_workspace_pool_reconcile',
          $4, $4, $5, $6, $7, $8
        )
        """,
        [
          id("grant_event"),
          pool_id,
          grant_id,
          alloc_id,
          idem_key,
          add_delta,
          %{add_delta: add_delta, new_delta: new_delta, reason: "reconcile_after_revoke"},
          now
        ]
      )

      Ecto.Adapters.SQL.query!(
        repo,
        """
        UPDATE credit_grants
        SET original_credits = original_credits + $3,
            remaining_credits = remaining_credits + $3,
            updated_at = now()
        WHERE id = $1 AND billing_account_id = $2
        """,
        [grant_id, pool_id, add_delta]
      )
    end

    :ok
  end

  defp restore_allocation!(repo, org_id, pool_id, alloc, window, now, event_id) do
    cycle_valid? = cycle_active_for_window?(repo, alloc.cycle_id, window.period_start)

    # Cap the restored allocation so total paid allocations on this window
    # never exceed the window's true `entitled` credits (e.g. if a sibling base
    # payment was topped up while this payment was in dispute).
    capped_delta = trim_to_window!(repo, org_id, pool_id, alloc, window, now, event_id)

    cond do
      is_binary(alloc.grant_id) ->
        [[_remaining, expires_at, g_status]] =
          Ecto.Adapters.SQL.query!(
            repo,
            """
            SELECT remaining_credits, expires_at, status
            FROM credit_grants
            WHERE id = $1 AND billing_account_id = $2
            FOR UPDATE
            """,
            [alloc.grant_id, pool_id]
          ).rows

        # Unexpired grant restores to `active` even when `remaining_credits == 0`.
        next_grant_status =
          if g_status in ["active", "suspended"] and
               (is_nil(expires_at) or DateTime.compare(expires_at, now) == :gt) do
            "active"
          else
            if g_status == "suspended", do: "expired", else: g_status
          end

        Ecto.Adapters.SQL.query!(
          repo,
          """
          UPDATE credit_grants
          SET status = $3, updated_at = now()
          WHERE id = $1 AND billing_account_id = $2
          """,
          [alloc.grant_id, pool_id, next_grant_status]
        )

        next_alloc_status = if next_grant_status == "active", do: "active", else: alloc.status

        Ecto.Adapters.SQL.query!(
          repo,
          """
          UPDATE team_workspace_pool_allocations
          SET status = $2, delta_credits = $3, disputes = $4, updated_at = now()
          WHERE id = $1
          """,
          [alloc.id, next_alloc_status, capped_delta, alloc.disputes]
        )

      not cycle_valid? ->
        Ecto.Adapters.SQL.query!(
          repo,
          """
          UPDATE team_workspace_pool_allocations
          SET status = 'revoked', disputes = $2, updated_at = now()
          WHERE id = $1
          """,
          [alloc.id, alloc.disputes]
        )

      DateTime.compare(window.period_end, now) != :gt ->
        # Historical expired window with no grant: never put back to `planned`
        # (which would block late charges).
        Ecto.Adapters.SQL.query!(
          repo,
          """
          UPDATE team_workspace_pool_allocations
          SET status = 'revoked', disputes = $2, updated_at = now()
          WHERE id = $1
          """,
          [alloc.id, alloc.disputes]
        )

      DateTime.compare(
        allocation_effective_start(
          repo,
          window.period_start,
          alloc.cycle_id,
          alloc.invoice_id,
          alloc.payment_key
        ),
        now
      ) != :gt ->
        effective_start =
          allocation_effective_start(
            repo,
            window.period_start,
            alloc.cycle_id,
            alloc.invoice_id,
            alloc.payment_key
          )

        Ecto.Adapters.SQL.query!(
          repo,
          """
          UPDATE team_workspace_pool_allocations
          SET status = 'planned', delta_credits = $2, disputes = $3, updated_at = now()
          WHERE id = $1
          """,
          [alloc.id, capped_delta, alloc.disputes]
        )

        maybe_issue_alloc_in_tx!(
          repo,
          org_id,
          pool_id,
          %{window | period_start: effective_start},
          alloc.id,
          alloc.cycle_id,
          alloc.provider,
          alloc.payment_key,
          alloc.invoice_id,
          capped_delta,
          now
        )

      true ->
        Ecto.Adapters.SQL.query!(
          repo,
          """
          UPDATE team_workspace_pool_allocations
          SET status = 'planned', delta_credits = $2, disputes = $3, updated_at = now()
          WHERE id = $1
          """,
          [alloc.id, capped_delta, alloc.disputes]
        )
    end
  end

  # Returns the allocation's credits after the trim.
  defp trim_to_window!(repo, org_id, pool_id, alloc, window, now, event_id) do
    case compute_restore_cap(repo, org_id, alloc, window) do
      {capped_delta, 0} ->
        capped_delta

      {capped_delta, trim_amount} ->
        trimmed =
          trim_restored_pool_grant!(
            repo,
            pool_id,
            alloc.grant_id,
            alloc.id,
            trim_amount,
            capped_delta,
            now,
            event_id
          )

        max(alloc.delta_credits - trimmed, 0)
    end
  end

  defp compute_restore_cap(_repo, _org_id, %{provider: "manual", delta_credits: delta}, _window),
    do: {delta, 0}

  defp compute_restore_cap(repo, org_id, alloc, window) do
    org_ba_id = pool_org_account_id(repo, org_id)
    pool_id = TeamWorkspacePools.pool_billing_account_id(org_id)
    prune_stale_planned_allocations!(repo, window.id, window.period_start)

    case Ecto.Adapters.SQL.query!(
           repo,
           "SELECT credits_per_seat FROM team_workspace_pools WHERE org_id = $1",
           [org_id]
         ).rows do
      [[credits_per_seat]] ->
        cps = to_int(credits_per_seat)

        paid_sources =
          collect_org_paid_sources_for_window(
            repo,
            org_ba_id,
            window.period_start,
            window.period_end
          )

        entitled =
          compute_window_entitlement(paid_sources, window.period_start, window.period_end, cps)

        # Consumed-aware conservation: ensure `window_consumed + other_remaining +
        # restored_remaining <= entitled` so restoring a disputed grant after
        # prior consumption + sibling top-up can never exceed `entitled`.
        {window_consumed, other_active_remaining, other_planned_total} =
          window_paid_accounting(repo, pool_id, window.id, alloc.id)

        max_allowed_remaining =
          max(entitled - window_consumed - (other_active_remaining + other_planned_total), 0)

        if is_binary(alloc.grant_id) do
          [[g_rem_raw]] =
            Ecto.Adapters.SQL.query!(
              repo,
              "SELECT remaining_credits FROM credit_grants WHERE id = $1 AND billing_account_id = $2",
              [alloc.grant_id, pool_id]
            ).rows

          g_rem = to_int(g_rem_raw)
          trim_amount = max(g_rem - max_allowed_remaining, 0)
          capped_delta = max(alloc.delta_credits - trim_amount, 0)
          {capped_delta, trim_amount}
        else
          capped = min(alloc.delta_credits, max_allowed_remaining)
          {capped, 0}
        end

      _ ->
        {alloc.delta_credits, 0}
    end
  end

  defp window_paid_accounting(repo, pool_id, window_id, exclude_alloc_id) do
    # `original_credits - remaining_credits` on every non-manual pool grant
    # equals exact member-debited consumption (topups/trims/revokes adjust
    # `original_credits` symmetrically with `remaining_credits`). Credits that a
    # media job holds on an inactive grant count as consumed: the job still pays
    # from it. On an active grant they are part of what remains.
    [[consumed_raw, active_rem_raw, planned_raw]] =
      Ecto.Adapters.SQL.query!(
        repo,
        """
        SELECT
          COALESCE(SUM(
            CASE WHEN g.id IS NOT NULL
              THEN GREATEST(g.original_credits - g.remaining_credits, 0)
              ELSE 0
            END
            + CASE WHEN ($3::text IS NULL OR a.id <> $3)
                    AND g.id IS NOT NULL
                    AND NOT (a.status = 'active' AND g.status = 'active')
              THEN g.held_credits
              ELSE 0
            END
          ), 0)::bigint AS consumed_credits,
          COALESCE(SUM(
            CASE WHEN ($3::text IS NULL OR a.id <> $3)
                  AND a.status = 'active'
                  AND g.id IS NOT NULL
                  AND g.status = 'active'
              THEN GREATEST(g.remaining_credits, 0)
              ELSE 0
            END
          ), 0)::bigint AS active_remaining_credits,
          COALESCE(SUM(
            CASE WHEN ($3::text IS NULL OR a.id <> $3)
                  AND a.status = 'planned'
                  AND a.grant_id IS NULL
              THEN GREATEST(a.delta_credits, 0)
              ELSE 0
            END
          ), 0)::bigint AS planned_credits
        FROM team_workspace_pool_allocations a
        LEFT JOIN credit_grants g
          ON g.id = a.grant_id
         AND g.billing_account_id = $1
        WHERE a.window_id = $2
          AND a.provider <> 'manual'
        """,
        [pool_id, window_id, exclude_alloc_id]
      ).rows

    {to_int(consumed_raw), to_int(active_rem_raw), to_int(planned_raw)}
  end

  defp trim_restored_pool_grant!(
         repo,
         pool_id,
         grant_id,
         alloc_id,
         trim_amount,
         capped_delta,
         now,
         event_id
       ) do
    idem_key = "team_pool:restore_trim:#{alloc_id}:#{event_id}:#{capped_delta}"

    already_applied? =
      Ecto.Adapters.SQL.query!(
        repo,
        """
        SELECT 1
        FROM credit_grant_events
        WHERE billing_account_id = $1 AND idempotency_key = $2
        LIMIT 1
        """,
        [pool_id, idem_key]
      ).rows != []

    if already_applied? do
      0
    else
      [[orig, rem, held]] =
        Ecto.Adapters.SQL.query!(
          repo,
          "SELECT original_credits, remaining_credits, held_credits FROM credit_grants WHERE id = $1 AND billing_account_id = $2 FOR UPDATE",
          [grant_id, pool_id]
        ).rows

      # Credits held for a media job stay with it until it ends
      # (`reconcile_released_holds!/5`).
      actual_trim = min(trim_amount, to_int(rem) - to_int(held))
      new_orig = max(to_int(orig) - actual_trim, 0)
      new_rem = max(to_int(rem) - actual_trim, 0)

      Ecto.Adapters.SQL.query!(
        repo,
        """
        INSERT INTO credit_grant_events (
          id, billing_account_id, credit_grant_id, event_type, source_type,
          source_id, source_event_id, idempotency_key, credits_delta,
          snapshot, inserted_at
        ) VALUES (
          $1, $2, $3, 'adjusted', 'team_workspace_pool_restore_trim',
          $4, $4, $5, $6, $7, $8
        )
        """,
        [
          id("grant_event"),
          pool_id,
          grant_id,
          alloc_id,
          idem_key,
          -actual_trim,
          %{trim_amount: actual_trim, capped_delta: capped_delta, reason: "dispute_restore_cap"},
          now
        ]
      )

      Ecto.Adapters.SQL.query!(
        repo,
        """
        UPDATE credit_grants
        SET original_credits = $3,
            remaining_credits = $4,
            updated_at = now()
        WHERE id = $1 AND billing_account_id = $2
        """,
        [grant_id, pool_id, new_orig, new_rem]
      )

      actual_trim
    end
  end

  defp revoke_pool_grant!(repo, pool_id, grant_id, original_credits, event_id) do
    rem_before =
      case Ecto.Adapters.SQL.query!(
             repo,
             "SELECT remaining_credits FROM credit_grants WHERE id = $1 AND billing_account_id = $2 FOR UPDATE",
             [grant_id, pool_id]
           ).rows do
        [[r]] -> to_int(r)
        _ -> 0
      end

    {:ok, _} =
      Credits.reduce_grant(%{
        repo: repo,
        billing_account_id: pool_id,
        credit_grant_id: grant_id,
        credits: original_credits,
        idempotency_key: "team_pool:revoke:#{grant_id}",
        source_type: "team_workspace_pool_revoke",
        source_event_id: event_id,
        reason: "provider_payment_revoked"
      })

    rem_after =
      case Ecto.Adapters.SQL.query!(
             repo,
             "SELECT remaining_credits FROM credit_grants WHERE id = $1 AND billing_account_id = $2",
             [grant_id, pool_id]
           ).rows do
        [[r]] -> to_int(r)
        _ -> 0
      end

    revoked_amount = max(rem_before - rem_after, 0)

    # Keep `original_credits - remaining_credits` equal to actual member-debited
    # consumption even on revoked grants.
    Ecto.Adapters.SQL.query!(
      repo,
      """
      UPDATE credit_grants
      SET original_credits = GREATEST(original_credits - $3, remaining_credits),
          status = 'revoked',
          updated_at = now()
      WHERE id = $1 AND billing_account_id = $2
      """,
      [grant_id, pool_id, revoked_amount]
    )
  end

  defp issue_pool_grant!(
         repo,
         org_id,
         pool_id,
         window,
         alloc_id,
         cycle_id,
         provider,
         payment_key,
         invoice_id,
         credits,
         now
       ) do
    # Zero-collision invariant: NEVER copy stripe_payment_intent_id or
    # provider_payment_id into pool credit_grants.metadata.
    metadata =
      %{
        "team_workspace_pool_org_id" => org_id,
        "team_workspace_pool_window_id" => window.id,
        "team_workspace_pool_allocation_id" => alloc_id,
        "pool_provider" => provider
      }
      |> then(fn m -> if is_binary(cycle_id), do: Map.put(m, "cycle_id", cycle_id), else: m end)

    {:ok, grant} =
      Credits.issue_grant(%{
        repo: repo,
        billing_account_id: pool_id,
        credits: credits,
        policy_snapshot: seat_grant_policy(repo, provider, cycle_id),
        valid_from: window.period_start,
        expires_at: window.period_end,
        source_type:
          if(provider == "manual",
            do: "team_workspace_pool_manual",
            else: "team_workspace_pool"
          ),
        source_id: alloc_id,
        source_event_id: invoice_id || payment_key,
        idempotency_key: "team_pool:#{provider}:#{payment_key}:#{window.id}",
        metadata: metadata,
        now: now
      })

    grant
  end

  defp seat_grant_policy(repo, "stripe", cycle_id) when is_binary(cycle_id) do
    case Ecto.Adapters.SQL.query!(
           repo,
           """
           SELECT v.usage_policy, v.credit_multipliers_override FROM billing_subscription_cycles c
           JOIN billing_subscriptions s ON s.id = c.subscription_id
           JOIN billing_package_versions v ON v.package_code = s.package_code
             AND v.version = s.package_version
           WHERE c.id = $1 AND v.package_code = 'bridge_team_workspace_seat'
           """,
           [cycle_id]
         ).rows do
      [[policy, override]] ->
        %{usage_policy: policy, credit_multipliers_override: override}
        |> BillingCommerce.PackageCatalog.effective_usage_policy()
        |> BillingCore.Entitlements.Policy.normalize!()

      [] ->
        nil
    end
  end

  defp seat_grant_policy(_repo, _provider, _cycle_id), do: nil

  # Reuse all existing windows intersecting `[cycle_start, cycle_end)` and only
  # slice uncovered sub-intervals so overlapping manual/refunded/repurchased
  # cycles never raise or roll back a confirmed payment.
  defp ensure_cycle_windows!(repo, org_id, pool_id, cycle_id, cycle_start, cycle_end) do
    existing =
      Ecto.Adapters.SQL.query!(
        repo,
        """
        SELECT id, period_start, period_end
        FROM team_workspace_pool_windows
        WHERE org_id = $1 AND period_start < $3 AND period_end > $2
        ORDER BY period_start ASC
        """,
        [org_id, cycle_start, cycle_end]
      ).rows
      |> Enum.map(fn [id, p_start, p_end] ->
        %{id: id, period_start: p_start, period_end: p_end}
      end)

    gaps = uncovered_gaps(cycle_start, cycle_end, existing)

    created =
      Enum.flat_map(gaps, fn {gap_start, gap_end} ->
        MonthlyWindows.slice(gap_start, gap_end)
        |> Enum.map(fn %{window_index: idx, period_start: w_start, period_end: w_end} ->
          win_id = id("tpw")

          Ecto.Adapters.SQL.query!(
            repo,
            """
            INSERT INTO team_workspace_pool_windows (
              id, org_id, pool_billing_account_id, cycle_id, window_index,
              period_start, period_end, inserted_at
            ) VALUES ($1, $2, $3, $4, $5, $6, $7, now())
            """,
            [win_id, org_id, pool_id, cycle_id, idx, w_start, w_end]
          )

          %{id: win_id, period_start: w_start, period_end: w_end}
        end)
      end)

    (existing ++ created)
    |> Enum.sort_by(&DateTime.to_unix(&1.period_start, :microsecond))
  end

  defp uncovered_gaps(range_start, range_end, existing_windows) do
    {cursor, gaps} =
      Enum.reduce(existing_windows, {range_start, []}, fn win, {cur, acc} ->
        acc =
          if DateTime.compare(cur, win.period_start) == :lt do
            [{cur, min_dt(win.period_start, range_end)} | acc]
          else
            acc
          end

        next_cur = max_dt(cur, win.period_end)
        {next_cur, acc}
      end)

    gaps =
      if DateTime.compare(cursor, range_end) == :lt do
        [{cursor, range_end} | gaps]
      else
        gaps
      end

    Enum.reverse(gaps)
  end

  defp find_or_create_exact_window(repo, org_id, pool_id, cycle_id, idx, w_start, w_end) do
    case Ecto.Adapters.SQL.query!(
           repo,
           """
           SELECT id, period_start, period_end
           FROM team_workspace_pool_windows
           WHERE org_id = $1 AND period_start = $2 AND period_end = $3
           LIMIT 1
           """,
           [org_id, w_start, w_end]
         ).rows do
      [[win_id, p_start, p_end]] ->
        {:ok, %{id: win_id, period_start: p_start, period_end: p_end}}

      [] ->
        overlap =
          Ecto.Adapters.SQL.query!(
            repo,
            """
            SELECT 1
            FROM team_workspace_pool_windows
            WHERE org_id = $1 AND period_start < $3 AND period_end > $2
            LIMIT 1
            """,
            [org_id, w_start, w_end]
          ).rows

        if overlap != [] do
          {:error, :overlapping_pool_window}
        else
          win_id = id("tpw")

          Ecto.Adapters.SQL.query!(
            repo,
            """
            INSERT INTO team_workspace_pool_windows (
              id, org_id, pool_billing_account_id, cycle_id, window_index,
              period_start, period_end, inserted_at
            ) VALUES ($1, $2, $3, $4, $5, $6, $7, now())
            """,
            [win_id, org_id, pool_id, cycle_id, idx, w_start, w_end]
          )

          {:ok, %{id: win_id, period_start: w_start, period_end: w_end}}
        end
    end
  end

  defp collect_org_paid_sources_for_window(repo, org_billing_account_id, w_start, w_end) do
    Ecto.Adapters.SQL.query!(
      repo,
      """
      SELECT period_start, period_end, source_metadata
      FROM billing_subscription_cycles
      WHERE billing_account_id = $1
        AND status <> 'replaced'
        AND period_start < $3
        AND period_end > $2
      ORDER BY period_start ASC, id ASC
      """,
      [org_billing_account_id, w_start, w_end]
    ).rows
    |> Enum.flat_map(fn [c_start, c_end, raw_meta] ->
      extract_paid_team_sources(Metadata.object(raw_meta), c_start, c_end)
    end)
    |> Enum.uniq_by(&{&1.provider, &1.payment_key, &1.invoice_id})
  end

  defp extract_paid_team_sources(metadata, cycle_start, cycle_end) do
    metadata
    |> BillingCore.TeamsAccess.paid_seat_sources()
    |> Enum.flat_map(fn {invoice_key, source} ->
      seats = source["teams_seats"]

      if source["state"] == "paid" and is_integer(seats) and seats > 0 do
        {provider, payment_key} = payment_identity(invoice_key, source)

        cov_start =
          parse_dt(source["coverage_start"]) || parse_dt(source["effective_at"]) || cycle_start

        cov_end = min_dt(parse_dt(source["coverage_end"]) || cycle_end, cycle_end)

        if DateTime.compare(cov_start, cov_end) == :lt do
          [
            %{
              provider: provider,
              payment_key: payment_key,
              invoice_id: invoice_key,
              target_seats: seats,
              cycle_start: cycle_start,
              cycle_end: cycle_end,
              coverage_start: cov_start,
              coverage_end: cov_end
            }
          ]
        else
          []
        end
      else
        []
      end
    end)
    |> Enum.sort_by(&{&1.provider, &1.payment_key, &1.invoice_id})
  end

  defp precheck_manual_slices_no_overlap(repo, org_id, slices) do
    Enum.reduce_while(slices, :ok, fn %{period_start: w_start, period_end: w_end}, :ok ->
      conflict =
        Ecto.Adapters.SQL.query!(
          repo,
          """
          SELECT 1
          FROM team_workspace_pool_windows
          WHERE org_id = $1
            AND period_start < $3
            AND period_end > $2
            AND NOT (period_start = $2 AND period_end = $3)
          LIMIT 1
          """,
          [org_id, w_start, w_end]
        ).rows != []

      if conflict do
        {:halt, {:error, :overlapping_pool_window}}
      else
        {:cont, :ok}
      end
    end)
  end

  defp validate_manual_pool_args(org_id, credits, valid_from, expires_at, manual_ref) do
    cond do
      not (is_binary(org_id) and org_id != "") ->
        {:error, :invalid_org_id}

      not (is_integer(credits) and credits > 0) ->
        {:error, :invalid_credits}

      not (match?(%DateTime{}, valid_from) and match?(%DateTime{}, expires_at) and
               DateTime.compare(valid_from, expires_at) == :lt) ->
        {:error, :invalid_period}

      DateTime.diff(expires_at, valid_from, :second) <= 0 ->
        {:error, :invalid_window}

      not (is_binary(manual_ref) and String.trim(manual_ref) != "") ->
        {:error, :invalid_manual_ref}

      true ->
        :ok
    end
  end

  # The org account recorded on the pool (legacy orgs: `bridge-ba-*`).
  defp pool_org_account_id(repo, org_id) do
    TeamWorkspacePools.pool_org_billing_account_id(repo, org_id) ||
      TeamWorkspacePools.org_billing_account_id(org_id)
  end

  defp lock_account!(repo, account_id) do
    Ecto.Adapters.SQL.query!(
      repo,
      "SELECT id FROM billing_accounts WHERE id = $1 FOR NO KEY UPDATE",
      [account_id]
    )

    :ok
  end

  defp run_tx(repo, fun) do
    # Always wrap in `repo.transaction/1` so any `{:error, reason}` explicitly
    # rolls back earlier writes (including when nested inside an outer transaction).
    case repo.transaction(fn ->
           case fun.() do
             {:error, reason} -> repo.rollback(reason)
             other -> other
           end
         end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp default_repo, do: SystemsRuntime.fetch_env!(:billing_commerce, :repo)

  defp clamp_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_limit)
  defp clamp_limit(_), do: @default_limit

  defp effective_start_dt(%DateTime{} = w_start, candidates) when is_list(candidates) do
    Enum.reduce(candidates, w_start, fn
      %DateTime{} = dt, acc -> max_dt(acc, dt)
      _, acc -> acc
    end)
  end

  defp allocation_effective_start(
         repo,
         %DateTime{} = w_start,
         cycle_id,
         invoice_id,
         payment_key,
         src \\ nil
       ) do
    {c_start, cov_start} =
      if is_binary(cycle_id) do
        case Ecto.Adapters.SQL.query!(
               repo,
               "SELECT period_start, source_metadata FROM billing_subscription_cycles WHERE id = $1",
               [cycle_id]
             ).rows do
          [[db_c_start, raw_meta]] ->
            sources = Metadata.object(raw_meta)["payment_sources"] || %{}
            matched = find_matching_cycle_source(sources, invoice_id, payment_key)

            db_cov =
              if is_map(matched) do
                parse_dt(matched["coverage_start"]) || parse_dt(matched["effective_at"])
              else
                nil
              end

            {db_c_start, db_cov}

          _ ->
            {nil, nil}
        end
      else
        {nil, nil}
      end

    effective_start_dt(w_start, [
      c_start,
      cov_start,
      src && Map.get(src, :cycle_start),
      src && Map.get(src, :coverage_start)
    ])
  end

  defp max_dt(a, b), do: if(DateTime.compare(a, b) == :gt, do: a, else: b)
  defp min_dt(a, b), do: if(DateTime.compare(a, b) == :lt, do: a, else: b)

  defp parse_dt(nil), do: nil
  defp parse_dt(%DateTime{} = dt), do: dt

  defp parse_dt(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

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

  defp id(prefix),
    do: prefix <> "_" <> (SystemsRuntime.Proc.random_bytes(16) |> Base.encode16(case: :lower))
end
