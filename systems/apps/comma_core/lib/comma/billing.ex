defmodule Comma.Billing do
  @moduledoc "Read personal billing for a previously authorized account."

  alias BillingCore.{Credits, Metadata, Repo}
  alias Ecto.Adapters.SQL

  @doc "Read balances, grants, and the active subscription at the same time boundary."
  def personal_summary(account_id, lookup_plan, now \\ SystemsClock.utc_now()) do
    # `current_credits` and `active_grants` hold what pays for hosted models.
    # Grants that pay only for listed resource kinds are the separate non-LLM balance.
    %{rows: [[credits, held_credits, non_llm_credits, non_llm_expires_at]]} =
      SQL.query!(
        Repo,
        """
        SELECT
          COALESCE(SUM(remaining_credits) FILTER (WHERE #{Credits.pays_for_sql("'llm'")}), 0)::bigint,
          COALESCE(SUM(held_credits) FILTER (WHERE #{Credits.pays_for_sql("'llm'")}), 0)::bigint,
          COALESCE(SUM(remaining_credits) FILTER (WHERE NOT #{Credits.pays_for_sql("'llm'")}), 0)::bigint,
          MIN(expires_at) FILTER (WHERE NOT #{Credits.pays_for_sql("'llm'")})
        FROM credit_grants
        WHERE billing_account_id = $1
          AND status = 'active'
          AND remaining_credits > 0
          AND valid_from <= $2
          AND (expires_at IS NULL OR expires_at > $2)
        """,
        [account_id, now]
      )

    %{rows: rows} =
      SQL.query!(
        Repo,
        """
        SELECT g.id, g.package_code, g.package_version, g.original_credits, g.remaining_credits,
               g.valid_from, g.expires_at, g.source_type, g.source_id,
               cycle_info.has_next_cycle
        FROM credit_grants g
        LEFT JOIN LATERAL (
          SELECT EXISTS (
            SELECT 1
            FROM billing_subscription_cycles next_c
            JOIN billing_subscriptions s ON s.id = next_c.subscription_id
            WHERE next_c.subscription_id = c.subscription_id
              AND s.status IN ('active', 'trialing', 'past_due', 'unpaid', 'paused')
              AND next_c.status IN ('pending', 'issued', 'failed')
              AND next_c.period_start >= COALESCE(c.period_end, g.expires_at)
              AND next_c.id <> c.id
          ) AS has_next_cycle
          FROM billing_subscription_cycles c
          WHERE g.source_type = 'redeem_subscription_cycle'
            AND c.billing_account_id = g.billing_account_id
            AND (c.credit_grant_id = g.id OR c.id = g.source_id)
          ORDER BY (c.credit_grant_id = g.id) DESC, c.id ASC
          LIMIT 1
        ) cycle_info ON true
        WHERE g.billing_account_id = $1
          AND g.status = 'active'
          AND g.valid_from <= $2
          AND (g.expires_at IS NULL OR g.expires_at > $2)
          AND #{Credits.pays_for_sql("'llm'")}
        ORDER BY g.expires_at NULLS LAST, g.id
        """,
        [account_id, now]
      )

    subscription =
      case subscription_row(account_id, now) do
        {:ok, code, version, status, source_id, metadata, source_type} ->
          code
          |> subscription(version, status, source_id, metadata, source_type)
          |> Map.put(:plan, current_subscription_plan(lookup_plan, metadata, code, version))

        {:error, :not_found} ->
          nil
      end

    %{
      current_credits: credits,
      held_credits: held_credits,
      available_credits: max(0, credits - held_credits),
      non_llm_credits: non_llm_credits,
      non_llm_credits_expires_at: non_llm_expires_at,
      active_subscription: subscription,
      active_grants: Enum.map(rows, &grant/1)
    }
  end

  @doc "Read the current subscription identity and public metadata for an account."
  def active_subscription(account_id, now \\ SystemsClock.utc_now()) do
    with {:ok, code, version, status, source_id, metadata, source_type} <-
           subscription_row(account_id, now) do
      {:ok, subscription(code, version, status, source_id, metadata, source_type)}
    end
  end

  defp subscription_row(account_id, now) do
    %{rows: rows} =
      SQL.query!(
        Repo,
        """
        SELECT s.package_code, s.package_version, s.status, s.source_id, s.source_metadata, s.source_type
        FROM billing_subscriptions s
        WHERE s.billing_account_id = $1
          AND s.status IN ('active', 'trialing', 'past_due', 'unpaid', 'paused')
          AND (
            s.source_type IN ('stripe_subscription', 'apple_subscription', 'google_subscription')
            OR EXISTS (
              SELECT 1 FROM billing_subscription_cycles c
              WHERE c.subscription_id = s.id
                AND c.status <> 'replaced'
                AND c.period_start <= $2 AND c.period_end > $2
            )
          )
        ORDER BY s.inserted_at DESC, s.id DESC
        LIMIT 1
        """,
        [account_id, now]
      )

    case rows do
      [[package_code, package_version, status, source_id, metadata, source_type]] ->
        {:ok, package_code, package_version, status, source_id, Metadata.object(metadata),
         source_type}

      [] ->
        {:error, :not_found}
    end
  end

  defp subscription(code, version, status, source_id, metadata, source_type) do
    %{
      package_code: code,
      package_version: version,
      status: status,
      source_id: source_id,
      provider: subscription_provider(source_type),
      source_metadata:
        Map.take(metadata, ["cancel_at_period_end", "current_period_end", "scheduled_plan"])
    }
  end

  defp subscription_provider("stripe_subscription"), do: "stripe"
  defp subscription_provider("apple_subscription"), do: "apple"
  defp subscription_provider("google_subscription"), do: "google"
  defp subscription_provider(_source_type), do: "comma"

  defp current_subscription_plan(lookup_plan, metadata, package_code, package_version) do
    query =
      case metadata["provider_price_id"] do
        price_id when is_binary(price_id) and price_id != "" ->
          %{
            surface: "comma",
            provider: "stripe",
            provider_price_id: price_id
          }

        _ ->
          %{
            surface: "comma",
            provider: "stripe",
            package_code: package_code,
            package_version: package_version
          }
      end

    case lookup_plan.(query) do
      {:ok, plan} -> plan
      {:error, :not_found} -> nil
    end
  end

  defp grant([
         id,
         package_code,
         package_version,
         original,
         remaining,
         valid_from,
         expires_at,
         source_type,
         source_id,
         has_next_cycle
       ]) do
    grant = %{
      id: id,
      package_code: package_code,
      package_version: package_version,
      original_credits: original,
      remaining_credits: remaining,
      valid_from: valid_from,
      expires_at: expires_at,
      source_type: source_type,
      source_id: source_id
    }

    if is_boolean(has_next_cycle),
      do: Map.put(grant, :has_next_cycle, has_next_cycle),
      else: grant
  end
end
