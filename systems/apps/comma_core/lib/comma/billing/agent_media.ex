defmodule Comma.Billing.AgentMedia do
  @moduledoc false

  require Logger

  alias BillingCore.{MediaJobs, Pricing, Repo}
  alias Ecto.Adapters.SQL

  def acquire(request) do
    at = SystemsClock.utc_now()

    with {:ok, price} <- __MODULE__.quote(request, at) do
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
        missing_pricing()
      end
    else
      {:error, :missing_pricing} -> missing_pricing()
      {:error, _} = error -> error
    end
  end

  defp missing_pricing do
    Logger.error("Platform media billing price is missing")
    BillingTelemetry.emit_missing_pricing(SystemsObservability.Context.current_surface(), :ingest)
    {:error, :missing_pricing}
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

  @doc "Get the active positive price for a media route at the given time."
  def quote(request, at) do
    catalog =
      case request[:catalog_model] do
        id when is_binary(id) and id != "" -> [{"catalog", id, request.component}]
        _ -> []
      end

    exact = [{request.provider, request.sku, request.component}]

    normalized =
      case request[:canonical_provider] do
        nil -> []
        provider -> [{provider, request.sku, request.component}]
      end

    (catalog ++ exact ++ normalized ++ Pricing.component_candidates(request))
    |> Enum.uniq()
    |> Enum.reduce_while({:error, :missing_pricing}, fn identity, _acc ->
      case active_price(request, identity, at) do
        {:ok, price} -> {:halt, {:ok, price}}
        {:error, :missing_pricing} = error -> {:cont, error}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp active_price(request, {provider, sku, component}, at) do
    statement = """
    SELECT usd_micros_per_unit, meter_unit
    FROM meter_pricing_catalog
    WHERE resource_kind = $1 AND provider = $2 AND sku = $3 AND component = $4
      AND effective_at <= $5 AND (expires_at IS NULL OR expires_at > $5)
    ORDER BY effective_at DESC, version DESC
    LIMIT 1
    """

    case SQL.query(Repo, statement, [request.resource_kind, provider, sku, component, at],
           timeout: 1_000
         ) do
      {:ok, %{rows: [[%Decimal{coef: coefficient} = rate, unit]]}}
      when unit == request.meter_unit and is_integer(coefficient) ->
        if Decimal.compare(rate, 0) == :gt do
          {:ok, %{provider: provider, sku: sku, usd_micros_per_unit: rate}}
        else
          {:error, :missing_pricing}
        end

      {:ok, _} ->
        {:error, :missing_pricing}

      {:error, _} ->
        {:error, :pricing_lookup_unavailable}
    end
  end
end
