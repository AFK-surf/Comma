defmodule BillingCommerce.SubscriptionCheckout do
  @moduledoc "The Billing Account owns its single pending subscription Checkout."

  @personal_package "comma_personal"
  @expired_creation_grace_seconds 300

  def create(attrs, create_session, retrieve_session) do
    repo = SystemsRuntime.fetch_env!(:billing_commerce, :repo)
    account_id = attrs[:billing_account_id] || attrs["billing_account_id"]

    with {:ok, pending} <- reserve(repo, account_id, attrs),
         {:ok, session} <- resolve(pending, attrs, create_session, retrieve_session),
         {:ok, result} <- store(repo, account_id, pending, session) do
      result
    end
  end

  @doc """
  Check whether a Comma subscription code can be redeemed. The caller's
  transaction holds the same account lock as Checkout through issuance.
  """
  def check_redeem_subscription(repo, sql, account_id, package) do
    pending = lock(repo, sql, account_id)
    now = SystemsClock.utc_now()
    pending_package = get_in(pending, ["request", "package_code"])

    cond do
      conflicting_subscription?(repo, sql, account_id, package, now) ->
        {:error, :subscription_already_exists}

      is_binary(pending_package) and pending_package != package and
        @personal_package in [pending_package, package] and not expired_creation?(pending, now) ->
        pending_redemption(pending, now)

      true ->
        :ok
    end
  end

  @doc "Clear the exact reservation whose Session Stripe confirmed expired."
  def clear_expired_session(repo, sql, account_id, key, session_id) do
    sql.query!(
      repo,
      """
      UPDATE billing_accounts
      SET subscription_checkout = NULL, updated_at = now()
      WHERE id = $1
        AND subscription_checkout->>'key' = $2
        AND subscription_checkout->>'stage' IN ('open', 'expired')
        AND subscription_checkout #>> '{session,id}' = $3
      """,
      [account_id, key, session_id]
    )

    :ok
  end

  defp pending_redemption(
         %{"stage" => stage, "key" => key, "session" => %{"id" => id}} = pending,
         now
       )
       when stage in ["open", "expired"] and is_binary(key) and is_binary(id) do
    if past_expiry_grace?(pending, now),
      do: {:error, {:checkout_expiry_unverified, key, id}},
      else: {:error, :subscription_checkout_pending}
  end

  defp pending_redemption(_pending, _now), do: {:error, :subscription_checkout_pending}

  defp conflicting_subscription?(repo, sql, account_id, package, now) do
    %{rows: [[conflict?]]} =
      sql.query!(
        repo,
        """
        SELECT EXISTS (
          SELECT 1 FROM billing_subscriptions s
          WHERE s.billing_account_id = $1
            AND s.surface = 'comma'
            AND s.package_code <> $2
            AND $3 IN (s.package_code, $2)
            AND s.status IN ('active', 'trialing', 'past_due', 'unpaid', 'paused')
            AND (
              s.source_type IN ('stripe_subscription', 'apple_subscription', 'google_subscription')
              OR EXISTS (
                SELECT 1 FROM billing_subscription_cycles c
                WHERE c.subscription_id = s.id
                  AND c.status <> 'replaced'
                  AND c.period_start <= $4 AND c.period_end > $4
              )
            )
        )
        """,
        [account_id, package, @personal_package, now]
      )

    conflict?
  end

  defp reserve(repo, account_id, attrs) do
    repo.transaction(fn ->
      sql = Ecto.Adapters.SQL
      pending = lock(repo, sql, account_id)
      now = SystemsClock.utc_now()
      package = attrs[:package_code] || attrs["package_code"]

      if quote_expires_at = attrs[:quote_expires_at] || attrs["quote_expires_at"] do
        if is_integer(quote_expires_at) and DateTime.to_unix(now, :second) >= quote_expires_at do
          repo.rollback(:quote_expired)
        end
      end

      # One payment channel owns the account's subscription at a time.
      # A cancelled subscription keeps its status until its paid period ends.
      %{rows: rows} =
        Ecto.Adapters.SQL.query!(
          repo,
          """
          SELECT source_type FROM billing_subscriptions
          WHERE billing_account_id = $1
            AND source_type IN ('stripe_subscription', 'apple_subscription', 'google_subscription')
            AND status IN ('active', 'trialing', 'past_due', 'unpaid', 'paused') LIMIT 1
          """,
          [account_id]
        )

      case rows do
        [] -> :ok
        [["stripe_subscription"]] -> repo.rollback(:subscription_already_exists)
        [[_store]] -> repo.rollback(:subscription_active_elsewhere)
      end

      if package == @personal_package and
           conflicting_subscription?(repo, sql, account_id, package, now),
         do: repo.rollback(:subscription_already_exists)

      %{rows: m2_paid_rows} =
        Ecto.Adapters.SQL.query!(
          repo,
          """
          SELECT c.id
          FROM billing_subscription_cycles c
          JOIN billing_subscriptions s ON s.id = c.subscription_id
          CROSS JOIN LATERAL jsonb_each(COALESCE(c.source_metadata->'payment_sources', '{}'::jsonb)) p
          WHERE c.billing_account_id = $1
            AND s.source_type = 'm2square_term'
            AND c.period_end > $2
            AND p.value->>'state' = 'paid'
          LIMIT 1
          """,
          [account_id, now]
        )

      if m2_paid_rows != [], do: repo.rollback(:subscription_already_exists)

      %{rows: m2_pending_rows} =
        Ecto.Adapters.SQL.query!(
          repo,
          """
          SELECT mch_order_id
          FROM billing_m2square_orders
          WHERE billing_account_id = $1
            AND status IN ('creating', 'open')
            AND inserted_at > $2
          LIMIT 1
          """,
          [account_id, DateTime.add(now, -3600, :second)]
        )

      if m2_pending_rows != [], do: repo.rollback(:subscription_checkout_pending)

      if is_nil(pending) or expired_creation?(pending, now) do
        new_pending(repo, account_id, attrs)
      else
        pending
      end
    end)
  end

  defp expired_creation?(%{"stage" => "creating"} = pending, now) do
    is_nil(pending["session"]) and past_expiry_grace?(pending, now)
  end

  defp expired_creation?(_pending, _now), do: false

  defp past_expiry_grace?(%{"request" => %{"expires_at" => expires_at}}, now)
       when is_integer(expires_at),
       do: DateTime.to_unix(now, :second) >= expires_at + @expired_creation_grace_seconds

  defp past_expiry_grace?(_pending, _now), do: false

  defp new_pending(repo, account_id, attrs) do
    key =
      "comma:subscription-checkout:" <>
        Base.url_encode64(SystemsRuntime.Proc.random_bytes(24), padding: false)

    request =
      attrs
      |> Map.drop([:quote_expires_at, "quote_expires_at"])
      |> Map.put(:idempotency_key, key)
      |> Map.put(:expires_at, DateTime.to_unix(SystemsClock.utc_now()) + 86_400)
      |> Map.new(fn {k, v} -> {to_string(k), v} end)

    pending = %{
      "key" => key,
      "plan" => attrs[:provider_price_id] || attrs["provider_price_id"],
      "request" => request,
      "stage" => "creating"
    }

    save(repo, account_id, pending)
    pending
  end

  defp resolve(%{"session" => session} = pending, attrs, _create, retrieve) do
    with {:ok, current} <- retrieve.(session["id"]) do
      cond do
        current["status"] == "expired" ->
          {:ok, Map.put(current, "expired", true)}

        not same_purchase?(pending, attrs) ->
          {:error, :subscription_checkout_pending}

        true ->
          {:ok, Map.merge(session, current)}
      end
    end
  end

  defp resolve(pending, attrs, create, _retrieve) do
    if same_purchase?(pending, attrs) do
      create.(pending["request"])
    else
      {:error, :subscription_checkout_pending}
    end
  end

  defp same_purchase?(pending, attrs) do
    request = pending["request"]

    pending["plan"] == (attrs[:provider_price_id] || attrs["provider_price_id"]) and
      (request["quantity"] || 1) == (attrs[:quantity] || attrs["quantity"] || 1) and
      request["teams_signup"] == (attrs[:teams_signup] || attrs["teams_signup"])
  end

  defp store(repo, account_id, pending, session) do
    repo.transaction(fn ->
      current = lock(repo, Ecto.Adapters.SQL, account_id)

      cond do
        current == nil ->
          {:error, :subscription_already_exists}

        current["key"] != pending["key"] ->
          {:error, :subscription_checkout_pending}

        session["expired"] ->
          save(repo, account_id, nil)
          {:error, :subscription_checkout_expired}

        true ->
          save(
            repo,
            account_id,
            Map.merge(current, %{"session" => session, "stage" => session["status"] || "open"})
          )

          {:ok, session}
      end
    end)
  end

  defp lock(repo, sql, account_id) do
    case sql.query!(
           repo,
           "SELECT subscription_checkout FROM billing_accounts WHERE id = $1 FOR UPDATE",
           [account_id]
         ).rows do
      [[pending]] -> pending
      [] -> repo.rollback(:billing_account_not_found)
    end
  end

  defp save(repo, account_id, pending) do
    Ecto.Adapters.SQL.query!(
      repo,
      "UPDATE billing_accounts SET subscription_checkout = $2::jsonb, updated_at = now() WHERE id = $1",
      [account_id, pending]
    )
  end
end
