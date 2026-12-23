defmodule BillingCore.Repo.Migrations.SeedGpt61TerraFable5AndGrok47Pricing do
  use Ecto.Migration

  @version "official-2026-12-11-gpt61-terra-fable5-grok47"

  # Official sources checked 2026-12-11:
  # - OpenAI GPT-6.1 Terra (launched 2026-10-26):
  #   https://developers.openai.com/api/docs/models/gpt-6.1-terra
  #   Short context (<= 272K input): $1 input, $5 output, $0.05 cache read,
  #   $1.25 cache write per 1M tokens.
  #   Long context (> 272K input): 2x input/cache ($2 / $0.10 / $2.50),
  #   1.5x output ($7.50) per 1M tokens.
  # - Anthropic Claude Fable 5.1 (launched 2026-09-01) and Claude Fable 5.2
  #   (launched 2026-11-09):
  #   https://platform.claude.com/docs/en/about-claude/pricing
  #   1M context window is standard priced (no context-length tier); one-hour
  #   cache write is 2x input, five-minute cache write is 1.25x input.
  #   Fable 5.1: $10 input, $50 output, $0.25 cache read, $12.50 cache write,
  #   $20 cache_write_1h per 1M tokens. Seeded for both `anthropic` and
  #   `cloudflare-ai-gateway` (20261129000201 listed `claude-fable-5-1` before
  #   its Anthropic rows existed).
  #   Fable 5.2: $8 input, $40 output, $0.20 cache read, $10 cache write,
  #   $16 cache_write_1h per 1M tokens.
  # - xAI Grok 4.7 (launched 2026-09-21):
  #   https://docs.x.ai/developers/models/grok-4.7
  #   Short context (<= 200K input): $2 input, $6 output, $0.50 cache read.
  #   Long context (> 200K input): $4 input, $12 output, $1.00 cache read.
  def prices do
    gpt_prices("gpt-6.1-terra", ~U[2026-10-26 00:00:00Z], [1, 5, 0.05, 1.25]) ++
      claude_prices("anthropic", "claude-fable-5-1", ~U[2026-09-01 00:00:00Z], [
        10,
        50,
        0.25,
        12.5,
        20
      ]) ++
      claude_prices("cloudflare-ai-gateway", "claude-fable-5-1", ~U[2026-09-01 00:00:00Z], [
        10,
        50,
        0.25,
        12.5,
        20
      ]) ++
      claude_prices("anthropic", "claude-fable-5-2", ~U[2026-11-09 00:00:00Z], [
        8,
        40,
        0.2,
        10,
        16
      ]) ++
      claude_prices("cloudflare-ai-gateway", "claude-fable-5-2", ~U[2026-11-09 00:00:00Z], [
        8,
        40,
        0.2,
        10,
        16
      ]) ++
      grok_prices("grok-4.7", ~U[2026-09-21 00:00:00Z], [2, 6, 0.5])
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

  defp gpt_prices(sku, start, amounts) do
    for name <- [sku, "openai/" <> sku],
        {tier, multipliers} <- [
          {"short_context", [1, 1, 1, 1]},
          {"long_context", [2, 1.5, 2, 2]}
        ],
        {component, {amount, multiplier}} <-
          Enum.zip(~w(input output cache_read cache_write), Enum.zip(amounts, multipliers)) do
      price("openai", name, component <> ":" <> tier, amount * multiplier, start)
    end
  end

  defp claude_prices(provider, sku, start, amounts) do
    for {component, amount} <-
          Enum.zip(~w(input output cache_read cache_write cache_write_1h), amounts) do
      price(provider, sku, component, amount, start)
    end
  end

  defp grok_prices(sku, start, amounts) do
    for name <- [sku, "x-ai/" <> sku],
        {tier, multiplier} <- [{"short_context", 1}, {"long_context", 2}],
        {component, amount} <- Enum.zip(~w(input output cache_read), amounts) do
      price("x-ai", name, component <> ":" <> tier, amount * multiplier, start)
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
