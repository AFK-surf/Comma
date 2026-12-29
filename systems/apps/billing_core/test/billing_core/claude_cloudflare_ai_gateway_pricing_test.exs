defmodule BillingCore.ClaudeCloudflareAiGatewayPricingTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  alias BillingCore.{Repo, RepoCharges}

  @catalog Path.expand("../../../salix_agent/priv/model_catalog.json", __DIR__)

  setup do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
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

    for {usage, credits, rates} <- [
          {short, 9_625, [0.1, 0.01, 0.125, 0.5]},
          {long, 48_125, [0.5, 0.05, 0.625, 2.5]}
        ] do
      uniq = SystemsRuntime.Proc.unique_integer([:positive])

      event = %{
        repo: Repo,
        billing_account_id: "acct_haiku_gateway_#{uniq}",
        source_key: "haiku_gateway:#{uniq}",
        resource_kind: "llm",
        provider: "cloudflare-ai-gateway",
        sku: "claude-haiku-5-5",
        metered_at: at,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: "ws_haiku_gateway_#{uniq}",
        typed_sink: false,
        meter_components:
          Enum.map(usage, fn {component, quantity} ->
            %{component: component, quantity: quantity, meter_unit: :token}
          end)
      }

      assert {:ok,
              %{id: id, status: "grace", charged_credits: ^credits, pricing_components: priced}} =
               RepoCharges.charge_meter_event(event)

      assert Enum.map(priced, &{&1.component, &1.quantity, &1.usd_micros_per_unit}) ==
               Enum.map(Enum.zip(usage, rates), fn {{component, quantity}, rate} ->
                 {component, quantity, rate}
               end)

      assert {:ok, %{id: ^id, status: "grace", charged_credits: ^credits, idempotent: true}} =
               RepoCharges.charge_meter_event(event)
    end
  end

  defp prices(sku, provider) do
    Repo.query!(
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
end
