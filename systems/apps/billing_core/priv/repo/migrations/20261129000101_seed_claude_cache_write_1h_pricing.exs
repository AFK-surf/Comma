defmodule BillingCore.Repo.Migrations.SeedClaudeCacheWrite1hPricing do
  use Ecto.Migration

  @version "official-2026-11-29-claude-cache-write-1h"

  # Official source checked 2026-11-29:
  # https://platform.claude.com/docs/en/about-claude/pricing
  #   A one-hour cache write costs 2x the base input price of every Claude
  #   model (a five-minute write costs 1.25x, the existing cache_write price).
  # Salix marks Claude prompts for the one-hour cache. Each Claude input price,
  # at every provider, context tier and validity window it has, gains a
  # cache_write_1h price of twice its amount.
  def up do
    execute("""
    INSERT INTO meter_pricing_catalog
      (id,resource_kind,provider,sku,component,meter_unit,usd_micros_per_unit,
       credits_per_usd,effective_at,expires_at,version)
    SELECT '#{@version}:llm:' || provider || ':' || sku || ':' ||
             replace(component, 'input', 'cache_write_1h') || ':' ||
             floor(extract(epoch FROM effective_at))::bigint,
           resource_kind, provider, sku, replace(component, 'input', 'cache_write_1h'),
           meter_unit, usd_micros_per_unit * 2, credits_per_usd, effective_at, expires_at,
           '#{@version}'
    FROM meter_pricing_catalog
    WHERE resource_kind = 'llm'
      AND sku ILIKE '%claude%'
      AND component IN ('input', 'input:short_context', 'input:long_context')
    ON CONFLICT (id) DO NOTHING
    """)
  end

  # Charges retain their original pricing evidence.
  def down, do: :ok
end
