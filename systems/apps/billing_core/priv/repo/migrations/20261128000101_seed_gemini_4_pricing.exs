defmodule BillingCore.Repo.Migrations.SeedGemini4Pricing do
  use Ecto.Migration

  @version "official-2026-11-28-gemini-4"
  @intro_end ~U[2026-12-01 00:00:00Z]

  # A catalog-route call meters provider `gemini` and the model id, whichever
  # key serves it. A platform model tier on a Cloudflare AI Gateway Profile
  # meters the Profile's source, `cloudflare-ai-gateway`, and the tier's model,
  # the catalog request id `google-ai-studio/<model>` (`SalixAgent.PlatformModels`).
  # The gateway passes the Google list price through.
  #
  # Official sources checked 2026-11-28:
  # https://aistudio.google.com/docs/pricing
  # https://aistudio.google.com/docs/models/gemini-4-argon (and -carbon, -neon, -hydrogen)
  # https://blog.google/innovation-and-ai/models-and-research/gemini-models/introducing-gemini-4-argon/
  # https://blog.google/innovation-and-ai/models-and-research/gemini-models/gemini-4-carbon-now-available/
  # https://blog.google/innovation-and-ai/models-and-research/gemini-models/introducing-gemini-4-hydrogen/
  # https://blog.google/innovation-and-ai/models-and-research/gemini-models/introducing-gemini-4-neon/
  #   Standard paid tier, per 1M tokens, input / output / cached input. No
  #   context-length tier and no cache write price (implicit caching only).
  #   Argon (launched 2026-10-13) and Carbon (2026-11-10): $2 / $10 / $0.10
  #   "through November 30, 2026", then $4 / $20 / $0.20 "starting December 1,
  #   2026". Google gives no time zone; the change applies at 00:00 UTC.
  #   Hydrogen (2026-11-12): $1.50 / $7.50 / $0.075. Neon (2026-11-18):
  #   $3 / $15 / $0.15. No scheduled change for either.
  def prices do
    [
      {"gemini-4-argon", ~U[2026-10-13 00:00:00Z], [2, 10, 0.1], @intro_end},
      {"gemini-4-argon", @intro_end, [4, 20, 0.2], nil},
      {"gemini-4-carbon", ~U[2026-11-10 00:00:00Z], [2, 10, 0.1], @intro_end},
      {"gemini-4-carbon", @intro_end, [4, 20, 0.2], nil},
      {"gemini-4-hydrogen", ~U[2026-11-12 00:00:00Z], [1.5, 7.5, 0.075], nil},
      {"gemini-4-neon", ~U[2026-11-18 00:00:00Z], [3, 15, 0.15], nil}
    ]
    |> Enum.flat_map(fn {model, start, amounts, finish} ->
      llm("gemini", model, start, amounts, finish) ++
        llm("cloudflare-ai-gateway", "google-ai-studio/" <> model, start, amounts, finish)
    end)
  end

  def up do
    for p <- prices() do
      expires = if p.expires_at, do: "TIMESTAMPTZ '#{p.expires_at}'", else: "NULL"

      execute("""
      INSERT INTO meter_pricing_catalog
        (id,resource_kind,provider,sku,component,meter_unit,usd_micros_per_unit,
         credits_per_usd,effective_at,expires_at,version)
      VALUES ('#{p.id}','#{p.resource_kind}','#{p.provider}','#{p.sku}',
        '#{p.component}','#{p.meter_unit}',#{p.usd_micros_per_unit},1000000,
        TIMESTAMPTZ '#{p.effective_at}',#{expires},'#{p.version}')
      ON CONFLICT (id) DO NOTHING
      """)
    end
  end

  # Charges retain their original pricing evidence.
  def down, do: :ok

  defp llm(provider, sku, start, amounts, finish) do
    for {component, amount} <- Enum.zip(~w(input output cache_read), amounts) do
      %{
        id: "#{@version}:llm:#{provider}:#{sku}:#{component}:#{DateTime.to_unix(start)}",
        resource_kind: "llm",
        provider: provider,
        sku: sku,
        component: component,
        meter_unit: "token",
        usd_micros_per_unit: amount,
        credits_per_usd: 1_000_000,
        effective_at: start,
        expires_at: finish,
        version: @version
      }
    end
  end
end
