defmodule BillingCore.Repo.Migrations.SeedGptLive12Prices do
  use Ecto.Migration

  @version "official-gpt-live-1.2-2026-12-18"
  @start ~U[2026-12-18 00:00:00Z]

  # Official source checked 2026-12-18:
  # https://developers.openai.com/api/docs/models/gpt-live-1.2
  # Active audio session: $0.05/min (50,000 micros / 60 per second).
  def prices do
    [price("voice", "openai", "gpt-live-1.2", "model_seconds", "second", 50_000 / 60)] ++
      for carrier <- ~w(signal websocket),
          do:
            price(
              "voice",
              "openai",
              "gpt-live-1.2",
              "carrier_seconds:" <> carrier,
              "second",
              0
            )
  end

  def up, do: execute(insert_sql())

  # Charges retain their original pricing evidence.
  def down, do: :ok

  def insert_sql do
    values =
      for p <- prices() do
        """
        ('#{p.id}', '#{p.resource_kind}', '#{p.provider}', '#{p.sku}', '#{p.component}',
         '#{p.meter_unit}', #{p.usd_micros_per_unit}, #{p.credits_per_usd},
         TIMESTAMPTZ '#{p.effective_at}', NULL, '#{p.version}')
        """
      end

    """
    INSERT INTO meter_pricing_catalog
      (id, resource_kind, provider, sku, component, meter_unit, usd_micros_per_unit,
       credits_per_usd, effective_at, expires_at, version)
    VALUES #{Enum.join(values, ",")}
    ON CONFLICT (id) DO NOTHING
    """
  end

  defp price(kind, provider, sku, component, unit, amount) do
    %{
      id: "#{@version}:#{kind}:#{provider}:#{sku}:#{component}:#{DateTime.to_unix(@start)}",
      resource_kind: kind,
      provider: provider,
      sku: sku,
      component: component,
      meter_unit: unit,
      usd_micros_per_unit: amount,
      credits_per_usd: 1_000_000,
      effective_at: @start,
      expires_at: nil,
      version: @version
    }
  end
end
