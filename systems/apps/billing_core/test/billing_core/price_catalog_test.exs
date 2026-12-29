defmodule BillingCore.PriceCatalogTest do
  use SystemsClock.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  alias BillingCore.{PriceCatalog, Repo}
  alias BillingCore.PricingCoverage.Cache
  alias Ecto.Adapters.SQL

  @routes [{"image", "image"}, {"video", "second"}, {"audio", "second"}, {"3d", "request"}]

  setup_all do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    unless SystemsRuntime.Proc.whereis(Cache), do: start_supervised!(Cache)
    Ecto.Migrator.run(Repo, :up, all: true)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    :ok
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
  end

  test "projects each price once and invalidates pricing coverage" do
    contents = batch(1, "1.25")
    refute PriceCatalog.current?(Repo, contents)

    key = {Repo, [{"catalog-fixture", "projection"}]}
    Cache.put(key, :cached, 60_000)
    assert Cache.get(key) == {:ok, :cached}
    assert :ok = PriceCatalog.project(Repo, contents)
    assert Cache.get(key) == :miss
    rows = catalog_rows()
    assert length(rows) == 4

    assert :ok = PriceCatalog.project(Repo, contents)
    assert catalog_rows() == rows
    assert PriceCatalog.current?(Repo, contents)
  end

  test "a conflicting ID rolls back every new row in that batch" do
    %{"entries" => entries} = JSON.decode!(batch(1, "1.25"))
    original = Enum.find(entries, &(&1["resource_kind"] == "video"))

    assert :ok =
             PriceCatalog.project(Repo, JSON.encode!(%{batch_version: 1, entries: [original]}))

    rows = catalog_rows()

    conflict = batch(1, "2.50")
    assert {:error, :price_catalog_conflict} = PriceCatalog.project(Repo, conflict)
    refute PriceCatalog.current?(Repo, conflict)
    assert catalog_rows() == rows
  end

  test "a larger batch can restore an old price without replacing any rows" do
    for {batch_version, amount} <- [{9, "1.25"}, {10, "2.50"}, {11, "1.25"}] do
      assert :ok = PriceCatalog.project(Repo, batch(batch_version, amount))

      for {kind, _unit} <- @routes do
        assert %{rows: [[price]]} =
                 SQL.query!(
                   Repo,
                   """
                   SELECT usd_micros_per_unit
                   FROM meter_pricing_catalog
                   WHERE resource_kind = $1 AND provider = 'catalog-fixture'
                     AND sku = 'projection' AND component = 'generation'
                   ORDER BY effective_at DESC, version DESC LIMIT 1
                   """,
                   [kind]
                 )

        assert Decimal.equal?(price, Decimal.new(amount))
      end
    end

    assert length(catalog_rows()) == 12
  end

  test "requires a separate one-hour price in the same Claude context tier and window" do
    base = %{
      "resource_kind" => "llm",
      "provider" => "catalog",
      "sku" => "claude-window-fixture",
      "component" => "cache_write:short_context",
      "meter_unit" => "token",
      "effective_at" => "2026-12-29T00:00:00Z",
      "usd_micros_per_unit" => "1.25"
    }

    later = %{
      base
      | "component" => "cache_write_1h:short_context",
        "effective_at" => "2026-12-29T01:00:00Z"
    }

    assert_raise ArgumentError, ~r/missing cache_write_1h:short_context/, fn ->
      PriceCatalog.project(Repo, JSON.encode!(%{batch_version: 1, entries: [base, later]}))
    end

    one_hour = %{later | "effective_at" => base["effective_at"], "usd_micros_per_unit" => "2"}

    assert :ok =
             PriceCatalog.project(
               Repo,
               JSON.encode!(%{batch_version: 1, entries: [base, one_hour, later]})
             )
  end

  defp batch(version, amount) do
    entries =
      for {kind, unit} <- @routes do
        %{
          resource_kind: kind,
          provider: "catalog-fixture",
          sku: "projection",
          component: "generation",
          meter_unit: unit,
          effective_at: "2026-12-29T00:00:00Z",
          usd_micros_per_unit: amount
        }
      end

    JSON.encode!(%{batch_version: version, entries: entries})
  end

  defp catalog_rows do
    SQL.query!(Repo, """
    SELECT id, usd_micros_per_unit, effective_at, inserted_at
    FROM meter_pricing_catalog
    WHERE provider = 'catalog-fixture' AND sku = 'projection'
    ORDER BY id
    """).rows
  end
end
