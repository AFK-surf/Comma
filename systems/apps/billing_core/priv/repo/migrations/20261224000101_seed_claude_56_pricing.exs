defmodule BillingCore.Repo.Migrations.SeedClaude56Pricing do
  use Ecto.Migration

  @version "official-2026-12-24-claude-5.6"

  # Official source checked 2026-12-24:
  # https://platform.claude.com/docs/en/about-claude/pricing
  #   1M context window is standard priced (no context-length tier); five-minute
  #   cache write is 1.25x input and one-hour cache write is 2x input.
  #   Claude Opus 5.6 (launched 2026-12-21): $4 input, $20 output, $0.20 cache
  #   read, $5 cache write (5m), $8 cache_write_1h per 1M tokens.
  #   Claude Sonnet 5.6 (launched 2026-12-21): $2 input, $10 output, $0.10 cache
  #   read, $2.50 cache write (5m), $4 cache_write_1h per 1M tokens.
  #   Seeded for every paid platform API-key route in `model_catalog.json`
  #   (`anthropic`, `cloudflare-ai-gateway`, `openrouter`, `vercel-ai-gateway`,
  #   `opencode`, `azure-openai`) with the exact `(provider, sku)` emitted by
  #   `SalixAgent.AccountPool.platform_routes/1` so both runtime metering and
  #   exact-match Admin Hosted Models allowlist checks succeed.
  @opus_routes [
    {"anthropic", "claude-opus-5-6"},
    {"cloudflare-ai-gateway", "claude-opus-5-6"},
    {"openrouter", "anthropic/claude-opus-5.6"},
    {"vercel-ai-gateway", "anthropic/claude-opus-5.6"},
    {"opencode", "claude-opus-5-6"},
    {"azure-openai", "claude-opus-5-6"}
  ]

  @sonnet_routes [
    {"anthropic", "claude-sonnet-5-6"},
    {"cloudflare-ai-gateway", "claude-sonnet-5-6"},
    {"openrouter", "anthropic/claude-sonnet-5.6"},
    {"vercel-ai-gateway", "anthropic/claude-sonnet-5.6"},
    {"opencode", "claude-sonnet-5-6"},
    {"azure-openai", "claude-sonnet-5-6"}
  ]

  def prices do
    Enum.flat_map(@opus_routes, fn {provider, sku} ->
      claude_prices(provider, sku, ~U[2026-12-21 00:00:00Z], [4, 20, 0.2, 5, 8])
    end) ++
      Enum.flat_map(@sonnet_routes, fn {provider, sku} ->
        claude_prices(provider, sku, ~U[2026-12-21 00:00:00Z], [2, 10, 0.1, 2.5, 4])
      end)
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

  defp claude_prices(provider, sku, start, amounts) do
    for {component, amount} <-
          Enum.zip(~w(input output cache_read cache_write cache_write_1h), amounts) do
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
end
