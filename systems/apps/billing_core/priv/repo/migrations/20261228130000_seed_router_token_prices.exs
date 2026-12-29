defmodule BillingCore.Repo.Migrations.SeedRouterTokenPrices do
  use Ecto.Migration

  # USD per million tokens, checked 2026-12-28. The fixed Router uses the
  # gateway request ID, not Google's public model ID (gemini-helium).
  # https://openrouter.ai/api/v1/models
  # https://ai.google.dev/gemini-api/docs/pricing#gemini-helium
  def up do
    execute("""
    INSERT INTO meter_pricing_catalog
      (id, resource_kind, provider, sku, component, meter_unit,
       usd_micros_per_unit, credits_per_usd, effective_at, version)
    SELECT concat_ws(':', 'router-2026-12-28', 'llm', provider, sku, component),
           'llm', provider, sku, component, 'token', amount, 1000000,
           CURRENT_TIMESTAMP, 'router-2026-12-28'
    FROM (VALUES
      ('openrouter', 'deepseek/deepseek-v4.1-flash-1017', 0.04, 0.30, 0.0111),
      ('openrouter', 'deepseek/deepseek-v4.1-flash-1214', 0.02, 0.10, 0.018),
      ('openrouter', 'deepseek/deepseek-v4.1-flash', 0.05, 0.24, 0.018),
      ('cloudflare-ai-gateway', 'google-ai-studio/gemini-4-helium', 1.50, 7.50, 0.075)
    ) AS routes(provider, sku, input_price, output_price, cached_price)
    CROSS JOIN LATERAL (VALUES
      ('input', input_price), ('output', output_price), ('cache_read', cached_price)
    ) AS prices(component, amount)
    ON CONFLICT (id) DO NOTHING
    """)
  end

  # Preserve the pricing evidence for settled charges.
  def down, do: :ok
end
