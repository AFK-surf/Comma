defmodule BillingCore.TeamWorkspacePools do
  @moduledoc """
  Team Comma Workspace shared credit pool, per-member caps, binding watermarks,
  and usage window summaries.

  Lock order invariant:
  - `upsert_member_cap/1` locks `billing_accounts[pool_id] FOR NO KEY UPDATE`
    first, then `team_workspace_binding_watermarks` and
    `team_workspace_member_caps`.
  - `update_member_cap/3` and `suspend_member_cap/1` lock only
    `team_workspace_binding_watermarks` and `team_workspace_member_caps`
    (never locking `billing_accounts` afterwards).
  - Account provisioning (`Accounts.ensure_account/1`) runs before acquiring
    watermark/cap locks and uses the read-only fast path once present.
  """

  alias BillingCore.Accounts

  @default_credits_per_seat 80_000_000
  @default_member_cap_credits 80_000_000

  @spec default_credits_per_seat() :: pos_integer()
  def default_credits_per_seat, do: @default_credits_per_seat

  @spec default_member_cap_credits() :: pos_integer()
  def default_member_cap_credits, do: @default_member_cap_credits

  @spec pool_billing_account_id(String.t()) :: String.t()
  def pool_billing_account_id(org_id) when is_binary(org_id), do: "ba_team_pool_" <> org_id

  @spec org_billing_account_id(String.t()) :: String.t()
  def org_billing_account_id(org_id) when is_binary(org_id), do: "ba_teams_" <> org_id

  @spec member_billing_account_id(String.t()) :: String.t()
  def member_billing_account_id(workspace_id) when is_binary(workspace_id),
    do: "ba_team_ws_" <> workspace_id

  @spec team_workspace_account?(term()) :: boolean()
  def team_workspace_account?(account_id) when is_binary(account_id),
    do: String.starts_with?(account_id, "ba_team_ws_")

  def team_workspace_account?(_), do: false

  @spec team_pool_account?(term()) :: boolean()
  def team_pool_account?(account_id) when is_binary(account_id),
    do: String.starts_with?(account_id, "ba_team_pool_")

  def team_pool_account?(_), do: false

  @spec team_managed_account?(term()) :: boolean()
  def team_managed_account?(account_id),
    do: team_workspace_account?(account_id) or team_pool_account?(account_id)

  @spec org_account?(term()) :: boolean()
  def org_account?(account_id) when is_binary(account_id) do
    String.starts_with?(account_id, "ba_teams_") or String.starts_with?(account_id, "bridge-ba-")
  end

  def org_account?(_), do: false

  @spec org_id_from_teams_account(term()) :: {:ok, String.t()} | :error
  def org_id_from_teams_account("ba_teams_" <> org_id) when org_id != "", do: {:ok, org_id}
  def org_id_from_teams_account(_), do: :error

  @doc """
  The organization that owns an org billing account: `ba_teams_<org_id>`
  without a query, or the `product_owner_id` of a legacy `bridge-ba-*`
  account whose surface is `bridge` and owner type is `organization`.
  """
  @spec resolve_org_id_for_billing_account(Ecto.Repo.t(), term(), module()) ::
          {:ok, String.t()} | :error
  def resolve_org_id_for_billing_account(repo, account_id, sql \\ Ecto.Adapters.SQL)

  def resolve_org_id_for_billing_account(_repo, "ba_teams_" <> org_id, _sql) when org_id != "",
    do: {:ok, org_id}

  def resolve_org_id_for_billing_account(repo, "bridge-ba-" <> rest = account_id, sql)
      when rest != "" do
    case sql.query!(
           repo,
           """
           SELECT product_owner_id FROM billing_accounts
           WHERE id = $1 AND surface = 'bridge' AND product_owner_type = 'organization'
           """,
           [account_id]
         ).rows do
      [[org_id]] when is_binary(org_id) and org_id != "" -> {:ok, org_id}
      _ -> :error
    end
  end

  def resolve_org_id_for_billing_account(_repo, _account_id, _sql), do: :error

  @doc """
  Resolves the organization billing account of `org_id`: the `bridge`
  account owned by the organization (`ba_teams_<org_id>` or legacy
  `bridge-ba-*`). When the organization owns several, the pool's recorded
  account must be one of them. Without an owned account, it is the pool's
  recorded account or `ba_teams_<org_id>`.

  `:timeout` bounds each of its two queries.
  """
  @spec resolve_org_billing_account_id(String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :ambiguous_org_billing_account}
  def resolve_org_billing_account_id(org_id, opts \\ []) when is_binary(org_id) do
    repo = Keyword.get(opts, :repo) || default_repo()
    sql = Keyword.get(opts, :sql_runner) || Ecto.Adapters.SQL
    query_opts = Keyword.take(opts, [:timeout])
    owned = owned_org_billing_account_ids(repo, org_id, sql, query_opts)
    mapped = pool_org_billing_account_id(repo, org_id, sql, query_opts)
    owned_account_choice(owned, mapped, org_billing_account_id(org_id))
  end

  defp owned_account_choice([], mapped, placeholder), do: {:ok, mapped || placeholder}
  defp owned_account_choice([account_id], _mapped, _placeholder), do: {:ok, account_id}

  defp owned_account_choice(many, mapped, _placeholder) do
    if mapped in many, do: {:ok, mapped}, else: {:error, :ambiguous_org_billing_account}
  end

  @typedoc """
  What billing records for an account id: absent, a `bridge` organization
  account of `owner_org_id`, or any other account.
  """
  @type account_owner :: :missing | {:bridge_org, String.t()} | :other

  @doc """
  The one decision of which billing account funds an organization's Team
  Workspace pool, for the grant writes (`TeamWorkspacePool`) and the Comma
  Admin reads alike. Pure: the caller reads its inputs.

    * `cft_account` - the account the caller names (CFT's
      `org.billing_account_id`); nil, `""`, or the `ba_teams_<org>`
      placeholder name none.
    * `owned` - the `bridge` accounts that `org_id` owns.
    * `owners` - what billing records (`billing_account_owners/3`) for the
      candidate accounts: `cft_account`, `mapped`, and the placeholder
      (`decision_candidates/3`). An id it lacks counts as `:missing`.
    * `mapped` - the account the org's pool records, or nil without a pool.

  Step 1 picks the target. With no account named: as
  `resolve_org_billing_account_id/2`. With one named: it when the org owns
  it (`:existing`); a legacy `bridge-ba-*` that billing does not know while
  the org owns nothing (`:create_legacy_bridge`); otherwise
  `:org_billing_account_mismatch`. Step 2 checks the target, whichever way
  it was picked: a pool recorded on another account than the target or the
  placeholder is a mismatch, as a pool moves only off the placeholder
  (`ensure_pool/3`); and a target that billing records for anything but a
  `bridge` account of this org (another org, another surface) is a
  mismatch. A target billing does not know yet is allowed.
  """
  @spec decide_org_billing_account(
          String.t(),
          String.t() | nil,
          [String.t()],
          %{optional(String.t()) => account_owner()},
          String.t() | nil
        ) ::
          {:ok, String.t(), :existing | :create_legacy_bridge}
          | {:error, :org_billing_account_mismatch | :ambiguous_org_billing_account}
  def decide_org_billing_account(org_id, cft_account, owned, owners, mapped) do
    placeholder = org_billing_account_id(org_id)
    cft_owner = Map.get(owners, cft_account, :missing)

    target =
      cond do
        cft_account in [nil, "", placeholder] ->
          with {:ok, account_id} <- owned_account_choice(owned, mapped, placeholder),
               do: {:ok, account_id, :existing}

        cft_owner == {:bridge_org, org_id} ->
          {:ok, cft_account, :existing}

        cft_owner == :missing and owned == [] and String.starts_with?(cft_account, "bridge-ba-") and
            cft_account != "bridge-ba-" ->
          {:ok, cft_account, :create_legacy_bridge}

        true ->
          {:error, :org_billing_account_mismatch}
      end

    with {:ok, account_id, _kind} <- target,
         true <- mapped in [nil, placeholder, account_id],
         owner when owner in [:missing, {:bridge_org, org_id}] <-
           Map.get(owners, account_id, :missing) do
      target
    else
      {:error, _reason} = error -> error
      _ -> {:error, :org_billing_account_mismatch}
    end
  end

  @doc "The accounts whose owners `decide_org_billing_account/5` reads."
  @spec decision_candidates(String.t(), String.t() | nil, String.t() | nil) :: [String.t()]
  def decision_candidates(org_id, cft_account, mapped),
    do: Enum.filter([cft_account, mapped, org_billing_account_id(org_id)], &is_binary/1)

  @doc "What billing records for each of `account_ids` (`t:account_owner/0`)."
  @spec billing_account_owners(Ecto.Repo.t(), [String.t()], module()) ::
          %{optional(String.t()) => account_owner()}
  def billing_account_owners(repo, account_ids, sql \\ Ecto.Adapters.SQL) do
    ids = account_ids |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq()

    found =
      case ids do
        [] ->
          %{}

        ids ->
          sql.query!(
            repo,
            """
            SELECT id, surface, product_owner_type, product_owner_id
            FROM billing_accounts WHERE id = ANY($1::text[])
            """,
            [ids]
          ).rows
          |> Map.new(fn
            [id, "bridge", "organization", owner_id] -> {id, {:bridge_org, owner_id}}
            [id | _] -> {id, :other}
          end)
      end

    Map.new(ids, &{&1, Map.get(found, &1, :missing)})
  end

  @doc "The `bridge` organization accounts owned by `org_id` (at most 3, sorted)."
  @spec owned_org_billing_account_ids(Ecto.Repo.t(), String.t(), module(), keyword()) ::
          [String.t()]
  def owned_org_billing_account_ids(repo, org_id, sql \\ Ecto.Adapters.SQL, query_opts \\ []) do
    run_sql!(
      sql,
      repo,
      """
      SELECT id FROM billing_accounts
      WHERE surface = 'bridge' AND product_owner_type = 'organization'
        AND product_owner_id = $1
      ORDER BY id
      LIMIT 3
      """,
      [org_id],
      query_opts
    ).rows
    |> List.flatten()
  end

  @doc "The organization account recorded on the org's pool, or `nil` without a pool."
  @spec pool_org_billing_account_id(Ecto.Repo.t(), String.t(), module(), keyword()) ::
          String.t() | nil
  def pool_org_billing_account_id(repo, org_id, sql \\ Ecto.Adapters.SQL, query_opts \\ []) do
    case run_sql!(
           sql,
           repo,
           "SELECT org_billing_account_id FROM team_workspace_pools WHERE org_id = $1",
           [org_id],
           query_opts
         ).rows do
      [[account_id]] -> account_id
      [] -> nil
    end
  end

  # A `sql_runner` may implement only `query!/3`; options go to `query!/4`.
  defp run_sql!(sql, repo, statement, params, []), do: sql.query!(repo, statement, params)

  defp run_sql!(sql, repo, statement, params, query_opts),
    do: sql.query!(repo, statement, params, query_opts)

  @doc """
  Resolves the shared team workspace pool for a CFT organization billing account
  (`ba_teams_<org_id>` or legacy `bridge-ba-*`) with a provisioned
  `team_workspace_pools` row.

  Callers check whether the org account carries an active `unlimited_metered`
  entitlement (e.g. legacy `bridge_platform_unlimited`) before routing to the
  shared pool so existing orgs stay untouched until manually switched.
  """
  @spec find_shared_org_pool(Ecto.Repo.t(), module(), term()) ::
          {:ok, %{org_id: String.t(), pool_billing_account_id: String.t()}} | :not_shared
  def find_shared_org_pool(repo, sql, account_id) when is_binary(account_id) do
    case org_id_from_teams_account(account_id) do
      {:ok, org_id} ->
        case sql.query!(
               repo,
               """
               SELECT p.org_id, p.pool_billing_account_id
               FROM team_workspace_pools p
               JOIN billing_accounts a ON a.id = $1
               WHERE p.org_id = $2
                 AND a.surface = 'bridge'
               LIMIT 1
               """,
               [account_id, org_id]
             ).rows do
          [[found_org_id, pool_id]] ->
            {:ok, %{org_id: found_org_id, pool_billing_account_id: pool_id}}

          _ ->
            :not_shared
        end

      :error ->
        if String.starts_with?(account_id, "bridge-ba-") do
          case sql.query!(
                 repo,
                 """
                 SELECT p.org_id, p.pool_billing_account_id
                 FROM team_workspace_pools p
                 JOIN billing_accounts a ON a.id = $1
                 WHERE p.org_billing_account_id = $1
                   AND a.surface = 'bridge'
                 LIMIT 1
                 """,
                 [account_id]
               ).rows do
            [[found_org_id, pool_id]] ->
              {:ok, %{org_id: found_org_id, pool_billing_account_id: pool_id}}

            _ ->
              :not_shared
          end
        else
          :not_shared
        end
    end
  end

  def find_shared_org_pool(_repo, _sql, _account_id), do: :not_shared

  @doc "Return the current UTC day and month charge totals for an organization."
  def org_period_spend(repo, org_id, %DateTime{} = at, sql \\ Ecto.Adapters.SQL) do
    %{daily: {day_start, day_end}, monthly: {month_start, month_end}} = org_spend_periods(at)

    [[daily, monthly]] =
      sql.query!(
        repo,
        """
        WITH accounts AS (
          SELECT org_billing_account_id AS id FROM team_workspace_pools WHERE org_id = $1
          UNION
          SELECT $6::text
          UNION
          SELECT member_billing_account_id FROM team_workspace_member_caps WHERE org_id = $1
        ), totals AS (
          SELECT SUM(charged_credits) FILTER (WHERE inserted_at >= $2 AND inserted_at < $3) AS daily,
                 SUM(charged_credits) AS monthly
          FROM credit_ledger
          WHERE org_id = $1 AND inserted_at >= $4 AND inserted_at < $5
          UNION ALL
          SELECT historical.*
          FROM accounts a
          CROSS JOIN LATERAL (
            SELECT SUM(charged_credits) FILTER (WHERE inserted_at >= $2 AND inserted_at < $3),
                   SUM(charged_credits)
            FROM credit_ledger
            WHERE org_id IS NULL AND billing_account_id = a.id
              AND inserted_at >= $4 AND inserted_at < $5
          ) historical
        )
        SELECT COALESCE(SUM(daily), 0), COALESCE(SUM(monthly), 0) FROM totals
        """,
        [org_id, day_start, day_end, month_start, month_end, org_billing_account_id(org_id)]
      ).rows

    %{daily_used_credits: to_int(daily), monthly_used_credits: to_int(monthly)}
  end

  @doc false
  def org_spend_periods(%DateTime{} = at) do
    day = at |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_date()
    month = Date.beginning_of_month(day)

    %{
      daily: {utc_midnight(day), utc_midnight(Date.add(day, 1))},
      monthly: {utc_midnight(month), utc_midnight(Date.add(Date.end_of_month(month), 1))}
    }
  end

  defp utc_midnight(date), do: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")

  @doc false
  def org_spend_caps(repo, sql, org_id, at) do
    case sql.query!(
           repo,
           """
           SELECT daily_spend_cap_credits, monthly_spend_cap_credits
           FROM team_workspace_pools WHERE org_id = $1
           """,
           [org_id]
         ).rows do
      [[daily, monthly]] when not is_nil(daily) or not is_nil(monthly) ->
        spend = org_period_spend(repo, org_id, at, sql)

        for {period, cap, used} <- [
              {:daily, daily, spend.daily_used_credits},
              {:monthly, monthly, spend.monthly_used_credits}
            ],
            not is_nil(cap),
            do: {period, max(cap - used, 0)}

      _ ->
        []
    end
  end

  @spec ensure_pool(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def ensure_pool(org_id, org_billing_account_id, opts \\ [])

  def ensure_pool(org_id, org_billing_account_id, opts)
      when is_binary(org_id) and org_id != "" and is_binary(org_billing_account_id) and
             org_billing_account_id != "" do
    repo = Keyword.get(opts, :repo) || default_repo()
    sql = Keyword.get(opts, :sql_runner) || Ecto.Adapters.SQL
    pool_id = pool_billing_account_id(org_id)

    # A derived `ba_teams_<org>` is only a placeholder: a new pool records the
    # account the organization really owns (legacy orgs own `bridge-ba-*`).
    org_billing_account_id =
      with true <- org_billing_account_id == org_billing_account_id(org_id),
           {:ok, resolved} <- resolve_org_billing_account_id(org_id, repo: repo, sql_runner: sql) do
        resolved
      else
        _ -> org_billing_account_id
      end

    placeholder = org_billing_account_id(org_id)

    # A pool that older issuers recorded on the placeholder moves to the
    # legacy `bridge-ba-*` account the organization owns.
    {conflict_sql, conflict_params} =
      if String.starts_with?(org_billing_account_id, "bridge-ba-") and
           org_billing_account_id in owned_org_billing_account_ids(repo, org_id, sql) do
        {"""
         DO UPDATE SET org_billing_account_id = EXCLUDED.org_billing_account_id, updated_at = now()
         WHERE team_workspace_pools.org_billing_account_id = $6
         """, [placeholder]}
      else
        {"DO NOTHING", []}
      end

    with :ok <-
           Accounts.ensure_account(%{
             repo: repo,
             sql_runner: sql,
             billing_account_id: pool_id,
             surface: "comma_team_pool",
             required_surface: "comma_team_pool",
             product_owner_type: "organization_team_pool",
             product_owner_id: org_id,
             enforce_product_owner_identity: true
           }) do
      sql.query!(
        repo,
        """
        INSERT INTO team_workspace_pools (
          org_id, pool_billing_account_id, org_billing_account_id,
          default_member_cap_credits, credits_per_seat, inserted_at, updated_at
        ) VALUES ($1, $2, $3, $4, $5, now(), now())
        ON CONFLICT (org_id) #{conflict_sql}
        """,
        [
          org_id,
          pool_id,
          org_billing_account_id,
          @default_member_cap_credits,
          @default_credits_per_seat
        ] ++ conflict_params
      )

      [[r_org_id, r_pool_id, r_org_ba_id, default_cap, credits_per_seat, inserted_at, updated_at]] =
        sql.query!(
          repo,
          """
          SELECT org_id, pool_billing_account_id, org_billing_account_id,
                 default_member_cap_credits, credits_per_seat, inserted_at, updated_at
          FROM team_workspace_pools
          WHERE org_id = $1
          """,
          [org_id]
        ).rows

      {:ok,
       %{
         org_id: r_org_id,
         pool_billing_account_id: r_pool_id,
         org_billing_account_id: r_org_ba_id,
         default_member_cap_credits: to_int(default_cap),
         credits_per_seat: to_int(credits_per_seat),
         inserted_at: inserted_at,
         updated_at: updated_at
       }}
    end
  end

  def ensure_pool(_, _, _), do: {:error, :invalid_pool_identity}

  @doc false
  def recompute_pool_balance!(repo, pool_id, at, sql \\ Ecto.Adapters.SQL) do
    balance = pool_balance_at(repo, sql, pool_id, at)

    sql.query!(
      repo,
      """
      INSERT INTO credit_balances (billing_account_id, balance_credits, updated_at)
      VALUES ($1, $2, now())
      ON CONFLICT (billing_account_id)
      DO UPDATE SET balance_credits = EXCLUDED.balance_credits, updated_at = now()
      """,
      [pool_id, balance]
    )

    balance
  end

  @doc """
  Reconciles the pool windows whose credits a payment refund or dispute counted
  while the media job of `held` still held some of them. The caller has released
  the holds and owns the pool's account lock.
  """
  def reconcile_released_holds!(_repo, %{reconcile_grant_ids: []}), do: :ok

  def reconcile_released_holds!(repo, held) do
    SystemsRuntime.fetch_env!(:billing_core, :pool_release_callback).reconcile_released_holds!(
      repo,
      held.payer_id,
      held.reconcile_grant_ids,
      "media_job:" <> held.job_id,
      held.now
    )
  end

  @doc false
  def pool_balance_at(repo, sql, pool_id, at) do
    [[balance]] =
      sql.query!(
        repo,
        """
        SELECT COALESCE(SUM(GREATEST(remaining_credits - held_credits, 0)), 0)::bigint
        FROM credit_grants
        WHERE billing_account_id = $1
          AND status = 'active'
          AND valid_from <= $2
          AND (expires_at IS NULL OR expires_at > $2)
        """,
        [pool_id, at]
      ).rows

    to_int(balance)
  end

  @spec upsert_member_cap(map()) :: {:ok, map()} | {:error, :stale_binding_version | term()}
  def upsert_member_cap(attrs) when is_map(attrs) do
    repo = attrs[:repo] || default_repo()
    sql = attrs[:sql_runner] || Ecto.Adapters.SQL

    with {:ok, member_id} <- req_str(attrs, :member_billing_account_id),
         {:ok, pool_id} <- req_str(attrs, :pool_billing_account_id),
         {:ok, org_id} <- req_str(attrs, :org_id),
         {:ok, bft_user_id} <- req_str(attrs, :bft_user_id),
         {:ok, comma_user_id} <- req_str(attrs, :comma_user_id),
         {:ok, workspace_id} <- req_str(attrs, :workspace_id),
         :ok <- validate_member_account_id(member_id, workspace_id),
         {:ok, binding_id} <- req_str(attrs, :binding_id),
         {:ok, binding_version} <- req_pos_int(attrs, :binding_version),
         {:ok, cap_opt} <- validate_optional_cap(Map.get(attrs, :cap_credits)),
         :ok <-
           Accounts.ensure_account(%{
             repo: repo,
             sql_runner: sql,
             billing_account_id: member_id,
             surface: "comma",
             required_surface: "comma",
             product_owner_type: "workspace",
             product_owner_id: workspace_id,
             enforce_product_owner_identity: true
           }),
         # `ensure_pool/3` resolves the placeholder to the owned org account.
         {:ok, pool} <-
           ensure_pool(org_id, org_billing_account_id(org_id), repo: repo, sql_runner: sql) do
      if pool.pool_billing_account_id != pool_id do
        {:error, :pool_billing_account_mismatch}
      else
        actor_user_id = Map.get(attrs, :actor_user_id)
        explicit_at = Map.get(attrs, :at)
        now = explicit_at || SystemsClock.utc_now()

        run_tx(repo, fn ->
          # Lock order: billing_accounts[pool_id] FOR NO KEY UPDATE -> watermarks -> member_caps
          sql.query!(
            repo,
            "SELECT id FROM billing_accounts WHERE id = $1 FOR NO KEY UPDATE",
            [pool_id]
          )

          case check_and_upsert_watermark(
                 repo,
                 sql,
                 org_id,
                 bft_user_id,
                 binding_id,
                 binding_version,
                 "provision",
                 workspace_id,
                 now
               ) do
            :ok ->
              existing_cap =
                sql.query!(
                  repo,
                  """
                  SELECT member_billing_account_id, pool_billing_account_id, org_id,
                         bft_user_id, comma_user_id, workspace_id,
                         binding_id, binding_version, cap_credits, cap_is_custom,
                         status, suspended_at, updated_by_user_id, inserted_at, updated_at,
                         version_history
                  FROM team_workspace_member_caps
                  WHERE member_billing_account_id = $1
                  FOR UPDATE
                  """,
                  [member_id]
                ).rows

              case existing_cap do
                [[_, ex_pool, ex_org, ex_bft, _, _, _, _, _, _, _, _, _, _, _, _]]
                when ex_pool != pool_id or ex_org != org_id or ex_bft != bft_user_id ->
                  {:error, :member_cap_owner_mismatch}

                [[_, _, _, _, _, _, ^binding_id, ex_ver, _, _, "active", _, _, _, _, _] = row]
                when ex_ver == binding_version ->
                  # Idempotent same-version replay: return existing row without overwriting
                  # any admin-adjusted cap_credits.
                  {:ok, row_to_member_cap(Enum.take(row, 15))}

                existing_rows ->
                  # Suspend any previously active workspace cap for this (org_id, bft_user_id)
                  # before activating the new workspace_id (rebind preserves usage windows),
                  # and seal open version_history intervals on those suspended rows.
                  prev_active_rows =
                    sql.query!(
                      repo,
                      """
                      SELECT member_billing_account_id, version_history
                      FROM team_workspace_member_caps
                      WHERE org_id = $1
                        AND bft_user_id = $2
                        AND member_billing_account_id <> $3
                        AND status = 'active'
                      FOR UPDATE
                      """,
                      [org_id, bft_user_id, member_id]
                    ).rows

                  # Capture seal timestamp AFTER acquiring `FOR UPDATE` on previous
                  # active caps so any concurrent `FeeControl.authorize` (`FOR SHARE`)
                  # that completed before rebind has `authorized_at <= seal_at`.
                  seal_at =
                    case explicit_at do
                      %DateTime{} = at -> at
                      _ -> SystemsClock.utc_now()
                    end

                  Enum.each(prev_active_rows, fn [prev_mid, prev_hist] ->
                    sealed = seal_version_history(prev_hist, seal_at)

                    sql.query!(
                      repo,
                      """
                      UPDATE team_workspace_member_caps
                      SET status = 'suspended',
                          suspended_at = COALESCE(suspended_at, $2),
                          version_history = $3,
                          updated_at = $2
                      WHERE member_billing_account_id = $1
                      """,
                      [prev_mid, seal_at, sealed]
                    )
                  end)

                  prior_history =
                    case existing_rows do
                      [[_, _, _, _, _, _, _, _, _, _, _, _, _, _, _, hist]] -> hist
                      _ -> []
                    end

                  next_history =
                    append_provision_version_history(prior_history, binding_version, seal_at)

                  {cap_credits, cap_is_custom} =
                    case cap_opt do
                      nil -> {pool.default_member_cap_credits, false}
                      custom -> {custom, true}
                    end

                  rows =
                    sql.query!(
                      repo,
                      """
                      INSERT INTO team_workspace_member_caps (
                        member_billing_account_id, pool_billing_account_id, org_id,
                        bft_user_id, comma_user_id, workspace_id,
                        binding_id, binding_version, cap_credits, cap_is_custom,
                        status, suspended_at, version_history, updated_by_user_id, inserted_at, updated_at
                      ) VALUES (
                        $1, $2, $3, $4, $5, $6, $7, $8, $9, $10,
                        'active', NULL, $14, $11, $12, $12
                      )
                      ON CONFLICT (member_billing_account_id) DO UPDATE
                      SET comma_user_id = EXCLUDED.comma_user_id,
                          binding_id = EXCLUDED.binding_id,
                          binding_version = EXCLUDED.binding_version,
                          cap_credits = CASE
                            WHEN $13 THEN EXCLUDED.cap_credits
                            WHEN team_workspace_member_caps.cap_is_custom THEN team_workspace_member_caps.cap_credits
                            ELSE EXCLUDED.cap_credits
                          END,
                          cap_is_custom = CASE
                            WHEN $13 THEN TRUE
                            ELSE team_workspace_member_caps.cap_is_custom
                          END,
                          status = 'active',
                          suspended_at = NULL,
                          version_history = EXCLUDED.version_history,
                          updated_by_user_id = COALESCE(EXCLUDED.updated_by_user_id, team_workspace_member_caps.updated_by_user_id),
                          updated_at = EXCLUDED.updated_at
                      WHERE team_workspace_member_caps.org_id = EXCLUDED.org_id
                        AND team_workspace_member_caps.pool_billing_account_id = EXCLUDED.pool_billing_account_id
                        AND team_workspace_member_caps.bft_user_id = EXCLUDED.bft_user_id
                      RETURNING member_billing_account_id, pool_billing_account_id, org_id,
                                bft_user_id, comma_user_id, workspace_id,
                                binding_id, binding_version, cap_credits, cap_is_custom,
                                status, suspended_at, updated_by_user_id, inserted_at, updated_at
                      """,
                      [
                        member_id,
                        pool_id,
                        org_id,
                        bft_user_id,
                        comma_user_id,
                        workspace_id,
                        binding_id,
                        binding_version,
                        cap_credits,
                        cap_is_custom,
                        actor_user_id,
                        seal_at,
                        not is_nil(cap_opt),
                        next_history
                      ]
                    ).rows

                  case rows do
                    [row] -> {:ok, row_to_member_cap(row)}
                    [] -> {:error, :member_cap_owner_mismatch}
                  end
              end

            {:error, reason} ->
              {:error, reason}
          end
        end)
      end
    end
  end

  def upsert_member_cap(_), do: {:error, :invalid_member_cap}

  @spec update_member_cap(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, :not_found | :invalid_cap | term()}
  def update_member_cap(org_id, bft_user_id, opts \\ [])
      when is_binary(org_id) and is_binary(bft_user_id) and is_list(opts) do
    repo = Keyword.get(opts, :repo) || default_repo()
    sql = Keyword.get(opts, :sql_runner) || Ecto.Adapters.SQL
    reset_to_default? = Keyword.get(opts, :reset_to_default, false) == true
    actor_user_id = Keyword.get(opts, :actor_user_id)
    now = Keyword.get(opts, :at) || SystemsClock.utc_now()

    with {:ok, mode} <-
           validate_update_cap_opts(reset_to_default?, Keyword.get(opts, :cap_credits)) do
      run_tx(repo, fn ->
        case sql.query!(
               repo,
               """
               SELECT member_billing_account_id
               FROM team_workspace_member_caps
               WHERE org_id = $1 AND bft_user_id = $2 AND status = 'active'
               FOR UPDATE
               """,
               [org_id, bft_user_id]
             ).rows do
          [[member_id]] ->
            {cap_credits, cap_is_custom} =
              case mode do
                :reset_to_default ->
                  default_cap =
                    case sql.query!(
                           repo,
                           "SELECT default_member_cap_credits FROM team_workspace_pools WHERE org_id = $1",
                           [org_id]
                         ).rows do
                      [[val]] -> to_int(val)
                      [] -> @default_member_cap_credits
                    end

                  {default_cap, false}

                {:custom, cap} ->
                  {cap, true}
              end

            row =
              sql.query!(
                repo,
                """
                UPDATE team_workspace_member_caps
                SET cap_credits = $2,
                    cap_is_custom = $3,
                    updated_by_user_id = $4,
                    updated_at = $5
                WHERE member_billing_account_id = $1
                RETURNING member_billing_account_id, pool_billing_account_id, org_id,
                          bft_user_id, comma_user_id, workspace_id,
                          binding_id, binding_version, cap_credits, cap_is_custom,
                          status, suspended_at, updated_by_user_id, inserted_at, updated_at
                """,
                [member_id, cap_credits, cap_is_custom, actor_user_id, now]
              ).rows
              |> hd()

            {:ok, row_to_member_cap(row)}

          [] ->
            {:error, :not_found}
        end
      end)
    end
  end

  @spec suspend_member_cap(map()) :: :ok | {:error, :stale_binding_version | term()}
  def suspend_member_cap(attrs) when is_map(attrs) do
    repo = attrs[:repo] || default_repo()
    sql = attrs[:sql_runner] || Ecto.Adapters.SQL

    with {:ok, org_id} <- req_str(attrs, :org_id),
         {:ok, bft_user_id} <- req_str(attrs, :bft_user_id),
         {:ok, binding_id} <- req_str(attrs, :binding_id),
         {:ok, binding_version} <- req_pos_int(attrs, :binding_version) do
      workspace_id = Map.get(attrs, :workspace_id)
      explicit_at = Map.get(attrs, :at)
      watermark_at = explicit_at || SystemsClock.utc_now()

      run_tx(repo, fn ->
        case check_and_upsert_watermark(
               repo,
               sql,
               org_id,
               bft_user_id,
               binding_id,
               binding_version,
               "suspend",
               workspace_id,
               watermark_at
             ) do
          :ok ->
            target_rows =
              if is_binary(workspace_id) and workspace_id != "" do
                sql.query!(
                  repo,
                  """
                  SELECT member_billing_account_id, version_history
                  FROM team_workspace_member_caps
                  WHERE org_id = $1 AND bft_user_id = $2 AND workspace_id = $3
                  FOR UPDATE
                  """,
                  [org_id, bft_user_id, workspace_id]
                ).rows
              else
                sql.query!(
                  repo,
                  """
                  SELECT member_billing_account_id, version_history
                  FROM team_workspace_member_caps
                  WHERE org_id = $1 AND bft_user_id = $2 AND status = 'active'
                  FOR UPDATE
                  """,
                  [org_id, bft_user_id]
                ).rows
              end

            # Capture seal timestamp AFTER acquiring `FOR UPDATE` on the member
            # cap row so any concurrent `FeeControl.authorize` (`FOR SHARE`) that
            # completed before us has `authorized_at <= seal_at`.
            seal_at =
              case explicit_at do
                %DateTime{} = at -> at
                _ -> SystemsClock.utc_now()
              end

            Enum.each(target_rows, fn [mid, hist] ->
              sealed = seal_version_history(hist, seal_at)

              sql.query!(
                repo,
                """
                UPDATE team_workspace_member_caps
                SET status = 'suspended',
                    suspended_at = COALESCE(suspended_at, $2),
                    version_history = $3,
                    updated_at = $2
                WHERE member_billing_account_id = $1
                """,
                [mid, seal_at, sealed]
              )
            end)

            :ok

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end
  end

  def suspend_member_cap(_), do: {:error, :invalid_suspend_request}

  @doc false
  def calendar_month_usage_sql(org_id, at, member_filter) do
    {month_start, next_month} = utc_month_sql(at)

    """
    SELECT caps.bft_user_id,
           COALESCE(SUM(l.charged_credits), 0)::bigint AS used_credits,
           COALESCE(SUM(l.charged_credits - l.grace_credits), 0)::bigint AS pool_debited_credits
    FROM team_workspace_member_caps caps
    LEFT JOIN credit_ledger l ON l.billing_account_id = caps.member_billing_account_id
      AND l.inserted_at >= #{month_start}
      AND l.inserted_at < #{next_month}
    WHERE caps.org_id = #{org_id} AND (#{member_filter})
    GROUP BY caps.bft_user_id
    """
  end

  defp utc_month_sql(at) do
    month_start = "date_trunc('month', #{at}::timestamptz AT TIME ZONE 'UTC')"

    {"(#{month_start} AT TIME ZONE 'UTC')",
     "((#{month_start} + interval '1 month') AT TIME ZONE 'UTC')"}
  end

  @doc """
  The org's service window that contains `at`: `{:ok, period_start, period_end}`,
  or `:none` when the org has no window there. It is the window that member caps
  and the pool usage of `get_org_usage_snapshot/3` count in.
  """
  @spec current_window(String.t(), DateTime.t(), keyword()) ::
          {:ok, DateTime.t(), DateTime.t()} | :none
  def current_window(org_id, %DateTime{} = at, opts \\ []) when is_binary(org_id) do
    repo = Keyword.get(opts, :repo) || default_repo()
    sql = Keyword.get(opts, :sql_runner) || Ecto.Adapters.SQL

    case sql.query!(
           repo,
           """
           SELECT period_start, period_end
           FROM team_workspace_pool_windows
           WHERE org_id = $1 AND period_start <= $2 AND period_end > $2
           ORDER BY period_start DESC
           LIMIT 1
           """,
           [org_id, at]
         ).rows do
      [[period_start, period_end]] -> {:ok, parse_dt(period_start), parse_dt(period_end)}
      [] -> :none
    end
  end

  @max_listed_windows 36

  @doc """
  Lists the org's pool windows around `at` in ascending `period_start` order:
  at most `:past` (default 12) ended windows and at most `:upcoming`
  (default 36) current and future windows, each capped at #{@max_listed_windows}.
  Each window carries its allocations and, for issued allocations, the grant's
  metadata.
  """
  @spec list_org_pool_windows(String.t(), keyword()) :: {:ok, map()}
  def list_org_pool_windows(org_id, opts \\ []) when is_binary(org_id) and org_id != "" do
    repo = Keyword.get(opts, :repo) || default_repo()
    sql = Keyword.get(opts, :sql_runner) || Ecto.Adapters.SQL
    at = Keyword.get(opts, :at) || SystemsClock.utc_now()
    past = clamp_window_count(Keyword.get(opts, :past, 12))
    upcoming = clamp_window_count(Keyword.get(opts, :upcoming, @max_listed_windows))

    windows =
      sql.query!(
        repo,
        """
        (SELECT id, cycle_id, window_index, period_start, period_end
         FROM team_workspace_pool_windows
         WHERE org_id = $1 AND period_end <= $2
         ORDER BY period_start DESC
         LIMIT $3)
        UNION ALL
        (SELECT id, cycle_id, window_index, period_start, period_end
         FROM team_workspace_pool_windows
         WHERE org_id = $1 AND period_end > $2
         ORDER BY period_start ASC
         LIMIT $4)
        ORDER BY period_start ASC
        """,
        [org_id, at, past, upcoming]
      ).rows
      |> Enum.map(fn [id, cycle_id, idx, p_start, p_end] ->
        %{
          id: id,
          cycle_id: cycle_id,
          window_index: idx,
          period_start: parse_dt(p_start),
          period_end: parse_dt(p_end)
        }
      end)

    allocations_by_window =
      case Enum.map(windows, & &1.id) do
        [] ->
          %{}

        window_ids ->
          sql.query!(
            repo,
            """
            SELECT a.window_id, a.id, a.provider, a.payment_key, a.invoice_id, a.cycle_id,
                   a.delta_credits, a.target_seats, a.status, a.grant_id, g.metadata,
                   a.inserted_at, a.updated_at
            FROM team_workspace_pool_allocations a
            LEFT JOIN credit_grants g ON g.id = a.grant_id
            WHERE a.org_id = $1 AND a.window_id = ANY($2::text[])
            ORDER BY a.inserted_at ASC, a.id ASC
            """,
            [org_id, window_ids]
          ).rows
          |> Enum.group_by(&hd/1, fn [
                                       _window_id,
                                       id,
                                       provider,
                                       payment_key,
                                       invoice_id,
                                       cycle_id,
                                       delta,
                                       seats,
                                       status,
                                       grant_id,
                                       metadata,
                                       inserted_at,
                                       updated_at
                                     ] ->
            %{
              id: id,
              provider: provider,
              payment_key: payment_key,
              invoice_id: invoice_id,
              cycle_id: cycle_id,
              delta_credits: to_int(delta),
              target_seats: seats,
              status: status,
              grant_id: grant_id,
              metadata: decode_json(metadata) || %{},
              inserted_at: parse_dt(inserted_at),
              updated_at: parse_dt(updated_at)
            }
          end)
      end

    {:ok,
     %{
       org_id: org_id,
       pool_billing_account_id: pool_billing_account_id(org_id),
       org_billing_account_id: pool_org_billing_account_id(repo, org_id, sql),
       windows:
         Enum.map(windows, &Map.put(&1, :allocations, Map.get(allocations_by_window, &1.id, [])))
     }}
  end

  defp clamp_window_count(n) when is_integer(n) and n >= 0, do: min(n, @max_listed_windows)
  defp clamp_window_count(_), do: @max_listed_windows

  @max_admin_summary_orgs 50
  @max_admin_grant_batches 200

  @doc """
  Billing summaries of a page of organizations (at most #{@max_admin_summary_orgs})
  for Comma Admin. `orgs` are `%{id: org_id, billing_account_id: cft_account}`
  with the account that CFT records for the org. Six indexed `ANY` reads with
  no per-org query:

    * `org_billing_account_id` - `decide_org_billing_account/5`, or nil with
      `account_error` (`:org_billing_account_mismatch` or
      `:ambiguous_org_billing_account`).
    * `legacy_unlimited` - that account has a valid `unlimited_metered` grant.
    * `coverage` - `TeamsAccess.batch_admin_summary/2` of that account, or nil
      when billing has no such account.
    * `pool` - `exists`, `pool_billing_account_id`, `credits_per_seat`,
      `default_member_cap_credits`, the current window `period_start` and
      `period_end` (nil without one), and the currently valid pool grants'
      `granted_credits`, `remaining_credits`, and `used_credits` (granted
      minus remaining).

  `{:ok, %{org_id => summary}}` or `{:error, :billing_unavailable}`.
  """
  @spec admin_org_billing_summaries([map()], keyword()) ::
          {:ok, %{optional(String.t()) => map()}} | {:error, :billing_unavailable}
  def admin_org_billing_summaries(orgs, opts \\ []) when is_list(orgs) do
    cft_accounts =
      orgs
      |> Enum.filter(&(is_binary(&1[:id]) and &1[:id] != ""))
      |> Map.new(&{&1.id, &1[:billing_account_id]})

    cond do
      cft_accounts == %{} ->
        {:ok, %{}}

      map_size(cft_accounts) > @max_admin_summary_orgs ->
        {:error, :billing_unavailable}

      true ->
        repo = Keyword.get(opts, :repo) || default_repo()
        at = Keyword.get(opts, :at) || SystemsClock.utc_now()
        admin_org_billing_summaries(repo, cft_accounts, at)
    end
  rescue
    _ -> {:error, :billing_unavailable}
  catch
    :exit, _ -> {:error, :billing_unavailable}
  end

  defp admin_org_billing_summaries(repo, cft_accounts, at) do
    ids = Map.keys(cft_accounts)
    q = fn sql, params -> Ecto.Adapters.SQL.query(repo, sql, params, timeout: 2_000) end

    with {:ok, %{rows: pool_rows}} <-
           q.(
             """
             SELECT org_id, pool_billing_account_id, org_billing_account_id,
                    credits_per_seat, default_member_cap_credits
             FROM team_workspace_pools
             WHERE org_id = ANY($1::text[])
             """,
             [ids]
           ),
         {:ok, %{rows: owned_rows}} <-
           q.(
             """
             SELECT product_owner_id, id FROM billing_accounts
             WHERE surface = 'bridge' AND product_owner_type = 'organization'
               AND product_owner_id = ANY($1::text[])
             ORDER BY product_owner_id, id
             """,
             [ids]
           ),
         pools = Map.new(pool_rows, fn [org_id | rest] -> {org_id, rest} end),
         owned = Enum.group_by(owned_rows, &hd/1, &List.last/1),
         mapped_by_org =
           Map.new(ids, fn org_id ->
             case Map.get(pools, org_id) do
               [_pool_account, org_account | _] -> {org_id, org_account}
               nil -> {org_id, nil}
             end
           end),
         {:ok, owners} <-
           account_owners(
             repo,
             Enum.flat_map(ids, fn org_id ->
               decision_candidates(
                 org_id,
                 Map.fetch!(cft_accounts, org_id),
                 Map.fetch!(mapped_by_org, org_id)
               )
             end)
           ),
         accounts =
           Map.new(ids, fn org_id ->
             mapped = Map.fetch!(mapped_by_org, org_id)
             cft_account = Map.fetch!(cft_accounts, org_id)

             {org_id,
              org_id
              |> decide_org_billing_account(
                cft_account,
                Map.get(owned, org_id, []),
                owners,
                mapped
              )
              |> drop_account_kind()}
           end),
         account_ids = for({_org, {:ok, id}} <- accounts, uniq: true, do: id),
         pool_account_ids = Enum.map(pool_rows, &Enum.at(&1, 1)),
         {:ok, %{rows: unlimited_rows}} <-
           q.(
             """
             SELECT DISTINCT billing_account_id FROM credit_grants
             WHERE billing_account_id = ANY($1::text[])
               AND status = 'active'
               AND valid_from <= $2
               AND (expires_at IS NULL OR expires_at > $2)
               AND policy_snapshot->'usage_credits'->>'mode' = 'unlimited_metered'
             """,
             [account_ids, at]
           ),
         {:ok, %{rows: balance_rows}} <-
           q.(
             """
             SELECT billing_account_id,
                    COALESCE(SUM(original_credits), 0)::bigint,
                    COALESCE(SUM(GREATEST(remaining_credits, 0)), 0)::bigint
             FROM credit_grants
             WHERE billing_account_id = ANY($1::text[])
               AND status = 'active'
               AND valid_from <= $2
               AND (expires_at IS NULL OR expires_at > $2)
             GROUP BY billing_account_id
             """,
             [pool_account_ids, at]
           ),
         {:ok, %{rows: window_rows}} <-
           q.(
             """
             SELECT DISTINCT ON (org_id) org_id, period_start, period_end
             FROM team_workspace_pool_windows
             WHERE org_id = ANY($1::text[]) AND period_start <= $2 AND period_end > $2
             ORDER BY org_id, period_start DESC
             """,
             [ids, at]
           ),
         {:ok, coverage} <- BillingCore.TeamsAccess.batch_admin_summary(account_ids, at) do
      unlimited = MapSet.new(unlimited_rows, &hd/1)
      balances = Map.new(balance_rows, fn [id, granted, rem] -> {id, {granted, rem}} end)

      windows =
        Map.new(window_rows, fn [org_id, p_start, p_end] -> {org_id, {p_start, p_end}} end)

      {:ok,
       Map.new(ids, fn org_id ->
         {account_id, account_error} =
           case Map.fetch!(accounts, org_id) do
             {:ok, account_id} -> {account_id, nil}
             {:error, reason} -> {nil, reason}
           end

         {org_id,
          %{
            org_billing_account_id: account_id,
            account_error: account_error,
            legacy_unlimited: MapSet.member?(unlimited, account_id),
            coverage: account_id && Map.get(coverage, account_id),
            pool: admin_pool_summary(org_id, Map.get(pools, org_id), balances, windows)
          }}
       end)}
    else
      _ -> {:error, :billing_unavailable}
    end
  end

  @doc """
  The organization billing account of `org_id` for Comma Admin, as the grant
  would fund it (`decide_org_billing_account/5` over what billing records),
  given the account CFT records (`cft_account`). A legacy `bridge-ba-*`
  that billing does not know yet reads as that account.
  """
  @spec resolve_admin_org_billing_account(String.t(), String.t() | nil, keyword()) ::
          {:ok, String.t()}
          | {:error, :org_billing_account_mismatch | :ambiguous_org_billing_account}
  def resolve_admin_org_billing_account(org_id, cft_account, opts \\ []) when is_binary(org_id) do
    org_id
    |> read_org_billing_account_decision(cft_account, opts)
    |> drop_account_kind()
  end

  @doc """
  `decide_org_billing_account/5` over what `opts[:repo]` records now for
  `org_id`: the accounts it owns, the pool's recorded account, and the owners
  of the candidates. Grant writes call it inside their transaction.
  """
  @spec read_org_billing_account_decision(String.t(), String.t() | nil, keyword()) ::
          {:ok, String.t(), :existing | :create_legacy_bridge}
          | {:error, :org_billing_account_mismatch | :ambiguous_org_billing_account}
  def read_org_billing_account_decision(org_id, cft_account, opts \\ [])
      when is_binary(org_id) do
    repo = Keyword.get(opts, :repo) || default_repo()
    sql = Keyword.get(opts, :sql_runner) || Ecto.Adapters.SQL

    mapped = pool_org_billing_account_id(repo, org_id, sql)

    decide_org_billing_account(
      org_id,
      cft_account,
      owned_org_billing_account_ids(repo, org_id, sql),
      billing_account_owners(repo, decision_candidates(org_id, cft_account, mapped), sql),
      mapped
    )
  end

  defp drop_account_kind({:ok, account_id, _kind}), do: {:ok, account_id}
  defp drop_account_kind({:error, _reason} = error), do: error

  @doc "Whether `account_id` holds a valid `unlimited_metered` grant at `at`."
  @spec unlimited_metered_account?(String.t(), DateTime.t(), keyword()) :: boolean()
  def unlimited_metered_account?(account_id, %DateTime{} = at, opts \\ []) do
    repo = Keyword.get(opts, :repo) || default_repo()
    sql = Keyword.get(opts, :sql_runner) || Ecto.Adapters.SQL

    sql.query!(
      repo,
      """
      SELECT 1 FROM credit_grants
      WHERE billing_account_id = $1
        AND status = 'active'
        AND valid_from <= $2
        AND (expires_at IS NULL OR expires_at > $2)
        AND policy_snapshot->'usage_credits'->>'mode' = 'unlimited_metered'
      LIMIT 1
      """,
      [account_id, at]
    ).rows != []
  end

  @doc """
  The monthly manual grants of `org_id` that Comma Admin issued (allocation
  key `comma_admin:<command_id>:YYYY-MM`), one row per command over all of
  its months, newest first, at most #{@max_admin_grant_batches} commands. It
  reads the org's manual allocations through
  `team_workspace_pool_allocations_org_payment_idx`.

  Each row: `command_id`, `seats`, `months_count`, `first_period_start`,
  `last_period_start`, `status_counts`, `voidable_months_count` (`planned`,
  no grant, starting after `at`), and `first_inserted_at`.
  """
  @spec admin_manual_grant_batches(String.t(), keyword()) :: [map()]
  def admin_manual_grant_batches(org_id, opts \\ []) when is_binary(org_id) do
    repo = Keyword.get(opts, :repo) || default_repo()
    sql = Keyword.get(opts, :sql_runner) || Ecto.Adapters.SQL
    at = Keyword.get(opts, :at) || SystemsClock.utc_now()

    sql.query!(
      repo,
      """
      SELECT split_part(a.payment_key, ':', 2) AS command_id,
             max(a.target_seats),
             count(*),
             min(w.period_start),
             max(w.period_start),
             count(*) FILTER (WHERE a.status = 'planned'),
             count(*) FILTER (WHERE a.status = 'active'),
             count(*) FILTER (WHERE a.status = 'suspended'),
             count(*) FILTER (WHERE a.status = 'revoked'),
             count(*) FILTER (WHERE a.status = 'planned' AND a.grant_id IS NULL
                                AND w.period_start > $2),
             min(a.inserted_at)
      FROM team_workspace_pool_allocations a
      JOIN team_workspace_pool_windows w ON w.id = a.window_id
      WHERE a.org_id = $1 AND a.provider = 'manual' AND a.target_seats > 0
        AND left(a.payment_key, 12) = 'comma_admin:'
      GROUP BY 1
      ORDER BY min(a.inserted_at) DESC, 1 DESC
      LIMIT $3
      """,
      [org_id, at, @max_admin_grant_batches]
    ).rows
    |> Enum.map(fn [
                     command_id,
                     seats,
                     count,
                     first,
                     last,
                     planned,
                     active,
                     suspended,
                     revoked,
                     voidable,
                     inserted_at
                   ] ->
      %{
        command_id: command_id,
        seats: seats,
        months_count: count,
        first_period_start: parse_dt(first),
        last_period_start: parse_dt(last),
        status_counts:
          %{
            "planned" => planned,
            "active" => active,
            "suspended" => suspended,
            "revoked" => revoked
          }
          |> Map.reject(fn {_status, n} -> n == 0 end),
        voidable_months_count: voidable,
        first_inserted_at: parse_dt(inserted_at)
      }
    end)
  end

  defp account_owners(repo, account_ids) do
    {:ok, billing_account_owners(repo, account_ids)}
  rescue
    _ -> {:error, :billing_unavailable}
  end

  defp admin_pool_summary(org_id, nil, _balances, windows) do
    {period_start, period_end} = Map.get(windows, org_id, {nil, nil})

    %{
      exists: false,
      pool_billing_account_id: pool_billing_account_id(org_id),
      credits_per_seat: @default_credits_per_seat,
      default_member_cap_credits: @default_member_cap_credits,
      granted_credits: 0,
      used_credits: 0,
      remaining_credits: 0,
      period_start: parse_dt(period_start),
      period_end: parse_dt(period_end)
    }
  end

  defp admin_pool_summary(org_id, [pool_account, _org_account, cps, cap], balances, windows) do
    {granted, remaining} = Map.get(balances, pool_account, {0, 0})
    {period_start, period_end} = Map.get(windows, org_id, {nil, nil})
    granted = to_int(granted)
    remaining = to_int(remaining)

    %{
      exists: true,
      pool_billing_account_id: pool_account,
      credits_per_seat: to_int(cps),
      default_member_cap_credits: to_int(cap),
      granted_credits: granted,
      used_credits: max(granted - remaining, 0),
      remaining_credits: remaining,
      period_start: parse_dt(period_start),
      period_end: parse_dt(period_end)
    }
  end

  @spec get_member_summary(String.t(), DateTime.t(), keyword()) ::
          {:ok, map()} | :not_team_member
  def get_member_summary(member_billing_account_id, at \\ SystemsClock.utc_now(), opts \\ [])

  def get_member_summary(member_billing_account_id, %DateTime{} = at, opts)
      when is_binary(member_billing_account_id) do
    repo = Keyword.get(opts, :repo) || default_repo()
    sql = Keyword.get(opts, :sql_runner) || Ecto.Adapters.SQL

    result =
      sql.query!(
        repo,
        """
        WITH cap_row AS (
          SELECT member_billing_account_id, pool_billing_account_id, org_id,
                 bft_user_id, comma_user_id, workspace_id,
                 binding_id, binding_version, cap_credits, cap_is_custom,
                 status, suspended_at, updated_by_user_id
          FROM team_workspace_member_caps
          WHERE member_billing_account_id = $1
        ),
        active_window AS (
          SELECT w.id, w.period_start, w.period_end, w.cycle_id, w.window_index
          FROM team_workspace_pool_windows w
          JOIN cap_row c ON c.org_id = w.org_id
          WHERE w.period_start <= $2 AND w.period_end > $2
          ORDER BY w.period_start DESC
          LIMIT 1
        ),
        pool_balance AS (
          SELECT COALESCE(SUM(GREATEST(g.remaining_credits, 0)), 0)::bigint AS remaining_credits,
                 COALESCE(SUM(g.original_credits), 0)::bigint AS granted_credits
          FROM credit_grants g
          JOIN cap_row c ON c.pool_billing_account_id = g.billing_account_id
          WHERE g.status = 'active'
            AND g.valid_from <= $2
            AND (g.expires_at IS NULL OR g.expires_at > $2)
        ),
        org_account AS (
          SELECT
            a.surface,
            EXISTS (
              SELECT 1
              FROM credit_grants g
              WHERE g.billing_account_id = a.id
                AND g.status = 'active'
                AND g.valid_from <= $2
                AND (g.expires_at IS NULL OR g.expires_at > $2)
                AND g.policy_snapshot->'usage_credits'->>'mode' = 'unlimited_metered'
            ) AS has_unlimited
          FROM cap_row c
          JOIN team_workspace_pools p ON p.org_id = c.org_id
          JOIN billing_accounts a ON a.id = p.org_billing_account_id
        )
        SELECT
          c.member_billing_account_id, c.pool_billing_account_id, c.org_id,
          c.bft_user_id, c.comma_user_id, c.workspace_id,
          c.binding_id, c.binding_version, c.cap_credits, c.cap_is_custom,
          c.status, c.suspended_at, c.updated_by_user_id,
          w.id, w.period_start, w.period_end,
          COALESCE(u.used_credits, calendar_usage.used_credits, 0)::bigint,
          COALESCE(u.pool_debited_credits, calendar_usage.pool_debited_credits, 0)::bigint,
          (SELECT remaining_credits FROM pool_balance),
          (SELECT granted_credits FROM pool_balance),
          COALESCE((SELECT (surface = 'bridge' AND NOT has_unlimited) FROM org_account), false)
        FROM cap_row c
        LEFT JOIN active_window w ON TRUE
        LEFT JOIN team_workspace_member_usage_windows u
          ON u.org_id = c.org_id
         AND u.bft_user_id = c.bft_user_id
         AND u.window_id = w.id
        LEFT JOIN LATERAL (
          #{calendar_month_usage_sql("c.org_id", "$2", "caps.bft_user_id = c.bft_user_id AND w.id IS NULL")}
        ) calendar_usage ON TRUE
        """,
        [member_billing_account_id, at]
      )

    case result.rows do
      [
        [
          member_id,
          pool_id,
          org_id,
          bft_user_id,
          comma_user_id,
          workspace_id,
          binding_id,
          binding_version,
          cap_credits,
          cap_is_custom,
          status,
          suspended_at,
          updated_by_user_id,
          window_id,
          period_start,
          period_end,
          used_credits,
          pool_debited_credits,
          pool_remaining,
          pool_granted,
          cft_shares_pool
        ]
      ] ->
        cap_i = to_int(cap_credits)
        used_i = to_int(used_credits)
        pool_debited_i = to_int(pool_debited_credits)
        pool_rem_i = to_int(pool_remaining)
        pool_granted_i = to_int(pool_granted)
        member_rem_i = max(cap_i - used_i, 0)
        effective_rem_i = min(pool_rem_i, member_rem_i)

        {:ok,
         %{
           member_billing_account_id: member_id,
           pool_billing_account_id: pool_id,
           org_id: org_id,
           bft_user_id: bft_user_id,
           comma_user_id: comma_user_id,
           workspace_id: workspace_id,
           binding_id: binding_id,
           binding_version: to_int(binding_version),
           cap_credits: cap_i,
           cap_is_custom: cap_is_custom == true,
           status: status,
           suspended_at: suspended_at,
           updated_by_user_id: updated_by_user_id,
           window_id: window_id,
           period_start: period_start,
           period_end: period_end,
           used_credits: used_i,
           pool_debited_credits: pool_debited_i,
           member_remaining_credits: member_rem_i,
           pool_remaining_credits: pool_rem_i,
           pool_granted_credits: pool_granted_i,
           effective_remaining_credits: effective_rem_i,
           cft_shares_pool: cft_shares_pool == true,
           managed_by_org: true
         }}

      [] ->
        :not_team_member
    end
  end

  def get_member_summary(_, _, _), do: :not_team_member

  @doc """
  The org's pool balance, current window, and per-member cap and usage rows in
  one query. `:bft_user_ids` limits the member rows to those users (a page of a
  member list, or one caller); the pool totals still cover the whole org.
  Without it, every member row of the org is returned.
  """
  @spec get_org_usage_snapshot(String.t(), DateTime.t(), keyword()) ::
          {:ok, %{pool: map(), members_by_bft_user_id: %{optional(String.t()) => map()}}}
  def get_org_usage_snapshot(org_id, at \\ SystemsClock.utc_now(), opts \\ [])

  def get_org_usage_snapshot(org_id, %DateTime{} = at, opts) when is_binary(org_id) do
    repo = Keyword.get(opts, :repo) || default_repo()
    sql = Keyword.get(opts, :sql_runner) || Ecto.Adapters.SQL

    member_filter =
      case Keyword.get(opts, :bft_user_ids) do
        ids when is_list(ids) -> Enum.filter(ids, &is_binary/1)
        _all -> nil
      end

    {month_start, next_month} = utc_month_sql("$2")

    member_filter_sql = "$3::text[] IS NULL OR caps.bft_user_id = ANY($3::text[])"

    [
      [
        pool_json,
        window_json,
        remaining_credits,
        granted_credits,
        debited_credits,
        expiring_credits,
        prepaid_credits,
        active_grants,
        window_used_credits,
        cft_credits,
        cft_shares_pool,
        members_json
      ]
    ] =
      sql.query!(
        repo,
        """
        WITH pool_row AS (
          SELECT org_id, pool_billing_account_id, org_billing_account_id,
                 default_member_cap_credits, credits_per_seat
          FROM team_workspace_pools
          WHERE org_id = $1
        ),
        org_account AS (
          SELECT
            a.surface,
            EXISTS (
              SELECT 1
              FROM credit_grants g
              WHERE g.billing_account_id = a.id
                AND g.status = 'active'
                AND g.valid_from <= $2
                AND (g.expires_at IS NULL OR g.expires_at > $2)
                AND g.policy_snapshot->'usage_credits'->>'mode' = 'unlimited_metered'
            ) AS has_unlimited
          FROM billing_accounts a
          JOIN pool_row p ON p.org_billing_account_id = a.id
        ),
        active_window AS (
          SELECT id, period_start, period_end, cycle_id, window_index
          FROM team_workspace_pool_windows
          WHERE org_id = $1
            AND period_start <= $2
            AND period_end > $2
          ORDER BY period_start DESC
          LIMIT 1
        ),
        pool_balance AS (
          SELECT COALESCE(SUM(GREATEST(g.remaining_credits, 0)), 0)::bigint AS remaining_credits,
                 COALESCE(SUM(g.original_credits), 0)::bigint AS granted_credits,
                 COALESCE(SUM(GREATEST(g.original_credits - GREATEST(g.remaining_credits, 0), 0)), 0)::bigint AS debited_credits,
                 COALESCE(SUM(g.remaining_credits) FILTER (WHERE g.remaining_credits > 0 AND g.expires_at IS NOT NULL), 0)::bigint AS expiring_credits,
                 COALESCE(SUM(g.remaining_credits) FILTER (WHERE g.remaining_credits > 0 AND g.expires_at IS NULL), 0)::bigint AS prepaid_credits,
                 COALESCE(jsonb_agg(jsonb_build_object(
                   'id', g.id, 'remaining_credits', g.remaining_credits, 'expires_at', g.expires_at,
                   'valid_from', g.valid_from, 'source_type', g.source_type
                 ) ORDER BY g.expires_at ASC NULLS LAST, g.priority ASC, g.id ASC)
                   FILTER (WHERE g.remaining_credits > 0), '[]'::jsonb) AS active_grants
          FROM credit_grants g
          JOIN pool_row p ON p.pool_billing_account_id = g.billing_account_id
          WHERE g.status = 'active'
            AND g.valid_from <= $2
            AND (g.expires_at IS NULL OR g.expires_at > $2)
        ),
        calendar_usage AS (
          #{calendar_month_usage_sql("$1", "$2", "NOT EXISTS (SELECT 1 FROM active_window) AND (#{member_filter_sql})")}
        ),
        window_usage AS (
          SELECT COALESCE(SUM(u.used_credits), 0)::bigint AS used_credits
          FROM team_workspace_member_usage_windows u
          JOIN active_window w ON w.id = u.window_id
          WHERE u.org_id = $1
        ),
        member_rows AS (
          SELECT
            c.member_billing_account_id,
            c.pool_billing_account_id,
            c.org_id,
            c.bft_user_id,
            c.comma_user_id,
            c.workspace_id,
            c.binding_id,
            c.binding_version,
            c.cap_credits,
            c.cap_is_custom,
            c.status,
            c.suspended_at,
            c.updated_by_user_id,
            COALESCE(u.used_credits, calendar_usage.used_credits, 0)::bigint AS used_credits,
            COALESCE(u.pool_debited_credits, calendar_usage.pool_debited_credits, 0)::bigint AS pool_debited_credits
          FROM team_workspace_member_caps c
          LEFT JOIN active_window w ON TRUE
          LEFT JOIN team_workspace_member_usage_windows u
            ON u.org_id = c.org_id
           AND u.bft_user_id = c.bft_user_id
           AND u.window_id = w.id
          LEFT JOIN calendar_usage ON calendar_usage.bft_user_id = c.bft_user_id
          WHERE c.org_id = $1
            AND ($3::text[] IS NULL OR c.bft_user_id = ANY($3::text[]))
        )
        SELECT
          (SELECT row_to_json(p) FROM pool_row p) AS pool_json,
          (SELECT row_to_json(w) FROM active_window w) AS window_json,
          COALESCE((SELECT remaining_credits FROM pool_balance), 0)::bigint AS remaining_credits,
          COALESCE((SELECT granted_credits FROM pool_balance), 0)::bigint AS granted_credits,
          COALESCE((SELECT debited_credits FROM pool_balance), 0)::bigint AS debited_credits,
          COALESCE((SELECT expiring_credits FROM pool_balance), 0)::bigint AS expiring_credits,
          COALESCE((SELECT prepaid_credits FROM pool_balance), 0)::bigint AS prepaid_credits,
          COALESCE((SELECT active_grants FROM pool_balance), '[]'::jsonb) AS active_grants,
          COALESCE((SELECT used_credits FROM window_usage), 0)::bigint AS window_used_credits,
          COALESCE((
            SELECT SUM(l.charged_credits - l.grace_credits)::bigint
            FROM pool_row p
            JOIN credit_ledger l ON l.billing_account_id = p.org_billing_account_id
            WHERE (CASE WHEN jsonb_typeof(l.balance_after_snapshot) = 'string'
                         THEN (l.balance_after_snapshot #>> '{}')::jsonb
                         ELSE l.balance_after_snapshot
                   END)->>'pool_billing_account_id' = p.pool_billing_account_id
              AND l.inserted_at >= COALESCE((SELECT period_start FROM active_window), #{month_start})
              AND l.inserted_at < COALESCE((SELECT period_end FROM active_window), #{next_month})
          ), 0) AS cft_credits,
          COALESCE((SELECT (surface = 'bridge' AND NOT has_unlimited) FROM org_account), false) AS cft_shares_pool,
          COALESCE(
            (SELECT jsonb_agg(row_to_json(m) ORDER BY m.status ASC, m.binding_version DESC, m.member_billing_account_id ASC)
             FROM member_rows m),
            '[]'::jsonb
          ) AS members_json
        """,
        [org_id, at, member_filter]
      ).rows

    pool_map = decode_json(pool_json)
    window_map = decode_json(window_json)
    pool_remaining = to_int(remaining_credits)
    pool_granted = to_int(granted_credits)
    cft_used = to_int(cft_credits)

    pool_used =
      if is_map(window_map),
        do: to_int(window_used_credits) + cft_used,
        else: to_int(debited_credits)

    members_list =
      members_json
      |> decode_json()
      |> List.wrap()

    # For each bft_user_id, prefer active cap row; fall back to latest suspended row.
    members_by_bft_user_id =
      Enum.reduce(members_list, %{}, fn m, acc ->
        bft_user_id = m["bft_user_id"]

        if Map.has_key?(acc, bft_user_id) do
          acc
        else
          cap_i = to_int(m["cap_credits"])
          used_i = to_int(m["used_credits"])
          pool_debited_i = to_int(m["pool_debited_credits"])
          member_rem_i = max(cap_i - used_i, 0)

          entry = %{
            member_billing_account_id: m["member_billing_account_id"],
            pool_billing_account_id: m["pool_billing_account_id"],
            org_id: m["org_id"],
            bft_user_id: bft_user_id,
            comma_user_id: m["comma_user_id"],
            workspace_id: m["workspace_id"],
            binding_id: m["binding_id"],
            binding_version: to_int(m["binding_version"]),
            cap_credits: cap_i,
            cap_is_custom: m["cap_is_custom"] == true,
            status: m["status"],
            suspended_at: parse_dt(m["suspended_at"]),
            updated_by_user_id: m["updated_by_user_id"],
            used_credits: used_i,
            pool_debited_credits: pool_debited_i,
            member_remaining_credits: member_rem_i,
            effective_remaining_credits: min(pool_remaining, member_rem_i)
          }

          Map.put(acc, bft_user_id, entry)
        end
      end)

    pool = %{
      org_id: org_id,
      exists: is_map(pool_map),
      pool_billing_account_id:
        (pool_map && pool_map["pool_billing_account_id"]) || pool_billing_account_id(org_id),
      org_billing_account_id:
        (pool_map && pool_map["org_billing_account_id"]) || org_billing_account_id(org_id),
      default_member_cap_credits:
        if(pool_map,
          do: to_int(pool_map["default_member_cap_credits"]),
          else: @default_member_cap_credits
        ),
      credits_per_seat:
        if(pool_map,
          do: to_int(pool_map["credits_per_seat"]),
          else: @default_credits_per_seat
        ),
      window_id: window_map && window_map["id"],
      period_start: window_map && parse_dt(window_map["period_start"]),
      period_end: window_map && parse_dt(window_map["period_end"]),
      granted_credits: pool_granted,
      remaining_credits: pool_remaining,
      expiring_credits: to_int(expiring_credits),
      prepaid_credits: to_int(prepaid_credits),
      active_grants: decode_json(active_grants),
      used_credits: pool_used,
      cft_used_credits: cft_used,
      cft_shares_pool: is_map(pool_map) and cft_shares_pool == true
    }

    {:ok, %{pool: pool, members_by_bft_user_id: members_by_bft_user_id}}
  end

  defp check_and_upsert_watermark(
         repo,
         sql,
         org_id,
         bft_user_id,
         binding_id,
         binding_version,
         op,
         target_workspace_id,
         now
       ) do
    result =
      sql.query!(
        repo,
        """
        INSERT INTO team_workspace_binding_watermarks (
          org_id, bft_user_id, binding_id, last_version, last_op, target_workspace_id, updated_at
        ) VALUES ($1, $2, $3, $4, $5, $6, $7)
        ON CONFLICT (org_id, bft_user_id) DO UPDATE
        SET binding_id = EXCLUDED.binding_id,
            last_version = EXCLUDED.last_version,
            last_op = EXCLUDED.last_op,
            target_workspace_id = EXCLUDED.target_workspace_id,
            updated_at = EXCLUDED.updated_at
        WHERE team_workspace_binding_watermarks.last_version < EXCLUDED.last_version
           OR (
             team_workspace_binding_watermarks.last_version = EXCLUDED.last_version
             AND team_workspace_binding_watermarks.last_op = EXCLUDED.last_op
             AND team_workspace_binding_watermarks.binding_id = EXCLUDED.binding_id
             AND team_workspace_binding_watermarks.target_workspace_id IS NOT DISTINCT FROM EXCLUDED.target_workspace_id
           )
        RETURNING last_version
        """,
        [org_id, bft_user_id, binding_id, binding_version, op, target_workspace_id, now]
      )

    if result.num_rows == 0 do
      {:error, :stale_binding_version}
    else
      :ok
    end
  end

  defp validate_member_account_id(member_id, workspace_id) do
    if member_id == member_billing_account_id(workspace_id),
      do: :ok,
      else: {:error, :member_billing_account_mismatch}
  end

  defp validate_optional_cap(nil), do: {:ok, nil}
  defp validate_optional_cap(cap) when is_integer(cap) and cap >= 0, do: {:ok, cap}
  defp validate_optional_cap(_), do: {:error, :invalid_cap}

  defp validate_update_cap_opts(true, _cap), do: {:ok, :reset_to_default}

  defp validate_update_cap_opts(false, cap) when is_integer(cap) and cap >= 0,
    do: {:ok, {:custom, cap}}

  defp validate_update_cap_opts(false, _cap), do: {:error, :invalid_cap}

  defp row_to_member_cap([
         member_id,
         pool_id,
         org_id,
         bft_user_id,
         comma_user_id,
         workspace_id,
         binding_id,
         binding_version,
         cap_credits,
         cap_is_custom,
         status,
         suspended_at,
         updated_by_user_id,
         inserted_at,
         updated_at
       ]) do
    %{
      member_billing_account_id: member_id,
      pool_billing_account_id: pool_id,
      org_id: org_id,
      bft_user_id: bft_user_id,
      comma_user_id: comma_user_id,
      workspace_id: workspace_id,
      binding_id: binding_id,
      binding_version: to_int(binding_version),
      cap_credits: to_int(cap_credits),
      cap_is_custom: cap_is_custom == true,
      status: status,
      suspended_at: suspended_at,
      updated_by_user_id: updated_by_user_id,
      inserted_at: inserted_at,
      updated_at: updated_at
    }
  end

  defp run_tx(repo, fun) do
    # Always run inside `repo.transaction/1` so any `{:error, reason}` calls
    # `repo.rollback(reason)`. Note: Ecto nested transactions join the outer
    # transaction (they do NOT create a PostgreSQL SAVEPOINT), so an error here
    # atomically marks the enclosing transaction for rollback as well, ensuring
    # earlier writes such as watermark upserts cannot survive a failed check.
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

  defp default_repo, do: SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)

  defp req_str(attrs, key) do
    case Map.get(attrs, key) do
      val when is_binary(val) and val != "" -> {:ok, val}
      _ -> {:error, {:missing_or_invalid, key}}
    end
  end

  defp req_pos_int(attrs, key) do
    case Map.get(attrs, key) do
      val when is_integer(val) and val > 0 -> {:ok, val}
      _ -> {:error, {:missing_or_invalid, key}}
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

  defp decode_json(nil), do: nil
  defp decode_json(val) when is_binary(val), do: Jason.decode!(val)
  defp decode_json(val), do: val

  defp normalize_version_history(list) when is_list(list), do: list

  defp normalize_version_history(raw) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, list} when is_list(list) -> list
      _ -> []
    end
  end

  defp normalize_version_history(_), do: []

  defp seal_version_history(raw_history, %DateTime{} = at) do
    iso_at = DateTime.to_iso8601(at)

    raw_history
    |> normalize_version_history()
    |> Enum.map(fn entry ->
      if is_nil(Map.get(entry, "suspended_at")) do
        Map.put(entry, "suspended_at", iso_at)
      else
        entry
      end
    end)
  end

  defp append_provision_version_history(raw_history, binding_version, %DateTime{} = at) do
    iso_at = DateTime.to_iso8601(at)

    history =
      raw_history
      |> normalize_version_history()
      |> Enum.map(fn entry ->
        if Map.get(entry, "version") != binding_version and is_nil(Map.get(entry, "suspended_at")) do
          Map.put(entry, "suspended_at", iso_at)
        else
          entry
        end
      end)

    case Enum.find_index(history, &(Map.get(&1, "version") == binding_version)) do
      nil ->
        history ++
          [
            %{
              "version" => binding_version,
              "provisioned_at" => iso_at,
              "suspended_at" => nil
            }
          ]

      idx ->
        List.update_at(history, idx, fn entry ->
          entry
          |> Map.put_new("provisioned_at", iso_at)
          |> Map.put("suspended_at", nil)
        end)
    end
  end

  defp parse_dt(nil), do: nil
  defp parse_dt(%DateTime{} = dt), do: dt

  defp parse_dt(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end
end
