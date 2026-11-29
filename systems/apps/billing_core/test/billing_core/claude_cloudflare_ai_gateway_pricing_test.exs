defmodule BillingCore.ClaudeCloudflareAiGatewayPricingTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  alias BillingCore.{Charges, State}

  @catalog Path.expand("../../../salix_agent/priv/model_catalog.json", __DIR__)

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
  end

  test "every Claude model on a Cloudflare AI Gateway route has its Anthropic prices" do
    routes =
      for model <- @catalog |> File.read!() |> Jason.decode!() |> Map.fetch!("models"),
          String.starts_with?(model["id"], "claude-"),
          gateway = get_in(model, ["routes", "cloudflare-ai-gateway", "model"]),
          anthropic = get_in(model, ["routes", "anthropic", "model"]),
          prices(anthropic, "anthropic") != [],
          do: {anthropic, gateway}

    assert length(routes) >= 13
    assert "claude-sonnet-5-5" in Enum.map(routes, &elem(&1, 0))

    for {anthropic, gateway} <- routes do
      expected = prices(anthropic, "anthropic")
      assert prices(gateway, "cloudflare-ai-gateway") == expected, gateway
      assert Enum.any?(expected, &String.starts_with?(elem(&1, 0), "cache_write_1h")), gateway
    end
  end

  test "Claude Haiku 5.5 through the gateway charges the rate for the prompt length" do
    at = ~U[2026-11-30 00:00:00Z]
    short = [input: 89_000, cache_read: 10_000, cache_write: 1_000, output: 1_000]
    long = [input: 89_001, cache_read: 10_000, cache_write: 1_000, output: 1_000]
    state = State.new(pricing_catalog: catalog("claude-haiku-5-5"))

    for {usage, credits} <- [{short, 9_625}, {long, 48_125}] do
      assert {:ok, %{charged_credits: ^credits}, _} =
               Charges.charge_meter_event(%{
                 state: state,
                 billing_account_id: "pricing-test",
                 source_key: "usage",
                 resource_kind: "llm",
                 provider: "cloudflare-ai-gateway",
                 sku: "claude-haiku-5-5",
                 metered_at: at,
                 quantity: 0,
                 typed_sink: false,
                 meter_components:
                   Enum.map(usage, fn {c, n} ->
                     %{component: to_string(c), quantity: n, meter_unit: "token"}
                   end)
               })
    end
  end

  defp prices(sku, provider) do
    BillingCore.Repo.query!(
      """
      SELECT component, usd_micros_per_unit::text, effective_at, expires_at
      FROM meter_pricing_catalog
      WHERE resource_kind = 'llm' AND provider = $1 AND sku = $2
      ORDER BY component, effective_at
      """,
      [provider, sku]
    ).rows
    |> Enum.map(&List.to_tuple/1)
  end

  defp catalog(sku) do
    for {component, amount, effective_at, expires_at} <- prices(sku, "cloudflare-ai-gateway") do
      %{
        resource_kind: "llm",
        provider: "cloudflare-ai-gateway",
        sku: sku,
        component: component,
        meter_unit: "token",
        usd_micros_per_unit: amount |> Float.parse() |> elem(0),
        effective_at: effective_at,
        expires_at: expires_at
      }
    end
  end
end
