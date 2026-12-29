defmodule BillingCore.TeamsAccess do
  @moduledoc "Teams access reads paid subscription allocations, independently of model credits."

  @seat_package "bridge_team_workspace_seat"
  @seat_version "2026-12-monthly"
  @seat_lookup "bridge_team_workspace_seat_monthly_v1"

  def self_serve_seat_product, do: {@seat_package, @seat_version, @seat_lookup}

  @seat_v2 "2027-01-monthly"
  @seat_v2_lookup "bridge_team_workspace_seat_monthly_v2"

  def self_serve_seat_products do
    [self_serve_seat_product(), {@seat_package, @seat_v2, @seat_v2_lookup}]
  end

  @doc false
  def self_serve_seat_price_sql do
    """
    EXISTS (
      SELECT 1 FROM billing_provider_prices
      WHERE provider = 'stripe' AND package_code = '#{@seat_package}'
        AND (package_version, provider_lookup_key) IN
          (('#{@seat_version}', '#{@seat_lookup}'), ('#{@seat_v2}', '#{@seat_v2_lookup}'))
    )
    """
  end

  @doc "Check whether the seat product takes the place of top-ups for this account."
  def self_serve_seat_price_synced?(account_id) do
    case seat_query(
           """
           SELECT a.teams_self_serve AND #{self_serve_seat_price_sql()}
           FROM billing_accounts a WHERE a.id = $1
           """,
           [account_id]
         ) do
      {:ok, [[synced?]]} -> {:ok, synced?}
      {:ok, []} -> {:error, :billing_account_not_found}
      error -> error
    end
  end

  @doc "Read the current invitation limit for a self-serve organization."
  def self_serve_seat_limit(account_id) do
    with {:ok, state} <- self_serve_seat_state(account_id), do: {:ok, state.limit}
  end

  @doc "Read the paid quantity, renewal quantity, and in-flight change together."
  def self_serve_seat_state(account_id) do
    now = SystemsClock.utc_now()

    case seat_query(
           """
           WITH account AS (
             SELECT a.id, a.product_owner_id, a.status, #{self_serve_seat_price_sql()} AS enabled
             FROM billing_accounts a
             WHERE a.id = $1 AND a.surface = 'bridge' AND a.teams_self_serve
           )
           SELECT a.enabled, a.status,
                  (
                    SELECT MAX(al.target_seats)
                    FROM team_workspace_pool_allocations al
                    JOIN team_workspace_pool_windows w ON w.id = al.window_id
                    WHERE a.enabled AND w.org_id = a.product_owner_id
                      AND al.provider = 'manual' AND al.status IN ('active', 'planned')
                      AND w.period_start <= $2 AND w.period_end > $2
                  ),
                  (
                    SELECT jsonb_agg(jsonb_build_array(c.period_start, c.period_end, c.source_metadata))
                    FROM billing_subscription_cycles c
                    JOIN billing_subscriptions s ON s.id = c.subscription_id
                    WHERE a.enabled AND c.billing_account_id = a.id
                      AND c.status <> 'replaced' AND c.period_start <= $2 AND c.period_end > $2
                      AND s.source_type = 'stripe_subscription' AND s.package_code = '#{@seat_package}'
                      AND s.package_version IN ('#{@seat_version}', '#{@seat_v2}')
                  ),
                  s.status, s.source_metadata
           FROM account a
           LEFT JOIN LATERAL (
             SELECT status, source_metadata
             FROM billing_subscriptions
             WHERE a.enabled AND billing_account_id = a.id
               AND source_type = 'stripe_subscription' AND package_code = '#{@seat_package}'
               AND package_version IN ('#{@seat_version}', '#{@seat_v2}')
               AND status IN ('active', 'trialing', 'past_due', 'unpaid', 'paused')
             ORDER BY updated_at DESC, id DESC LIMIT 1
           ) s ON TRUE
           """,
           [account_id, now]
         ) do
      {:ok, [[false, _, _, _, _, _]]} ->
        {:ok,
         %{
           limit: :unlimited,
           purchased: 0,
           paid_quantity: 0,
           pending_target: nil,
           pending_operation_key: nil,
           subscription_status: nil
         }}

      {:ok, [[true, status, manual, cycles, sub_status, metadata]]} ->
        paid = current_paid_seats(cycles || [], now)
        purchased = if status == "active", do: paid || manual || 0, else: 0
        change = (metadata || %{})["change_operation"]

        decrease =
          if is_map(change) and change["kind"] == "seat_decrease", do: change["target_quantity"]

        quantity = (metadata || %{})["quantity"]

        charged_increase_from =
          if is_map(change) and change["billed"] == true, do: change["from_quantity"]

        limit =
          [purchased, quantity, decrease, charged_increase_from]
          |> Enum.filter(&is_integer/1)
          |> Enum.min()

        {:ok,
         %{
           limit: limit,
           purchased: purchased,
           paid_quantity: if(status == "active", do: paid || 0, else: 0),
           pending_operation_key: change && change["operation_key"],
           pending_target: change && change["target_quantity"],
           subscription_status: sub_status
         }}

      {:ok, []} ->
        {:error, :billing_account_not_found}

      error ->
        error
    end
  end

  # A self-serve invoice buys a base quantity or an increment. Compute each
  # surviving source's cumulative target for the pool and for admission.
  @doc false
  def paid_seat_sources(metadata) do
    sources = metadata["payment_sources"] || %{}
    increments = metadata["team_seat_invoice_quantities"] || %{}

    sources
    |> Enum.filter(fn {_, source} ->
      source["state"] == "paid" and is_integer(source["teams_seats"]) and
        source["teams_seats"] > 0
    end)
    |> Enum.sort_by(fn {invoice, source} ->
      {source["coverage_start"], source["teams_seats"], invoice}
    end)
    |> Enum.map_reduce(0, fn {invoice, source}, seats ->
      case {increments[invoice], source["package_code"]} do
        {n, _} when is_integer(n) and n > 0 ->
          target = seats + n
          {{invoice, Map.put(source, "teams_seats", target)}, target}

        {nil, @seat_package} ->
          {{invoice, Map.put(source, "teams_seats", 0)}, seats}

        _ ->
          {{invoice, source}, seats}
      end
    end)
    |> elem(0)
  end

  defp current_paid_seats(cycles, now) do
    cycles
    |> Enum.flat_map(fn [starts, ends, metadata] ->
      for {_, source} <- paid_seat_sources(metadata || %{}),
          source["package_code"] == @seat_package and
            source["package_version"] in [@seat_version, @seat_v2],
          source_active?(source, starts, ends, now),
          source["teams_seats"] > 0,
          do: source["teams_seats"]
    end)
    |> Enum.max(fn -> nil end)
  end

  defp source_active?(source, starts, ends, now) do
    with {:ok, start_at, _} <- DateTime.from_iso8601(source["coverage_start"] || starts),
         {:ok, end_at, _} <- DateTime.from_iso8601(source["coverage_end"] || ends) do
      DateTime.compare(start_at, now) != :gt and DateTime.compare(end_at, now) == :gt
    else
      _ -> false
    end
  end

  defp seat_query(sql, args) do
    repo = SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)

    case Ecto.Adapters.SQL.query(repo, sql, args, timeout: 1_000) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, _} -> {:error, :billing_unavailable}
    end
  rescue
    _ -> {:error, :billing_unavailable}
  catch
    :exit, _ -> {:error, :billing_unavailable}
  end

  @doc """
  Read one account's Teams billing tier and current licensed seats.

    * `{:ok, :unmanaged}` - operator or invite Organization (platform default entitlement).
    * `{:ok, :self_serve}` - self-serve Organization: admission without seats, and no
      platform entitlement. Model, compute, and storage spend only paid or manual credits.
    * `{:ok, seats}` - managed Organization with a paid current `teams_seats` allocation.
  """
  def check(account_id) when is_binary(account_id) do
    repo = SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)

    case Ecto.Adapters.SQL.query(
           repo,
           """
           SELECT a.teams_subscription_required, a.teams_self_serve, a.status,
             COALESCE((
               SELECT max((p.value->>'teams_seats')::bigint)
               FROM billing_subscription_cycles c
               CROSS JOIN LATERAL jsonb_each(COALESCE(c.source_metadata->'payment_sources', '{}'::jsonb)) p
               WHERE c.billing_account_id = a.id
                 AND c.period_start <= $2 AND c.period_end > $2
                 AND p.value->>'state' = 'paid'
                 AND p.value->>'teams_seats' IS NOT NULL
             ), 0)
           FROM billing_accounts a WHERE a.id = $1
           """,
           [account_id, SystemsClock.utc_now()],
           timeout: 1_000
         ) do
      {:ok, %{rows: [[false, false, _, _]]}} -> {:ok, :unmanaged}
      {:ok, %{rows: [[false, true, _, _]]}} -> {:ok, :self_serve}
      {:ok, %{rows: [[true, _, "active", seats]]}} when seats > 0 -> {:ok, seats}
      {:ok, %{rows: [[true, _, _, _]]}} -> {:error, :teams_subscription_required}
      {:ok, %{rows: []}} -> {:error, :billing_account_not_found}
      {:error, _} -> {:error, :billing_unavailable}
    end
  rescue
    _ -> {:error, :billing_unavailable}
  catch
    :exit, _ -> {:error, :billing_unavailable}
  end

  def check(_), do: {:error, :billing_account_not_found}

  @doc """
  Read one account's current and upcoming paid Teams coverage in a single
  indexed query, with `self_serve` (`teams_self_serve`).
  """
  def coverage(account_id, now \\ SystemsClock.utc_now())

  def coverage(account_id, %DateTime{} = now) when is_binary(account_id) do
    repo = SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)
    coverage_in_repo(repo, account_id, now)
  end

  def coverage(_, _), do: {:error, :billing_account_not_found}

  @doc "Whether Stripe or another paid source takes precedence over a manual pool grant."
  def blocks_manual_grant?(nil), do: false

  def blocks_manual_grant?(%{} = coverage) do
    Enum.any?(
      [:active, :has_future_paid_cycle, :has_active_stripe_subscription],
      &(Map.get(coverage, &1) == true)
    )
  end

  defp self_serve_coverage_sql do
    """
    CASE WHEN a.teams_self_serve THEN (
      SELECT jsonb_agg(jsonb_build_array(c.period_start, c.period_end, c.source_metadata))
      FROM billing_subscription_cycles c
      JOIN billing_subscriptions s ON s.id = c.subscription_id
      WHERE c.billing_account_id = a.id AND c.period_end > $2 AND c.status <> 'replaced'
        AND s.source_type = 'stripe_subscription' AND s.package_code = '#{@seat_package}'
        AND s.package_version IN ('#{@seat_version}', '#{@seat_v2}')
    ) END
    """
  end

  defp coverage_allocations(false, allocations, _cycles), do: parse_allocations(allocations)

  defp coverage_allocations(true, _allocations, cycles) do
    Enum.flat_map(cycles || [], fn [_starts, _ends, metadata] ->
      metadata
      |> paid_seat_sources()
      |> Enum.map(fn {_invoice, source} ->
        %{
          "period_start" => source["coverage_start"],
          "period_end" => source["coverage_end"],
          "teams_seats" => source["teams_seats"],
          "source_type" => "stripe_subscription"
        }
      end)
      |> parse_allocations()
    end)
  end

  @doc "Read one account's current and upcoming paid Teams coverage on a specific `repo` (e.g. inside an existing lock transaction)."
  def coverage_in_repo(repo, account_id, %DateTime{} = now) when is_binary(account_id) do
    case Ecto.Adapters.SQL.query(
           repo,
           """
           SELECT
             a.teams_subscription_required,
             a.status,
             a.teams_self_serve,
             EXISTS (
               SELECT 1
               FROM billing_subscriptions s
               WHERE s.billing_account_id = a.id
                 AND s.source_type = 'stripe_subscription'
                 AND s.status IN ('active', 'trialing', 'past_due', 'unpaid', 'paused')
             ) AS has_active_stripe_subscription,
             COALESCE((
               SELECT jsonb_agg(
                 jsonb_build_object(
                   'period_start', c.period_start,
                   'period_end', c.period_end,
                   'teams_seats', (p.value->>'teams_seats')::bigint,
                   'source_type', s.source_type
                 )
                 ORDER BY c.period_start ASC, c.period_end ASC
               )
               FROM billing_subscription_cycles c
               JOIN billing_subscriptions s ON s.id = c.subscription_id
               CROSS JOIN LATERAL jsonb_each(COALESCE(c.source_metadata->'payment_sources', '{}'::jsonb)) p
               WHERE c.billing_account_id = a.id
                 AND c.period_end > $2
                 AND p.value->>'state' = 'paid'
                 AND p.value->>'teams_seats' IS NOT NULL
                 AND (p.value->>'teams_seats')::bigint > 0
             ), '[]'::jsonb) AS active_or_future_allocations,
             COALESCE(
               (
                 SELECT s.source_type
                 FROM billing_subscription_cycles c
                 JOIN billing_subscriptions s ON s.id = c.subscription_id
                 CROSS JOIN LATERAL jsonb_each(COALESCE(c.source_metadata->'payment_sources', '{}'::jsonb)) p
                 WHERE c.billing_account_id = a.id
                   AND p.value->>'state' = 'paid'
                   AND p.value->>'teams_seats' IS NOT NULL
                   AND (p.value->>'teams_seats')::bigint > 0
                 ORDER BY c.period_end DESC, c.period_start DESC
                 LIMIT 1
               ),
               (
                 SELECT s2.source_type
                 FROM billing_subscriptions s2
                 WHERE s2.billing_account_id = a.id
                 ORDER BY s2.updated_at DESC, s2.inserted_at DESC
                 LIMIT 1
               )
             ) AS latest_paid_source_type,
             #{self_serve_coverage_sql()} AS self_serve_cycles
           FROM billing_accounts a
           WHERE a.id = $1
           """,
           [account_id, now],
           timeout: 1_000
         ) do
      {:ok,
       %{
         rows: [
           [
             managed,
             status,
             self_serve,
             has_active_stripe,
             raw_allocations,
             latest_source_type,
             self_serve_cycles
           ]
         ]
       }} ->
        coverage =
          build_coverage(
            managed == true,
            status == "active",
            has_active_stripe == true,
            coverage_allocations(self_serve, raw_allocations, self_serve_cycles),
            latest_source_type,
            now
          )

        {:ok, Map.put(coverage, :self_serve, self_serve == true)}

      {:ok, %{rows: []}} ->
        {:error, :billing_account_not_found}

      {:error, _} ->
        {:error, :billing_unavailable}
    end
  rescue
    _ -> {:error, :billing_unavailable}
  catch
    :exit, _ -> {:error, :billing_unavailable}
  end

  def coverage_in_repo(_, _, _), do: {:error, :billing_account_not_found}

  @doc """
  Batch-read current and contiguous-future Teams coverage summaries for a page
  of owner/admin billing accounts in one `ANY($1)` query with a 1-second timeout.
  """
  def batch_admin_summary(account_ids, now \\ SystemsClock.utc_now())

  def batch_admin_summary([], %DateTime{}), do: {:ok, %{}}

  def batch_admin_summary(account_ids, %DateTime{} = now) when is_list(account_ids) do
    ids =
      account_ids
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    if ids == [] do
      {:ok, %{}}
    else
      repo = SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)

      case Ecto.Adapters.SQL.query(
             repo,
             """
             SELECT
               a.id,
               a.teams_subscription_required,
               a.status,
               a.teams_self_serve,
               COALESCE((
                 SELECT jsonb_agg(
                   jsonb_build_object(
                     'period_start', c.period_start,
                     'period_end', c.period_end,
                     'teams_seats', (p.value->>'teams_seats')::bigint,
                     'source_type', s.source_type
                   )
                   ORDER BY c.period_start ASC, c.period_end ASC
                 )
                 FROM billing_subscription_cycles c
                 JOIN billing_subscriptions s ON s.id = c.subscription_id
                 CROSS JOIN LATERAL jsonb_each(COALESCE(c.source_metadata->'payment_sources', '{}'::jsonb)) p
                 WHERE c.billing_account_id = a.id
                   AND c.period_end > $2
                   AND p.value->>'state' = 'paid'
                   AND p.value->>'teams_seats' IS NOT NULL
                   AND (p.value->>'teams_seats')::bigint > 0
               ), '[]'::jsonb) AS active_or_future_allocations,
               #{self_serve_coverage_sql()} AS self_serve_cycles
             FROM billing_accounts a
             WHERE a.id = ANY($1::text[])
             """,
             [ids, now],
             timeout: 1_000
           ) do
        {:ok, %{rows: rows}} ->
          summaries =
            Map.new(rows, fn [
                               account_id,
                               managed,
                               status,
                               self_serve,
                               raw_allocations,
                               self_serve_cycles
                             ] ->
              cov =
                build_coverage(
                  managed == true,
                  status == "active",
                  false,
                  coverage_allocations(self_serve, raw_allocations, self_serve_cycles),
                  nil,
                  now
                )

              {account_id,
               %{
                 managed: cov.managed,
                 self_serve: self_serve == true,
                 active: cov.active,
                 licensed_seats: cov.licensed_seats,
                 expires_at: cov.expires_at
               }}
            end)

          {:ok, summaries}

        {:error, _} ->
          {:error, :billing_unavailable}
      end
    end
  rescue
    _ -> {:error, :billing_unavailable}
  catch
    :exit, _ -> {:error, :billing_unavailable}
  end

  def batch_admin_summary(_, _), do: {:error, :billing_unavailable}

  defp build_coverage(managed, account_active, has_active_stripe, allocations, latest_source, now) do
    current =
      Enum.filter(allocations, fn alloc ->
        DateTime.compare(alloc.period_start, now) != :gt and
          DateTime.compare(alloc.period_end, now) == :gt
      end)

    future =
      Enum.filter(allocations, fn alloc ->
        DateTime.compare(alloc.period_start, now) == :gt
      end)

    current_seats =
      current
      |> Enum.map(& &1.teams_seats)
      |> Enum.max(fn -> 0 end)

    current_period_end =
      current
      |> Enum.map(& &1.period_end)
      |> Enum.max(DateTime, fn -> nil end)

    next_period_end =
      future
      |> Enum.map(& &1.period_end)
      |> Enum.max(DateTime, fn -> nil end)

    expires_at = contiguous_end(current_period_end, future)
    licensed_seats = if account_active, do: current_seats, else: 0
    active = account_active and current_seats > 0

    provider_source =
      case current do
        [] ->
          latest_source

        list ->
          list
          |> Enum.max_by(&DateTime.to_unix(&1.period_end, :microsecond))
          |> Map.fetch!(:source_type)
      end

    %{
      managed: managed,
      account_active: account_active,
      active: active,
      licensed_seats: licensed_seats,
      expires_at: expires_at,
      current_period_end: current_period_end,
      next_period_end: next_period_end,
      has_future_paid_cycle: future != [],
      provider: map_provider(provider_source),
      has_active_stripe_subscription: has_active_stripe
    }
  end

  defp contiguous_end(nil, _future), do: nil

  defp contiguous_end(current_end, future) do
    future
    |> Enum.sort_by(
      &{DateTime.to_unix(&1.period_start, :microsecond),
       DateTime.to_unix(&1.period_end, :microsecond)}
    )
    |> Enum.reduce(current_end, fn alloc, acc ->
      if DateTime.compare(alloc.period_start, acc) != :gt and
           DateTime.compare(alloc.period_end, acc) == :gt do
        alloc.period_end
      else
        acc
      end
    end)
  end

  defp parse_allocations(allocations) when is_list(allocations) do
    Enum.flat_map(allocations, fn
      %{
        "period_start" => start_iso,
        "period_end" => end_iso,
        "teams_seats" => seats,
        "source_type" => source_type
      }
      when is_binary(start_iso) and is_binary(end_iso) and is_integer(seats) and seats > 0 ->
        with {:ok, period_start, _} <- DateTime.from_iso8601(start_iso),
             {:ok, period_end, _} <- DateTime.from_iso8601(end_iso) do
          [
            %{
              period_start: period_start,
              period_end: period_end,
              teams_seats: seats,
              source_type: source_type
            }
          ]
        else
          _ -> []
        end

      _ ->
        []
    end)
  end

  defp parse_allocations(_), do: []

  defp map_provider("stripe_subscription"), do: "stripe"
  defp map_provider("m2square_term"), do: "m2square"
  defp map_provider(_), do: nil
end
