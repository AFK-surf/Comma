defmodule Comma.Billing.AgentMedia do
  @moduledoc false

  alias BillingCore.{MediaJobs, Pricing, Repo}
  alias Ecto.Adapters.SQL

  def acquire(request) do
    at = SystemsClock.utc_now()

    with {:ok, price} <- price(request, at) do
      credits =
        price.usd_micros_per_unit
        |> Pricing.multiply_decimal(Decimal.new(request.quantity))
        |> Decimal.round(0, :ceiling)
        |> Decimal.to_integer()

      if credits > 0 do
        attrs =
          Map.merge(request, %{
            list_credits: credits,
            now: at,
            deadline_at: DateTime.add(at, request.timeout_ms, :millisecond)
          })

        case MediaJobs.acquire(attrs) do
          {:ok, job} ->
            {:ok,
             Map.merge(job, %{
               meter_component: request.component,
               meter_unit: request.meter_unit,
               price_provider: price.provider,
               price_sku: price.sku
             })}

          {:error, _} = error ->
            error
        end
      else
        {:error, :missing_pricing}
      end
    end
  end

  def mark_submitted(job, provider_id) do
    MediaJobs.mark_submitted(job.id, %{provider_job_id: provider_id}) |> status()
  end

  def settle(job, quantity) do
    component = %{
      provider: job.price_provider,
      sku: job.price_sku,
      component: job.meter_component,
      meter_unit: job.meter_unit,
      quantity: quantity
    }

    MediaJobs.settle(job.id, %{meter_components: [component]}) |> status()
  end

  def fail(job), do: MediaJobs.fail(job.id, %{reason: "media_tool_failed"}) |> status()

  defp status({:ok, _}), do: :ok
  defp status({:error, _} = error), do: error

  defp price(request, at) do
    route =
      Map.take(request, [
        :billing_account_id,
        :resource_kind,
        :provider,
        :sku,
        :component,
        :meter_unit
      ])

    candidates =
      case request.catalog_model do
        id when is_binary(id) and id != "" -> [%{route | provider: "catalog", sku: id}, route]
        _ -> [route]
      end

    Enum.find_value(candidates, {:error, :missing_pricing}, fn candidate ->
      case resolve_price(candidate, at) do
        {:ok, price} -> {:ok, price}
        {:error, :missing_pricing} -> nil
      end
    end)
  end

  defp resolve_price(candidate, at) do
    # Use the same row ordering as settlement. If the active row has a
    # different unit, this route cannot be charged in the requested unit.
    prices =
      for {provider, sku, component} <- Pricing.component_candidates(candidate),
          [rate, unit] <-
            SQL.query!(
              Repo,
              """
              SELECT usd_micros_per_unit, meter_unit
              FROM meter_pricing_catalog
              WHERE resource_kind = $1 AND provider = $2 AND sku = $3 AND component = $4
                AND effective_at <= $5 AND (expires_at IS NULL OR expires_at > $5)
              ORDER BY effective_at DESC, version DESC
              LIMIT 1
              """,
              [candidate.resource_kind, provider, sku, component, at],
              timeout: 1_000
            ).rows do
        %{
          provider: provider,
          sku: sku,
          component: component,
          meter_unit: unit,
          resource_kind: candidate.resource_kind,
          usd_micros_per_unit: rate
        }
      end

    selection =
      Pricing.resolve_component(
        prices,
        candidate.billing_account_id,
        Map.delete(candidate, :meter_unit),
        at
      )

    case selection do
      {:ok, %{meter_unit: unit}} when unit == candidate.meter_unit -> selection
      _ -> {:error, :missing_pricing}
    end
  end
end
