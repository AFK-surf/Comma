defmodule BillingCore.FeeControl do
  @moduledoc """
  Fee-control checks with an explicit cache.

  `authorize/1` is the typed hard availability API. `check_cached/2` remains as
  the migration wrapper for product/runtime callers still passing maps; owner:
  billing platform, delete when Comma/BFT/Salix have all moved to typed requests.
  """

  alias BillingCore.{Credits, State, TeamWorkspacePools}
  alias BillingCore.Entitlements.Policy
  alias BillingCore.FeeControl.{Decision, Request}

  @default_ttl_ms 60_000

  @spec check(State.t(), map()) :: {:ok, map(), State.t()}
  def check(%State{} = state, attrs) when is_map(attrs) do
    now = Map.get(attrs, :now, SystemsClock.system_time(:millisecond))
    ttl_ms = Map.get(attrs, :cache_ttl_ms) || @default_ttl_ms

    key =
      cache_key(attrs)

    if enforce_mode?(attrs) do
      refresh(state, attrs, key, now, ttl_ms, false, nil)
    else
      case fresh_cache(state.fee_control_cache, key, now, ttl_ms) do
        {:ok, cached, age_ms} ->
          if refresh_probe?(attrs) do
            refresh(state, attrs, key, now, ttl_ms, true, age_ms)
          else
            {:ok, result(attrs, cached, true, false, 0, age_ms, ttl_ms), state}
          end

        :miss ->
          refresh(state, attrs, key, now, ttl_ms, false, nil)
      end
    end
  end

  @spec check_cached(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def check_cached(attrs, opts \\ []) when is_map(attrs) do
    BillingCore.FeeControl.Server.check(attrs, opts)
  end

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

  defp do_authorize(attrs) do
    account_id = attrs[:billing_account_id] || attrs["billing_account_id"]

    attrs =
      if TeamWorkspacePools.team_workspace_account?(account_id) do
        Map.put(attrs, :mode, :enforce)
      else
        attrs
      end

    state = attrs[:state]

    if match?(%State{}, state) do
      {:ok, decision, _state} = check(state, attrs)
      {:ok, decision}
    else
      attrs
      |> Map.put_new(:mode, :enforce)
      |> check_cached()
    end
  end

  defp fresh_cache(cache, key, now, ttl_ms) do
    case Map.fetch(cache, key) do
      {:ok, %{snapshot: snapshot, cached_at_ms: cached_at}} when now - cached_at <= ttl_ms ->
        {:ok, snapshot, now - cached_at}

      _ ->
        :miss
    end
  end

  defp refresh(state, attrs, key, now, ttl_ms, cache_hit, age_ms) do
    started = SystemsClock.monotonic_time(:millisecond)
    {snapshot, query_performed} = perform_query(attrs)
    duration = max(SystemsClock.monotonic_time(:millisecond) - started, 0)
    cache_entry = %{snapshot: snapshot, cached_at_ms: now}

    next_state = %{
      state
      | fee_control_cache: Map.put(state.fee_control_cache, key, cache_entry)
    }

    {:ok, result(attrs, snapshot, cache_hit, query_performed, duration, age_ms, ttl_ms),
     next_state}
  end

  defp refresh_probe?(attrs) do
    attrs[:force_refresh] == true or attrs["force_refresh"] == true or attrs[:probe] == true or
      attrs["probe"] == true or sampled_probe?(attrs)
  end

  defp sampled_probe?(attrs) do
    rate = attrs[:probe_rate] || attrs["probe_rate"] || 0
    is_number(rate) and rate > 0 and SystemsRuntime.Proc.uniform() <= rate
  end

  defp perform_query(attrs) do
    query_fun = Map.get(attrs, :query_fun)
    balance_snapshot = Map.get(attrs, :balance_snapshot, 0)

    cond do
      is_function(query_fun, 0) ->
        {query_fun.(), true}

      repo_query?(attrs) ->
        {repo_availability(attrs), true}

      Map.has_key?(attrs, :state) ->
        {state_availability(attrs), true}

      true ->
        if enforce_mode?(attrs) do
          {%{
             balance_snapshot: 0,
             account_status: "missing",
             entitlement_mode: :metered,
             entitlement_policy: Policy.default()
           }, false}
        else
          {%{
             balance_snapshot: balance_snapshot,
             account_status: "active",
             entitlement_mode: :metered,
             entitlement_policy: Policy.default()
           }, false}
        end
    end
  end

  defp enforce_mode?(attrs), do: normalize_mode(Map.get(attrs, :mode, :shadow)) == :enforce

  defp repo_query?(attrs) do
    repo = attrs[:repo] || SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)
    attrs[:repo] || (is_atom(repo) and SystemsRuntime.Proc.whereis(repo) != nil)
  end

  defp repo_availability(attrs) do
    repo = attrs[:repo] || SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)
    sql = attrs[:sql_runner] || Ecto.Adapters.SQL
    account_id = Map.fetch!(attrs, :billing_account_id)

    if TeamWorkspacePools.team_workspace_account?(account_id) do
      explicit_checked_at = attrs[:checked_at] || attrs[:metered_at]

      team_workspace_availability(
        repo,
        sql,
        account_id,
        explicit_checked_at,
        attrs[:resource_kind],
        estimated_credits(attrs)
      )
    else
      checked_at = checked_at(attrs)

      standard_repo_availability(
        repo,
        sql,
        account_id,
        checked_at,
        attrs[:resource_kind],
        estimated_credits(attrs)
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
  defp pool_turn(repo, sql, org_id, pool_id, pool_remaining, estimated, at, resource_kind) do
    cond do
      pool_remaining >= max(estimated, 1) ->
        {pool_remaining, false}

      BillingCore.RepoCharges.pool_window_grant_pending?(repo, sql, org_id, at) ->
        {pool_remaining, true}

      true ->
        {pool_balance(repo, sql, pool_id, at, resource_kind), false}
    end
  end

  defp pool_balance(repo, sql, pool_id, at, resource_kind) do
    [[pool_balance]] =
      sql.query!(
        repo,
        """
        SELECT COALESCE(SUM(GREATEST(g.remaining_credits, 0)), 0)
        FROM credit_grants g
        WHERE g.billing_account_id = $1
          AND g.status = 'active'
          AND g.valid_from <= $2
          AND (g.expires_at IS NULL OR g.expires_at > $2)
          AND #{Credits.pays_for_sql("$3")}
        """,
        [pool_id, at, to_string(resource_kind)]
      ).rows

    to_int(pool_balance)
  end

  defp team_workspace_availability(repo, sql, account_id, checked_at, resource_kind, estimated) do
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
              [[used_credits, pool_balance]] =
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
                    ) END,
                    COALESCE(
                      (SELECT SUM(GREATEST(g.remaining_credits, 0))
                       FROM credit_grants g
                       WHERE g.billing_account_id = $4
                         AND g.status = 'active'
                         AND g.valid_from <= $2
                         AND (g.expires_at IS NULL OR g.expires_at > $2)
                         AND #{Credits.pays_for_sql("$5")}),
                      0
                    )
                  """,
                  [org_id, effective_checked_at, bft_user_id, pool_id, to_string(resource_kind)]
                ).rows

              cap_i = to_int(cap_credits)
              used_i = to_int(used_credits)
              member_rem = max(cap_i - used_i, 0)

              # A member's own cap is decided whatever the pool waits for:
              # when both are short and the pool's grant is only planned, the
              # cap is what blocks.
              {pool_rem, pool_grant_pending, member_cap_blocks} =
                if member_rem >= max(estimated, 1) do
                  {pool_rem, pending} =
                    pool_turn(
                      repo,
                      sql,
                      org_id,
                      pool_id,
                      to_int(pool_balance),
                      estimated,
                      effective_checked_at,
                      resource_kind
                    )

                  {pool_rem, pending, false}
                else
                  pool_rem = to_int(pool_balance)

                  {pool_rem, false,
                   pool_rem < max(estimated, 1) and
                     BillingCore.RepoCharges.pool_window_grant_pending?(
                       repo,
                       sql,
                       org_id,
                       effective_checked_at
                     )}
                end

              effective_rem = min(pool_rem, member_rem)

              %{
                balance_snapshot: effective_rem,
                account_status: "active",
                entitlement_mode: :metered,
                entitlement_policy: Policy.default(),
                team_workspace: true,
                org_spend_caps:
                  TeamWorkspacePools.org_spend_caps(repo, sql, org_id, effective_checked_at),
                pool_remaining: pool_rem,
                pool_grant_pending: pool_grant_pending,
                member_cap_blocks: member_cap_blocks,
                member_remaining: member_rem,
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

  defp standard_repo_availability(repo, sql, account_id, checked_at, resource_kind, estimated) do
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
          AND #{Credits.pays_for_sql("$3")}
        """,
        [account_id, checked_at, to_string(resource_kind)]
      )

    balance =
      case result.rows do
        [[balance, _policies] | _] -> normalize_number(balance)
        [[balance] | _] -> normalize_number(balance)
        [] -> 0
        _ -> 0
      end

    policies =
      case result.rows do
        [[_balance, policies] | _] when is_list(policies) -> normalize_policies(policies)
        [[_balance, policies] | _] when is_binary(policies) -> decode_policies(policies)
        _ -> []
      end

    entitlement_policy = Policy.merge_active(policies)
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
            resource_kind,
            estimated
          )

        :not_shared ->
          %{
            balance_snapshot: balance,
            account_status: account_status,
            entitlement_mode: entitlement_mode,
            entitlement_policy: entitlement_policy
          }
      end
    else
      %{
        balance_snapshot: balance,
        account_status: account_status,
        entitlement_mode: entitlement_mode,
        entitlement_policy: entitlement_policy
      }
    end
  end

  defp shared_org_pool_availability(
         repo,
         sql,
         org_id,
         pool_id,
         checked_at,
         resource_kind,
         estimated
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
      {pool_rem, pool_grant_pending} =
        pool_turn(
          repo,
          sql,
          org_id,
          pool_id,
          pool_balance(repo, sql, pool_id, checked_at, resource_kind),
          estimated,
          checked_at,
          resource_kind
        )

      %{
        balance_snapshot: pool_rem,
        account_status: "active",
        entitlement_mode: :metered,
        entitlement_policy: Policy.default(),
        shared_team_pool: true,
        org_spend_caps: TeamWorkspacePools.org_spend_caps(repo, sql, org_id, checked_at),
        pool_remaining: pool_rem,
        pool_grant_pending: pool_grant_pending,
        checked_at: checked_at
      }
    end
  end

  defp result(attrs, snapshot, cache_hit, query_performed, duration, age_ms, ttl_ms) do
    estimated_credits = Map.get(attrs, :estimated_credits, 0)
    mode = normalize_mode(Map.get(attrs, :mode, :shadow))

    balance_snapshot =
      Map.get(snapshot, :balance_snapshot, Map.get(snapshot, "balance_snapshot", 0))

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
        Enum.find(Map.get(snapshot, :org_spend_caps, []), fn {_period, remaining} ->
          estimated_credits > remaining
        end)
      end

    reason =
      if cap_exceeded,
        do: "insufficient_credits",
        else: reason(account_status, entitlement_mode, balance_snapshot, estimated_credits)

    would_block = reason in ["missing_account", "account_inactive", "insufficient_credits"]
    allowed? = mode == :shadow or not would_block
    checked_at_val = Map.get(snapshot, :checked_at) || checked_at(attrs)

    team_workspace? = Map.get(snapshot, :team_workspace) == true
    shared_team_pool? = Map.get(snapshot, :shared_team_pool) == true

    exhaustion_scope =
      cond do
        cap_exceeded ->
          :org_spend_cap_exceeded

        reason == "insufficient_credits" and team_workspace? ->
          pool_remaining = Map.get(snapshot, :pool_remaining, 0)

          if estimated_credits > pool_remaining and Map.get(snapshot, :member_cap_blocks) != true do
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
      mode: mode,
      allowed?: allowed?,
      would_block: would_block,
      reason: reason,
      resource_kind: Map.get(attrs, :resource_kind),
      action: Map.get(attrs, :action),
      cache_hit: cache_hit,
      cache_age_ms: age_ms,
      cache_ttl_ms: ttl_ms,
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

  @doc false
  def cache_key(attrs) do
    key =
      if Map.has_key?(attrs, :resource_kind) or Map.has_key?(attrs, :action) or
           Map.has_key?(attrs, :mode) do
        {
          Map.fetch!(attrs, :billing_account_id),
          Map.get(attrs, :resource_kind, :unknown),
          Map.get(attrs, :action, :unknown),
          Map.get(attrs, :provider),
          Map.get(attrs, :sku),
          normalize_mode(Map.get(attrs, :mode, :shadow)),
          Map.get(attrs, :policy_cache_version, 0)
        }
      else
        {Map.fetch!(attrs, :billing_account_id), Map.get(attrs, :provider), Map.get(attrs, :sku)}
      end

    # A settled call never shares a cache entry with the account's own mode.
    case settlement(attrs) do
      nil -> key
      settlement -> {key, {:settlement, settlement}}
    end
  end

  defp state_availability(%{state: %State{} = state} = attrs) do
    account_id = Map.fetch!(attrs, :billing_account_id)
    at = checked_at(attrs)
    resource_kind = attrs[:resource_kind]

    %{
      balance_snapshot: Credits.available_credits(state.grants, account_id, at, resource_kind),
      account_status: Map.get(attrs, :account_status, "active"),
      entitlement_policy:
        state.grants
        |> Credits.active_policies(account_id, at, resource_kind)
        |> Policy.merge_active()
    }
  end

  defp reason("missing", _entitlement_mode, _balance, _estimated), do: "missing_account"

  defp reason(status, _entitlement_mode, _balance, _estimated) when status != "active",
    do: "account_inactive"

  defp reason(_status, :unlimited_metered, _balance, _estimated), do: "allowed_unlimited"

  defp reason(_status, _entitlement_mode, balance, estimated) when estimated > balance,
    do: "insufficient_credits"

  defp reason(_status, _entitlement_mode, _balance, _estimated), do: "allowed"

  defp checked_at(attrs) do
    attrs[:checked_at] || attrs[:metered_at] || SystemsClock.utc_now()
  end

  defp normalize_mode(:enforce), do: :enforce
  defp normalize_mode("enforce"), do: :enforce
  defp normalize_mode(_mode), do: :shadow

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
