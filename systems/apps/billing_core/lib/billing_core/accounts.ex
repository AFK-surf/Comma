defmodule BillingCore.Accounts do
  @moduledoc "Billing account provisioning helpers."

  def ensure_account(attrs) when is_map(attrs) do
    repo = attrs[:repo] || SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)
    sql = attrs[:sql_runner] || Ecto.Adapters.SQL

    if repo_started?(repo) or attrs[:repo] do
      ensure_account(repo, sql, attrs)
    else
      :ok
    end
  end

  @doc """
  Provision an Organization's self-serve Teams Billing account and mark its tier.

  A self-serve account has no platform default entitlement and no paid seats, so it
  starts with a zero balance. It cannot be a managed (`teams_subscription_required`)
  account at the same time. Unlike `ensure_account/1`, this fails closed when the
  Billing repo is not running.
  """
  def ensure_teams_self_serve_account(attrs) when is_map(attrs) do
    repo = attrs[:repo] || SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)
    sql = attrs[:sql_runner] || Ecto.Adapters.SQL

    if repo_started?(repo) or attrs[:repo] do
      attrs =
        attrs
        |> Map.merge(%{repo: repo, sql_runner: sql, enforce_product_owner_identity: true})
        |> Map.put_new(:required_surface, attrs[:surface])

      with :ok <- ensure_account(repo, sql, attrs) do
        case sql.query!(
               repo,
               """
               UPDATE billing_accounts
               SET teams_self_serve = true, updated_at = now()
               WHERE id = $1 AND teams_subscription_required = false
               RETURNING id
               """,
               [attrs[:billing_account_id]]
             ) do
          %{num_rows: 1} -> :ok
          _ -> {:error, :teams_billing_tier_conflict}
        end
      end
    else
      {:error, :billing_repo_not_started}
    end
  end

  @doc "Verify that an existing Billing account still belongs to the expected product owner."
  def verify_account(attrs) when is_map(attrs) do
    repo = attrs[:repo] || SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)
    sql = attrs[:sql_runner] || Ecto.Adapters.SQL

    if repo_started?(repo) or attrs[:repo] do
      verify_account(repo, sql, attrs)
    else
      {:error, :billing_repo_not_started}
    end
  end

  @doc """
  Clears email and display-name snapshots on `billing_provider_customers` for
  the given `billing_account_ids` while preserving `provider_customer_id` and
  all financial ledger rows for statutory accounting retention. Idempotent.
  """
  @spec scrub_provider_customer_pii([String.t()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def scrub_provider_customer_pii(billing_account_ids, opts \\ [])

  def scrub_provider_customer_pii([], _opts), do: {:ok, 0}

  def scrub_provider_customer_pii(billing_account_ids, opts)
      when is_list(billing_account_ids) and is_list(opts) do
    ids =
      billing_account_ids
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    repo = opts[:repo] || SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)
    sql = opts[:sql_runner] || Ecto.Adapters.SQL

    cond do
      ids == [] ->
        {:ok, 0}

      repo_started?(repo) or opts[:repo] ->
        now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)

        %{num_rows: count} =
          sql.query!(
            repo,
            """
            UPDATE billing_provider_customers
            SET billing_email_snapshot = NULL,
                display_name_snapshot = NULL,
                updated_at = $2
            WHERE billing_account_id = ANY($1)
              AND (billing_email_snapshot IS NOT NULL OR display_name_snapshot IS NOT NULL)
            """,
            [ids, now]
          )

        {:ok, count}

      true ->
        {:error, :billing_repo_not_started}
    end
  rescue
    exception -> {:error, {:billing_scrub_failed, exception.__struct__}}
  end

  defp ensure_account(repo, sql, attrs) do
    account_id = attrs[:billing_account_id] || attrs["billing_account_id"]

    if present?(account_id) do
      surface = attrs[:surface] || attrs["surface"] || "unknown"
      required_surface = attrs[:required_surface] || attrs["required_surface"]

      product_owner_type =
        attrs[:product_owner_type] || attrs["product_owner_type"] || "unknown"

      product_owner_id = attrs[:product_owner_id] || attrs["product_owner_id"] || "unknown"
      enforce_owner_identity? = enforce_product_owner_identity?(attrs)

      expected_surface = required_surface || surface

      case lookup_existing_account(repo, sql, account_id) do
        {:ok, existing_surface, _existing_type, _existing_id, _has_balance}
        when existing_surface != expected_surface or existing_surface != surface ->
          {:error, :billing_account_surface_mismatch}

        {:ok, _existing_surface, existing_type, existing_id, _has_balance}
        when enforce_owner_identity? and
               (existing_type != product_owner_type or existing_id != product_owner_id) ->
          {:error, :billing_account_owner_mismatch}

        {:ok, _existing_surface, ^product_owner_type, ^product_owner_id, true} ->
          :ok

        {:ok, _existing_surface, ^product_owner_type, ^product_owner_id, false} ->
          ensure_balance(repo, sql, account_id)

        _ ->
          result =
            sql.query!(
              repo,
              account_upsert_sql(enforce_owner_identity?),
              [
                account_id,
                surface,
                product_owner_type,
                product_owner_id
              ]
            )

          if result.num_rows == 0 do
            account_conflict(repo, sql, attrs, enforce_owner_identity?)
          else
            ensure_balance(repo, sql, account_id)
          end
      end
    else
      {:error, :missing_billing_account_id}
    end
  end

  defp account_upsert_sql(true) do
    """
    INSERT INTO billing_accounts (
      id, surface, product_owner_type, product_owner_id, status, inserted_at, updated_at
    ) VALUES ($1, $2, $3, $4, 'active', now(), now())
    ON CONFLICT (id) DO UPDATE
    SET updated_at = now()
    WHERE billing_accounts.surface = EXCLUDED.surface
      AND billing_accounts.product_owner_type = EXCLUDED.product_owner_type
      AND billing_accounts.product_owner_id = EXCLUDED.product_owner_id
    RETURNING id
    """
  end

  defp account_upsert_sql(false) do
    """
    INSERT INTO billing_accounts (
      id, surface, product_owner_type, product_owner_id, status, inserted_at, updated_at
    ) VALUES ($1, $2, $3, $4, 'active', now(), now())
    ON CONFLICT (id) DO UPDATE
    SET product_owner_type = EXCLUDED.product_owner_type,
        product_owner_id = EXCLUDED.product_owner_id,
        updated_at = now()
    WHERE billing_accounts.surface = EXCLUDED.surface
    RETURNING id
    """
  end

  defp lookup_existing_account(repo, sql, account_id) do
    result =
      sql.query!(
        repo,
        """
        SELECT a.surface, a.product_owner_type, a.product_owner_id,
               (cb.billing_account_id IS NOT NULL) AS has_balance
        FROM billing_accounts a
        LEFT JOIN credit_balances cb ON cb.billing_account_id = a.id
        WHERE a.id = $1
        """,
        [account_id]
      )

    case result.rows do
      [[surface, owner_type, owner_id, has_balance]] ->
        {:ok, surface, owner_type, owner_id, has_balance == true}

      [] ->
        :not_found

      _ ->
        :fallback
    end
  end

  defp account_conflict(repo, sql, attrs, true), do: verify_account(repo, sql, attrs)

  defp account_conflict(_repo, _sql, _attrs, false),
    do: {:error, :billing_account_surface_mismatch}

  defp ensure_balance(repo, sql, account_id) do
    # Projection/cache row only; active credit_grants remain the balance truth.
    sql.query!(
      repo,
      """
      INSERT INTO credit_balances (billing_account_id, balance_credits, updated_at)
      VALUES ($1, 0, now())
      ON CONFLICT (billing_account_id) DO NOTHING
      """,
      [account_id]
    )

    :ok
  end

  defp verify_account(repo, sql, attrs) do
    account_id = attrs[:billing_account_id] || attrs["billing_account_id"]

    surface =
      attrs[:required_surface] || attrs["required_surface"] || attrs[:surface] ||
        attrs["surface"] || "unknown"

    product_owner_type = attrs[:product_owner_type] || attrs["product_owner_type"] || "unknown"
    product_owner_id = attrs[:product_owner_id] || attrs["product_owner_id"] || "unknown"

    if present?(account_id) and present?(surface) and present?(product_owner_type) and
         present?(product_owner_id) do
      result =
        sql.query!(
          repo,
          """
          SELECT surface, product_owner_type, product_owner_id, status
          FROM billing_accounts
          WHERE id = $1
          """,
          [account_id]
        )

      case result.rows do
        [[^surface, ^product_owner_type, ^product_owner_id, "active"]] ->
          :ok

        [] ->
          {:error, :billing_account_not_found}

        [[other_surface, _other_type, _other_id, _status]] when other_surface != surface ->
          {:error, :billing_account_surface_mismatch}

        [[^surface, ^product_owner_type, ^product_owner_id, _status]] ->
          {:error, :billing_account_inactive}

        [[_surface, _other_type, _other_id, _status]] ->
          {:error, :billing_account_owner_mismatch}
      end
    else
      {:error, :missing_billing_account_identity}
    end
  end

  defp repo_started?(repo) when is_atom(repo), do: SystemsRuntime.Proc.whereis(repo) != nil
  defp repo_started?(_repo), do: false

  defp enforce_product_owner_identity?(attrs),
    do:
      attrs[:enforce_product_owner_identity] == true or
        attrs["enforce_product_owner_identity"] == true

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
end
