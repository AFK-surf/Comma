defmodule BillingCore.Repo.Migrations.SeedClaudeCloudflareAiGatewayPricing do
  use Ecto.Migration

  @version "official-2026-11-29-claude-cloudflare-ai-gateway"

  # A platform model tier or platform API key on a Cloudflare AI Gateway
  # Profile meters the Profile's source, `cloudflare-ai-gateway`, and the
  # catalog request id of the model (`SalixAgent.PlatformModels`,
  # `SalixAgent.AccountPool`). For Claude that id is the Anthropic model id
  # (`model_catalog.json` routes). The gateway passes the Anthropic list price
  # through, so each of these models gets a copy of every Anthropic price it
  # has: each component, context tier and validity window, the one-hour cache
  # write included (`20261129000101`).
  #
  # Official sources checked 2026-11-29:
  # https://platform.claude.com/docs/en/about-claude/pricing
  # https://developers.cloudflare.com/ai-gateway/usage/providers/anthropic/
  @skus ~w(
    claude-fable-5 claude-fable-5-1 claude-haiku-4-5 claude-haiku-5-5
    claude-opus-4-5 claude-opus-4-6 claude-opus-4-7 claude-opus-4-8
    claude-opus-5 claude-opus-5-5 claude-sonnet-4-5 claude-sonnet-4-6
    claude-sonnet-5 claude-sonnet-5-5
  )

  def up do
    skus = Enum.map_join(@skus, ",", &"'#{&1}'")

    execute("""
    INSERT INTO meter_pricing_catalog
      (id,resource_kind,provider,sku,component,meter_unit,usd_micros_per_unit,
       credits_per_usd,effective_at,expires_at,version)
    SELECT '#{@version}:llm:cloudflare-ai-gateway:' || sku || ':' || component || ':' ||
             floor(extract(epoch FROM effective_at))::bigint,
           resource_kind, 'cloudflare-ai-gateway', sku, component, meter_unit,
           usd_micros_per_unit, credits_per_usd, effective_at, expires_at, '#{@version}'
    FROM meter_pricing_catalog
    WHERE resource_kind = 'llm' AND provider = 'anthropic'
      AND sku IN (#{skus})
    ON CONFLICT (id) DO NOTHING
    """)
  end

  # Charges retain their original pricing evidence.
  def down, do: :ok
end
