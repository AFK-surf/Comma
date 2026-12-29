defmodule BillingCore.Repo.Migrations.SeedGpt62AndGpt63Pricing do
  use Ecto.Migration

  @version "official-2026-12-28-gpt62-gpt63"

  # Official sources (matching model_catalog.json snapshot 2026-12-24):
  # - OpenAI GPT-6.2 Sol (launched 2026-11-17):
  #   Short context (<= 272K input): $2 input, $10 output, $0.10 cache read,
  #   $2.50 cache write per 1M tokens.
  #   Long context (> 272K input): 2x input/cache ($4 / $0.20 / $5.00),
  #   1.5x output ($15.00) per 1M tokens.
  # - OpenAI GPT-6.2 Astra (launched 2026-11-17) and GPT-6.3 Astra (launched 2026-12-11):
  #   Short context (<= 272K input): $8 input, $40 output, $0.40 cache read,
  #   $10.00 cache write per 1M tokens.
  #   Long context (> 272K input): 2x input/cache ($16 / $0.80 / $20.00),
  #   1.5x output ($60.00) per 1M tokens.
  # - Seeded for every paid platform API-key route in `model_catalog.json`
  #   (`openai`, `cloudflare-ai-gateway`, `openrouter`, `vercel-ai-gateway`,
  #   `opencode`, and `azure-openai` where routed) plus direct `openai/<model>`
  #   aliases with the exact `(provider, sku)` emitted by
  #   `SalixAgent.AccountPool.platform_routes/1`, so both runtime metering and
  #   exact-match Admin Hosted Models allowlist checks succeed.
  @gpt62_sol_routes [
    {"openai", "gpt-6.2-sol"},
    {"openai", "openai/gpt-6.2-sol"},
    {"cloudflare-ai-gateway", "gpt-6.2-sol"},
    {"openrouter", "openai/gpt-6.2-sol"},
    {"vercel-ai-gateway", "openai/gpt-6.2-sol"},
    {"opencode", "gpt-6.2-sol"},
    {"azure-openai", "gpt-6.2-sol"}
  ]

  @gpt62_astra_routes [
    {"openai", "gpt-6.2-astra"},
    {"openai", "openai/gpt-6.2-astra"},
    {"cloudflare-ai-gateway", "gpt-6.2-astra"},
    {"openrouter", "openai/gpt-6.2-astra"},
    {"vercel-ai-gateway", "openai/gpt-6.2-astra"},
    {"opencode", "gpt-6.2-astra"},
    {"azure-openai", "gpt-6.2-astra"}
  ]

  @gpt63_astra_routes [
    {"openai", "gpt-6.3-astra"},
    {"openai", "openai/gpt-6.3-astra"},
    {"cloudflare-ai-gateway", "gpt-6.3-astra"},
    {"openrouter", "openai/gpt-6.3-astra"},
    {"vercel-ai-gateway", "openai/gpt-6.3-astra"},
    {"opencode", "gpt-6.3-astra"}
  ]

  def prices do
    gpt_prices(@gpt62_sol_routes, ~U[2026-11-17 00:00:00Z], [2, 10, 0.1, 2.5]) ++
      gpt_prices(@gpt62_astra_routes, ~U[2026-11-17 00:00:00Z], [8, 40, 0.4, 10]) ++
      gpt_prices(@gpt63_astra_routes, ~U[2026-12-11 00:00:00Z], [8, 40, 0.4, 10])
  end

  def up do
    for p <- prices() do
      execute("""
      INSERT INTO meter_pricing_catalog
        (id,resource_kind,provider,sku,component,meter_unit,usd_micros_per_unit,
         credits_per_usd,effective_at,expires_at,version)
      VALUES ('#{p.id}','#{p.resource_kind}','#{p.provider}','#{p.sku}',
        '#{p.component}','#{p.meter_unit}',#{p.usd_micros_per_unit},1000000,
        TIMESTAMPTZ '#{p.effective_at}',NULL,'#{p.version}')
      ON CONFLICT (id) DO NOTHING
      """)
    end
  end

  # Charges retain their original pricing evidence.
  def down, do: :ok

  defp gpt_prices(routes, start, amounts) do
    for {provider, sku} <- routes,
        {tier, multipliers} <- [
          {"short_context", [1, 1, 1, 1]},
          {"long_context", [2, 1.5, 2, 2]}
        ],
        {component, {amount, multiplier}} <-
          Enum.zip(~w(input output cache_read cache_write), Enum.zip(amounts, multipliers)) do
      price(provider, sku, component <> ":" <> tier, amount * multiplier, start)
    end
  end

  defp price(provider, sku, component, amount, start) do
    %{
      id: "#{@version}:llm:#{provider}:#{sku}:#{component}:#{DateTime.to_unix(start)}",
      resource_kind: "llm",
      provider: provider,
      sku: sku,
      component: component,
      meter_unit: "token",
      usd_micros_per_unit: amount,
      effective_at: start,
      version: @version
    }
  end
end
