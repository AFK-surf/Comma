defmodule BillingCore.Repo.Migrations.SeedJev116Prices do
  use Ecto.Migration

  @version "official-jev-1.16-2026-12-20"
  @launch ~U[2026-12-16 00:00:00Z]
  @standard ~U[2027-01-01 00:00:00Z]

  # Official source checked 2026-12-20:
  # https://docs.typesafe.ai/models
  # Introductory $0.021 per million input tokens through 2026-12-31 (UTC),
  # then the standard $0.042. Output tokens are free.
  def prices do
    for sku <- ["jev-1.16", "jev-1.16.0", "typesafe/jev-1.16", "typesafe/jev-1.16.0"],
        {start, finish, input} <- [{@launch, @standard, 0.021}, {@standard, nil, 0.042}],
        {component, amount} <- [{:input, input}, {:output, 0}] do
      %{
        id: "#{@version}:llm:typesafe:#{sku}:#{component}:#{DateTime.to_unix(start)}",
        resource_kind: :llm,
        provider: "typesafe",
        sku: sku,
        component: component,
        meter_unit: :token,
        usd_micros_per_unit: amount,
        credits_per_usd: 1_000_000,
        effective_at: start,
        expires_at: finish,
        version: @version
      }
    end
  end

  def up, do: execute(insert_sql())

  # Charges retain their original pricing evidence.
  def down, do: :ok

  def insert_sql do
    values =
      for p <- prices() do
        expires = if p.expires_at, do: "TIMESTAMPTZ '#{p.expires_at}'", else: "NULL"

        """
        ('#{p.id}', '#{p.resource_kind}', '#{p.provider}', '#{p.sku}', '#{p.component}',
         '#{p.meter_unit}', #{p.usd_micros_per_unit}, #{p.credits_per_usd},
         TIMESTAMPTZ '#{p.effective_at}', #{expires}, '#{p.version}')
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
end
