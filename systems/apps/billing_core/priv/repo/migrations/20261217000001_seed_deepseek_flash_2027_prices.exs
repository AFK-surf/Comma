defmodule BillingCore.Repo.Migrations.SeedDeepSeekFlash2027Prices do
  use Ecto.Migration

  @version "official-deepseek-flash-2027"
  # DeepSeek Flash prices and UTC peak hours, checked 2026-12-17:
  # https://api-docs.deepseek.com/quick_start/pricing/
  # 2027 holiday notice, 国办发明电〔2026〕10号, issued 2026-11-05:
  # https://www.shache.gov.cn/scx/c118335/202611/6dbd74b2ceba40f886c7decc9a81e527.shtml
  # Weekend make-up workdays remain off-peak under DeepSeek's weekday rule.
  @holidays [
    Date.range(~D[2027-01-01], ~D[2027-01-03]),
    Date.range(~D[2027-02-05], ~D[2027-02-13]),
    Date.range(~D[2027-04-03], ~D[2027-04-05]),
    Date.range(~D[2027-05-01], ~D[2027-05-05]),
    Date.range(~D[2027-06-09], ~D[2027-06-09]),
    Date.range(~D[2027-09-15], ~D[2027-09-15]),
    Date.range(~D[2027-10-01], ~D[2027-10-07])
  ]

  def up, do: execute(insert_sql())

  # Charges retain their original pricing evidence.
  def down, do: :ok

  def insert_sql do
    values =
      for date <- Date.range(~D[2027-01-01], ~D[2027-12-31]),
          {first, last, peak?} <- windows(date),
          midnight = DateTime.new!(date, ~T[00:00:00]),
          start = DateTime.add(midnight, first * 3600),
          finish = DateTime.add(midnight, last * 3600),
          {component, peak, off_peak} <- [
            {"input", "0.30", "0.15"},
            {"output", "1.20", "0.60"},
            {"cache_read", "0.006", "0.003"}
          ] do
        id = "#{@version}:llm:deepseek:deepseek-flash:#{component}:#{DateTime.to_unix(start)}"
        rate = if peak?, do: peak, else: off_peak

        """
        ('#{id}', 'llm', 'deepseek', 'deepseek-flash', '#{component}', 'token',
         #{rate}, 1000000, TIMESTAMPTZ '#{start}', TIMESTAMPTZ '#{finish}', '#{@version}')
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

  defp windows(date) do
    if Date.day_of_week(date) <= 5 and not Enum.any?(@holidays, &(date in &1)),
      do: [{0, 1, false}, {1, 4, true}, {4, 6, false}, {6, 10, true}, {10, 24, false}],
      else: [{0, 24, false}]
  end
end
