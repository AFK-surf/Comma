defmodule BillingCore.FeeControl do
  @moduledoc """
  Hard fee availability checks before paid work starts.

  `authorize/1` reads PostgreSQL in the calling process on every call and keeps
  no state. A check that cannot be read in `@check_timeout_ms`, or whose
  configured Repo is down, answers `{:error, :fee_control_check_failed}`; it
  never allows the work.

  Do not call it inside a `BillingCore.Repo` transaction: a Team Workspace
  check would hold its `FOR SHARE` cap lock until that transaction ends.
  """

  require Logger

  alias BillingCore.{Credits, Pricing, TeamWorkspacePools}
  alias BillingCore.Entitlements.Policy
  alias BillingCore.FeeControl.{Decision, Request}

  # Bounds the whole check: the wait for a connection and every query on it.
  # `decide/1` also refuses an answer that arrives later, whatever its source.
  @check_timeout_ms 5_000

  @spec authorize(Request.t() | map()) :: {:ok, Decision.t()} | {:error, term()}
  def authorize(%Request{} = request), do: authorize(Map.from_struct(request))

  def authorize(attrs) when is_map(attrs) do
    policy_context = attrs[:policy_context] || attrs["policy_context"] || %{}

    surface =
      attrs[:surface] || attrs["surface"] || policy_context[:surface] || policy_context["surface"] ||
        "system"

    SystemsObservability.Context.with_surface(surface, fn ->
      SystemsObservability.Trace.with_span(
        :billing,
        %{component: "billing", surface: surface, operation: "authorize"},
        fn -> do_authorize(attrs) end
      )
    end)
  end

  @doc "Estimate the list credits for one metering step from the active prices."
  def estimate_list_credits(_attrs, []), do: 1

  def estimate_list_credits(attrs, components) do
    at = attrs[:at] || SystemsClock.utc_now()
    event = Map.put(attrs, :meter_components, components)

    components
    |> Enum.reduce_while(Decimal.new(0), fn component, total ->
      lookup =
        attrs
        |> Map.take([:provider, :sku, :resource_kind])
        |> Map.merge(component)
        |> then(&Pricing.lookup_component(event, &1))

      case estimate_price(attrs, lookup, at) do
        {:ok, %{usd_micros_per_unit: rate}} ->
          {:ok, rate} = Decimal.cast(rate)
          cost = Pricing.multiply_decimal(rate, Decimal.new(component.quantity))
          {:cont, Pricing.add_decimal(total, cost)}

        _missing ->
          {:halt, Decimal.new(1)}
      end
    end)
    |> Decimal.round(0, :ceiling)
    |> Decimal.to_integer()
    |> max(1)
  rescue
    _exception -> 1
  catch
    :exit, _reason -> 1
  end

  defp estimate_price(%{catalog: catalog} = attrs, component, at) when is_list(catalog),
    do: Pricing.resolve_component(catalog, attrs[:billing_account_id] || "", component, at)

  defp estimate_price(attrs, component, at) do
    repo = attrs[:repo] || SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)
    sql = attrs[:sql_runner] || Ecto.Adapters.SQL

    Enum.find_value(Pricing.component_candidates(component), :missing_pricing, fn
      {provider, sku, name} ->
        case sql.query!(
               repo,
               """
               SELECT usd_micros_per_unit
               FROM meter_pricing_catalog
               WHERE resource_kind = $1 AND provider = $2 AND sku = $3
                 AND component = $4 AND meter_unit = $5
                 AND effective_at <= $6 AND (expires_at IS NULL OR expires_at > $6)
               ORDER BY effective_at DESC, version DESC
               LIMIT 1
               """,
               [
                 to_string(component.resource_kind),
                 provider,
                 sku,
                 to_string(name),
                 to_string(component.meter_unit),
                 at
               ],
               timeout: 1_000
             ).rows do
          [[rate]] -> {:ok, %{usd_micros_per_unit: rate}}
          [] -> nil
        end
    end)
  end

  defp do_authorize(attrs) do
    started = SystemsClock.monotonic_time()
    result = decide(attrs)
    outcome = if match?({:ok, _}, result), do: "ok", else: "error"

    BillingTelemetry.emit_operation(
      :fee_control,
      telemetry_surface(attrs),
      outcome,
      SystemsClock.monotonic_time() - started
    )

    with {:ok, decision} <- result, do: write_check(decision, attrs)
    result
  end

  defp decide(attrs) do
    started = SystemsClock.monotonic_time(:millisecond)
    {snapshot, query_performed} = perform_query(attrs)
    duration = max(SystemsClock.monotonic_time(:millisecond) - started, 0)

    if duration > @check_timeout_ms do
      Logger.error("fee control check failed: answered after #{duration} ms")
      {:error, :fee_control_check_failed}
    else
      {:ok, result(attrs, snapshot, query_performed, duration)}
    end
  catch
    kind, reason ->
      Logger.error("fee control check failed: " <> Exception.format(kind, reason, __STACKTRACE__))
      {:error, :fee_control_check_failed}
  end

  defp telemetry_surface(attrs) do
    context = attrs[:row_context] || attrs["row_context"] || %{}
    attrs[:surface] || attrs["surface"] || context[:surface] || context["surface"] || "other"
  end

  # Best effort: a lost analytics row never changes the decision.
  defp write_check(decision, attrs) do
    with sink when not is_nil(sink) <-
           attrs[:typed_sink] || SystemsRuntime.get_env(:billing_core, :fee_control_typed_sink),
         context when is_map(context) <- attrs[:row_context] do
      row =
        context
        |> Map.merge(%{
          source: attrs[:source] || "fee_control",
          source_key:
            attrs[:source_key] ||
              "fee:#{context["billing_account_id"] || context[:billing_account_id]}:#{SystemsRuntime.Proc.unique_integer([:positive])}",
          resource_kind: :fee_control,
          provider: attrs[:provider],
          sku: attrs[:sku],
          mode: decision.mode,
          action: decision.action,
          target_resource_kind: decision.resource_kind,
          allowed: decision.allowed?,
          reason: decision.reason,
          entitlement_mode: Atom.to_string(decision.entitlement_mode),
          decision_id: decision.decision_id,
          cache_hit: decision.cache_hit,
          cache_age_ms: decision.cache_age_ms,
          cache_ttl_ms: decision.cache_ttl_ms,
          query_performed: decision.query_performed,
          query_duration_ms: decision.query_duration_ms,
          result_source: if(decision.query_performed, do: "pg", else: "cache"),
          would_block: decision.would_block,
          would_exceed: decision.would_block,
          balance_snapshot: decision.balance_snapshot
        })
        |> SalixAnalytics.FeeControlCheck.build()

      sink.enqueue([row], server: SalixAnalytics.AgentObservabilitySinkWorker)
    end

    :ok
  catch
    _, _ -> :ok
  end

  defp perform_query(attrs) do
    query_fun = Map.get(attrs, :query_fun)

    cond do
      is_function(query_fun, 0) ->
        {query_fun.(), true}

      repo_query?(attrs) ->
        {repo_availability(attrs), true}

      true ->
        {%{
           balance_snapshot: 0,
           account_status: "missing",
           entitlement_mode: :metered,
           entitlement_policy: Policy.default()
         }, false}
    end
  end

  # A node with `start_repo` runs the Repo, so there a Repo that is down is a
  # failed check, not a missing account. Without it, no process of that name
  # means that the node has no query source.
  defp repo_query?(attrs) do
    repo = attrs[:repo] || SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)

    attrs[:repo] != nil or SystemsRuntime.get_env(:billing_core, :start_repo, false) or
      (is_atom(repo) and SystemsRuntime.Proc.whereis(repo) != nil)
  end

  defp repo_availability(attrs) do
    repo = attrs[:repo] || SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)
    sql = attrs[:sql_runner] || Ecto.Adapters.SQL

    if sql == Ecto.Adapters.SQL do
      repo.checkout(fn -> read_availability(repo, sql, attrs) end, timeout: @check_timeout_ms)
    else
      read_availability(repo, sql, attrs)
    end
  end

  defp read_availability(repo, sql, attrs) do
    account_id = Map.fetch!(attrs, :billing_account_id)

    if TeamWorkspacePools.team_workspace_account?(account_id) do
      explicit_checked_at = attrs[:checked_at] || attrs[:metered_at]

      team_workspace_availability(
        repo,
        sql,
        account_id,
        explicit_checked_at,
        attrs
      )
    else
      checked_at = checked_at(attrs)

      standard_repo_availability(
        repo,
        sql,
        account_id,
        checked_at,
        attrs
      )
    end
  end

  defp estimated_credits(attrs) do
    case Map.get(attrs, :estimated_credits, 0) do
      credits when is_number(credits) -> credits
      _ -> 0
    end
  end

  # An org pool that cannot pay `estimated` while its window's planned grant
  # is due and not yet given (the 60 s until `CycleScheduler` grants it at a
  # month's start) is not decided: the charge waits for the grant
  # (`BillingCore.RepoCharges.pool_window_grant_pending?/4`). Answers the
  # pool's balance and whether it waits. A pool that can pay asks nothing
  # more. One whose grant is no longer planned is read again: a grant given
  # between the first read and the planned read shows in the second, so an
  # empty pool is decided only on a balance read after its grant was not
  # planned.
  defp pool_turn(repo, sql, org_id, pool_id, pool, at, attrs) do
    cond do
      pool.power >= max(estimated_credits(attrs), 1) ->
        {pool, false}

      BillingCore.RepoCharges.pool_window_grant_pending?(repo, sql, org_id, at) ->
        {pool, true}

      true ->
        {active_grants(repo, sql, pool_id, at, attrs), false}
    end
  end

  defp team_workspace_availability(repo, sql, account_id, checked_at, attrs) do
    estimated = estimated_credits(attrs)

    account_status =
      sql.query!(
        repo,
        """
        SELECT status
        FROM billing_accounts
        WHERE id = $1
        LIMIT 1
        """,
        [account_id]
      )
      |> case do
        %{rows: [[status] | _]} when status in ["active", "inactive", "suspended"] -> status
        _ -> "missing"
      end

    if account_status != "active" do
      %{
        balance_snapshot: 0,
        account_status: account_status,
        entitlement_mode: :metered,
        entitlement_policy: Policy.default(),
        team_workspace: true,
        pool_remaining: 0,
        member_remaining: 0,
        binding_version: nil
      }
    else
      # Linearize admission against concurrent `suspend_member_cap` (`FOR UPDATE`)
      # using a shared row lock (`FOR SHARE`) on `team_workspace_member_caps` so
      # concurrent admissions never block each other, and `authorized_at` is
      # captured strictly after acquiring the share lock.
      run_share_locked = fn ->
        case sql.query!(
               repo,
               """
               SELECT org_id, pool_billing_account_id, bft_user_id, binding_version,
                      cap_credits, status
               FROM team_workspace_member_caps
               WHERE member_billing_account_id = $1
               LIMIT 1
               FOR SHARE
               """,
               [account_id]
             ).rows do
          [] ->
            # Fail-closed: ba_team_ws_* without a member cap row is always rejected.
            %{
              balance_snapshot: 0,
              account_status: "missing",
              entitlement_mode: :metered,
              entitlement_policy: Policy.default(),
              team_workspace: true,
              pool_remaining: 0,
              member_remaining: 0,
              binding_version: nil
            }

          [[_org_id, _pool_id, _bft_user_id, binding_version, _cap_credits, "suspended"]] ->
            %{
              balance_snapshot: 0,
              account_status: "inactive",
              entitlement_mode: :metered,
              entitlement_policy: Policy.default(),
              team_workspace: true,
              pool_remaining: 0,
              member_remaining: 0,
              binding_version: to_int(binding_version)
            }

          [[org_id, pool_id, bft_user_id, binding_version, cap_credits, "active"]] ->
            effective_checked_at =
              if is_nil(checked_at) do
                SystemsClock.utc_now()
              else
                checked_at
              end

            pool_status =
              sql.query!(
                repo,
                "SELECT status FROM billing_accounts WHERE id = $1 LIMIT 1",
                [pool_id]
              )
              |> case do
                %{rows: [[status] | _]} -> status
                _ -> "missing"
              end

            if pool_status != "active" do
              %{
                balance_snapshot: 0,
                account_status: "inactive",
                entitlement_mode: :metered,
                entitlement_policy: Policy.default(),
                team_workspace: true,
                pool_remaining: 0,
                member_remaining: 0,
                binding_version: to_int(binding_version),
                checked_at: effective_checked_at
              }
            else
              [[used_credits | grant_row]] =
                sql.query!(
                  repo,
                  """
                  WITH active_window AS (
                    SELECT id
                    FROM team_workspace_pool_windows
                    WHERE org_id = $1
                      AND period_start <= $2
                      AND period_end > $2
                    ORDER BY period_start DESC
                    LIMIT 1
                  )
                  SELECT
                    CASE WHEN EXISTS (SELECT 1 FROM active_window) THEN COALESCE(
                      (SELECT u.used_credits
                       FROM team_workspace_member_usage_windows u
                       JOIN active_window w ON w.id = u.window_id
                       WHERE u.org_id = $1 AND u.bft_user_id = $3),
                      0
                    ) ELSE (
                      SELECT used_credits
                      FROM (#{TeamWorkspacePools.calendar_month_usage_sql("$1", "$2", "caps.bft_user_id = $3")}) usage
                    ) END, grants.*
                  FROM (#{active_grant_query("$4", "$2", "$5", attrs[:channel])}) grants
                  """,
                  [
                    org_id,
                    effective_checked_at,
                    bft_user_id,
                    pool_id,
                    to_string(attrs[:resource_kind])
                  ]
                ).rows

              cap_i = to_int(cap_credits)
              used_i = to_int(used_credits)
              member_rem = max(cap_i - used_i, 0)

              pool = grant_availability([grant_row], attrs)
              member_power = cap_purchasing_power(member_rem, pool.grants)

              {pool, pool_grant_pending, member_cap_blocks} =
                if member_power >= max(estimated, 1) do
                  {pool, pending} =
                    pool_turn(repo, sql, org_id, pool_id, pool, effective_checked_at, attrs)

                  {pool, pending, false}
                else
                  {pool, false,
                   pool.power < max(estimated, 1) and
                     BillingCore.RepoCharges.pool_window_grant_pending?(
                       repo,
                       sql,
                       org_id,
                       effective_checked_at
                     )}
                end

              %{
                balance_snapshot: min(pool.balance, member_rem),
                purchasing_power: min(pool.power, cap_purchasing_power(member_rem, pool.grants)),
                account_status: "active",
                entitlement_mode: :metered,
                entitlement_policy: Policy.default(),
                team_workspace: true,
                org_spend_caps: org_spend_caps(repo, sql, org_id, effective_checked_at, pool),
                pool_purchasing_power: pool.power,
                pool_grant_pending: pool_grant_pending,
                member_cap_blocks: member_cap_blocks,
                binding_version: to_int(binding_version),
                checked_at: effective_checked_at
              }
            end
        end
      end

      if sql == Ecto.Adapters.SQL and function_exported?(repo, :transaction, 1) do
        {:ok, snap} = repo.transaction(run_share_locked)
        snap
      else
        run_share_locked.()
      end
    end
  end

  defp standard_repo_availability(repo, sql, account_id, checked_at, attrs) do
    account_status =
      sql.query!(
        repo,
        """
        SELECT status
        FROM billing_accounts
        WHERE id = $1
        LIMIT 1
        """,
        [account_id]
      )
      |> case do
        %{rows: [[status] | _]} when status in ["active", "inactive", "suspended"] -> status
        _ -> "missing"
      end

    grants = active_grants(repo, sql, account_id, checked_at, attrs)
    entitlement_policy = Policy.merge_active(grants.policies)
    entitlement_mode = Policy.usage_mode(entitlement_policy)

    if account_status == "active" and entitlement_mode != :unlimited_metered and
         TeamWorkspacePools.org_account?(account_id) do
      case TeamWorkspacePools.find_shared_org_pool(repo, sql, account_id) do
        {:ok, %{org_id: org_id, pool_billing_account_id: pool_id}} ->
          shared_org_pool_availability(
            repo,
            sql,
            org_id,
            pool_id,
            checked_at,
            attrs
          )

        :not_shared ->
          %{
            balance_snapshot: grants.balance,
            purchasing_power: grants.power,
            account_status: account_status,
            entitlement_mode: entitlement_mode,
            entitlement_policy: entitlement_policy
          }
      end
    else
      %{
        balance_snapshot: grants.balance,
        purchasing_power: grants.power,
        account_status: account_status,
        entitlement_mode: entitlement_mode,
        entitlement_policy: entitlement_policy
      }
    end
  end

  defp active_grants(repo, sql, account_id, at, attrs) do
    repo
    |> sql.query!(active_grant_query("$1", "$2", "$3", attrs[:channel]), [
      account_id,
      at,
      to_string(attrs[:resource_kind])
    ])
    |> Map.fetch!(:rows)
    |> grant_availability(attrs)
  end

  # Credits held for media jobs (`BillingCore.MediaJobs`) buy nothing else.
  defp active_grant_query(account, at, resource, channel) do
    """
    SELECT
      COALESCE(SUM(GREATEST(remaining_credits - held_credits, 0)), 0),
      COALESCE(jsonb_agg(policy_snapshot) FILTER (WHERE policy_snapshot IS NOT NULL), '[]'::jsonb),
      COALESCE(
        jsonb_agg(jsonb_build_array(remaining_credits - held_credits, policy_snapshot)
                  ORDER BY expires_at NULLS LAST, priority, valid_from, id)
          FILTER (WHERE remaining_credits > held_credits),
        '[]'::jsonb
      )
    FROM credit_grants
    WHERE billing_account_id = #{account}
      AND status = 'active'
      AND valid_from <= #{at}
      AND (expires_at IS NULL OR expires_at > #{at})
      AND #{Credits.pays_for_sql(resource, channel)}
    """
  end

  defp grant_availability(result_rows, attrs) do
    {balance, policies, rows} =
      case result_rows do
        [[balance, policies, rows]] when is_list(rows) ->
          {normalize_number(balance), policies, rows}

        [[balance, policies | _]] ->
          {normalize_number(balance), policies, []}

        _ ->
          {0, [], []}
      end

    grants =
      Enum.map(rows, fn [remaining, policy] ->
        multiplier =
          Policy.credit_multiplier(
            policy,
            attrs[:resource_kind],
            attrs[:sku],
            attrs[:catalog_model],
            channel: attrs[:channel]
          )

        {remaining, multiplier}
      end)

    %{
      balance: balance,
      policies:
        if(is_binary(policies), do: decode_policies(policies), else: normalize_policies(policies)),
      grants: grants,
      power:
        Enum.reduce(grants, balance, fn {remaining, multiplier}, total ->
          total - remaining + list_credits(remaining, multiplier)
        end)
    }
  end

  # Allocate face-value cap credits in settlement order. Any cap beyond
  # the pool balance stays at face value so the pool can report exhaustion.
  defp cap_purchasing_power(cap, grants) do
    {power, unused_cap} =
      Enum.reduce_while(grants, {0, cap}, fn
        _grant, {power, 0} ->
          {:halt, {power, 0}}

        {remaining, multiplier}, {power, cap} ->
          usable = min(remaining, cap)
          {:cont, {power + list_credits(usable, multiplier), cap - usable}}
      end)

    power + unused_cap
  end

  defp org_spend_caps(repo, sql, org_id, at, pool) do
    TeamWorkspacePools.org_spend_caps(repo, sql, org_id, at)
    |> Enum.map(fn {period, remaining} ->
      {{period, remaining}, cap_purchasing_power(remaining, pool.grants)}
    end)
  end

  # `floor(remaining / multiplier)` in integers, so that no precision limits it.
  defp list_credits(remaining, %Decimal{coef: coefficient, exp: exponent}) when exponent >= 0,
    do: div(remaining, coefficient * Integer.pow(10, exponent))

  defp list_credits(remaining, %Decimal{coef: coefficient, exp: exponent}),
    do: div(remaining * Integer.pow(10, -exponent), coefficient)

  defp shared_org_pool_availability(
         repo,
         sql,
         org_id,
         pool_id,
         checked_at,
         attrs
       ) do
    pool_status =
      sql.query!(
        repo,
        "SELECT status FROM billing_accounts WHERE id = $1 LIMIT 1",
        [pool_id]
      )
      |> case do
        %{rows: [[status] | _]} -> status
        _ -> "missing"
      end

    if pool_status != "active" do
      %{
        balance_snapshot: 0,
        account_status: "inactive",
        entitlement_mode: :metered,
        entitlement_policy: Policy.default(),
        shared_team_pool: true,
        pool_remaining: 0,
        checked_at: checked_at
      }
    else
      pool = active_grants(repo, sql, pool_id, checked_at, attrs)
      {pool, pool_grant_pending} = pool_turn(repo, sql, org_id, pool_id, pool, checked_at, attrs)

      %{
        balance_snapshot: pool.balance,
        purchasing_power: pool.power,
        account_status: "active",
        entitlement_mode: :metered,
        entitlement_policy: Policy.default(),
        shared_team_pool: true,
        org_spend_caps: org_spend_caps(repo, sql, org_id, checked_at, pool),
        pool_grant_pending: pool_grant_pending,
        checked_at: checked_at
      }
    end
  end

  defp result(attrs, snapshot, query_performed, duration) do
    estimated_credits = Map.get(attrs, :estimated_credits, 0)

    balance_snapshot =
      Map.get(snapshot, :balance_snapshot, Map.get(snapshot, "balance_snapshot", 0))

    purchasing_power = Map.get(snapshot, :purchasing_power, balance_snapshot)

    account_status =
      Map.get(snapshot, :account_status, Map.get(snapshot, "account_status", "active"))

    entitlement_policy =
      Map.get(
        snapshot,
        :entitlement_policy,
        Map.get(snapshot, "entitlement_policy", Policy.default())
      )

    entitlement_mode =
      Map.get(
        snapshot,
        :entitlement_mode,
        Map.get(snapshot, "entitlement_mode", Policy.usage_mode(entitlement_policy))
      )
      |> normalize_entitlement_mode()
      |> settle(settlement(attrs))

    # An org spend cap limits spend only. A call estimated at 0 credits (a
    # confirmed free Router call) spends nothing, so a used-up cap lets it
    # through. `reason/4` still rejects an inactive account first.
    cap_exceeded =
      if account_status == "active" and entitlement_mode != :unlimited_metered and
           estimated_credits > 0 do
        Enum.find_value(Map.get(snapshot, :org_spend_caps, []), fn
          {{period, remaining}, power} when estimated_credits > power ->
            {period, remaining}

          {period, remaining} when is_integer(remaining) and estimated_credits > remaining ->
            {period, remaining}

          _cap ->
            nil
        end)
      end

    reason =
      if cap_exceeded,
        do: "insufficient_credits",
        else: reason(account_status, entitlement_mode, purchasing_power, estimated_credits)

    would_block = reason in ["missing_account", "account_inactive", "insufficient_credits"]
    allowed? = not would_block
    checked_at_val = Map.get(snapshot, :checked_at) || checked_at(attrs)

    team_workspace? = Map.get(snapshot, :team_workspace) == true
    shared_team_pool? = Map.get(snapshot, :shared_team_pool) == true

    exhaustion_scope =
      cond do
        cap_exceeded ->
          :org_spend_cap_exceeded

        reason == "insufficient_credits" and team_workspace? ->
          pool_power =
            Map.get(snapshot, :pool_purchasing_power, Map.get(snapshot, :pool_remaining, 0))

          if estimated_credits > pool_power and Map.get(snapshot, :member_cap_blocks) != true do
            :team_pool_exhausted
          else
            :team_member_cap
          end

        reason == "insufficient_credits" and shared_team_pool? ->
          :team_pool_exhausted

        true ->
          nil
      end

    %Decision{
      decision_id: Map.get(attrs, :decision_id) || id("decision"),
      billing_account_id: Map.get(attrs, :billing_account_id),
      mode: :enforce,
      allowed?: allowed?,
      would_block: would_block,
      reason: reason,
      resource_kind: Map.get(attrs, :resource_kind),
      action: Map.get(attrs, :action),
      query_performed: query_performed,
      query_duration_ms: duration,
      balance_snapshot: balance_snapshot,
      entitlement_mode: entitlement_mode,
      entitlement_policy: entitlement_policy,
      provider: Map.get(attrs, :provider),
      sku: Map.get(attrs, :sku),
      checked_at: checked_at_val,
      exhaustion_scope: exhaustion_scope,
      cap_period: cap_exceeded && elem(cap_exceeded, 0),
      cap_remaining_credits: cap_exceeded && elem(cap_exceeded, 1),
      authorized_at: if(allowed? and team_workspace?, do: checked_at_val, else: nil),
      binding_version: if(team_workspace?, do: Map.get(snapshot, :binding_version), else: nil),
      settlement: settlement(attrs),
      # Only an empty pool waits for its grant; a member cap or spend cap is decided.
      grant_pending:
        exhaustion_scope == :team_pool_exhausted and
          Map.get(snapshot, :pool_grant_pending) == true
    }
  end

  @doc """
  An explicit settlement overrides the account's entitlement mode for one
  call (a platform Router's platform key, `BillingCore.LLMMetering`):
  `"deduct"` is metered, so admission checks the real balance and the charge
  spends credits, even under an `unlimited_metered` grant; `"record"` is
  `unlimited_metered`, a ledger row that charges 0, even without one.
  """
  def settle(_mode, "deduct"), do: :metered
  def settle(_mode, "record"), do: :unlimited_metered
  def settle(mode, _settlement), do: mode

  @doc false
  def settlement(attrs) do
    case attrs[:settlement] || attrs["settlement"] do
      settlement when settlement in ["record", "deduct"] -> settlement
      _ -> nil
    end
  end

  defp reason("missing", _entitlement_mode, _balance, _estimated), do: "missing_account"

  defp reason(status, _entitlement_mode, _balance, _estimated) when status != "active",
    do: "account_inactive"

  defp reason(_status, :unlimited_metered, _balance, _estimated), do: "allowed_unlimited"

  defp reason(_status, _entitlement_mode, affordable, estimated) when estimated > affordable,
    do: "insufficient_credits"

  defp reason(_status, _entitlement_mode, _balance, _estimated), do: "allowed"

  defp checked_at(attrs) do
    attrs[:checked_at] || attrs[:metered_at] || SystemsClock.utc_now()
  end

  defp normalize_entitlement_mode(:unlimited_metered), do: :unlimited_metered
  defp normalize_entitlement_mode("unlimited_metered"), do: :unlimited_metered
  defp normalize_entitlement_mode(_mode), do: :metered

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

  defp decode_policies(value) do
    case Jason.decode(value) do
      {:ok, policies} when is_list(policies) -> normalize_policies(policies)
      _ -> []
    end
  end

  defp normalize_policies(policies) do
    policies
    |> Enum.map(&normalize_policy/1)
    |> Enum.filter(&is_map/1)
  end

  defp normalize_policy(%{} = policy), do: policy

  defp normalize_policy(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, %{} = policy} -> policy
      _ -> nil
    end
  end

  defp normalize_policy(_value), do: nil

  defp id(prefix),
    do: prefix <> "_" <> (SystemsRuntime.Proc.random_bytes(16) |> Base.encode16(case: :lower))
end
