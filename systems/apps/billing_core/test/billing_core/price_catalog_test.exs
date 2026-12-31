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

  test "public model prices exclude audio rows for the same SKU" do
    sku = "gemini-3.8-flash"

    llm = %{
      "sku" => sku,
      "resource_kind" => "llm",
      "provider" => "catalog",
      "component" => "input",
      "meter_unit" => "token",
      "effective_at" => "2026-12-28T00:00:00Z",
      "usd_micros_per_unit" => "1.25"
    }

    audio = %{
      llm
      | "resource_kind" => "audio",
        "component" => "model_seconds",
        "meter_unit" => "second"
    }

    assert PriceCatalog.public_prices(sku, ~U[2026-12-29 00:00:00Z], %{sku => [audio, llm]}) ==
             [llm]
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

  test "projects the full shipped catalog idempotently with bounded bulk queries and verifies current?/1" do
    contents = PriceCatalog.contents!()
    %{"entries" => shipped_entries} = JSON.decode!(contents)
    assert length(shipped_entries) > 2_000
    chunks = div(length(shipped_entries) + 1_999, 2_000)

    {first_result, first_queries} =
      count_data_queries(fn -> PriceCatalog.project(Repo, contents) end)

    assert first_result == :ok
    assert first_queries > 0 and first_queries <= 2 * chunks

    {current_result, current_queries} =
      count_data_queries(fn -> PriceCatalog.current?(Repo, contents) end)

    assert current_result == true
    assert current_queries > 0 and current_queries <= chunks

    {repeat_result, repeat_queries} =
      count_data_queries(fn -> PriceCatalog.project(Repo, contents) end)

    assert repeat_result == :ok
    assert repeat_queries > 0 and repeat_queries <= 2 * chunks

    assert PriceCatalog.current?(Repo, contents)
  end

  test "cross-chunk (>2000 rows) conflict rolls back earlier chunks and identical cross-chunk duplicates succeed" do
    # Seed one existing row whose ID sorts after 2,004 earlier entries (lands in chunk 2).
    seed_entry = %{
      "resource_kind" => "video",
      "provider" => "catalog-fixture",
      "sku" => "projection",
      "component" => "z_chunk2_conflict",
      "meter_unit" => "second",
      "effective_at" => "2026-12-29T00:00:00Z",
      "usd_micros_per_unit" => "1.25"
    }

    assert :ok =
             PriceCatalog.project(
               Repo,
               JSON.encode!(%{batch_version: 1, entries: [seed_entry]})
             )

    existing_rows = catalog_rows()
    assert length(existing_rows) == 1

    # Build 2,004 distinct entries that sort before seed_entry (chunk 1 = 2,000, chunk 2 = 4 + conflict).
    prefix_entries =
      for i <- 1..2_004 do
        %{
          "resource_kind" => "image",
          "provider" => "catalog-fixture",
          "sku" => "projection",
          "component" => "a_row_" <> String.pad_leading(Integer.to_string(i), 4, "0"),
          "meter_unit" => "image",
          "effective_at" => "2026-12-29T00:00:00Z",
          "usd_micros_per_unit" => "1.00"
        }
      end

    conflicting_chunk2 = %{seed_entry | "usd_micros_per_unit" => "9.99"}

    conflict_batch =
      JSON.encode!(%{batch_version: 1, entries: prefix_entries ++ [conflicting_chunk2]})

    assert {:error, :price_catalog_conflict} = PriceCatalog.project(Repo, conflict_batch)
    # Chunk 1's 2,000 rows must all be rolled back; only the original seed row remains.
    assert catalog_rows() == existing_rows

    # Same 2,004 entries + identical duplicate of seed_entry across chunks succeeds idempotently.
    identical_batch =
      JSON.encode!(%{batch_version: 1, entries: prefix_entries ++ [seed_entry, seed_entry]})

    assert :ok = PriceCatalog.project(Repo, identical_batch)
    assert PriceCatalog.current?(Repo, identical_batch)
    assert length(catalog_rows()) == 2_005
  end

  test "conflicting duplicate IDs within the same batch roll back every row" do
    first = %{
      "resource_kind" => "image",
      "provider" => "catalog-fixture",
      "sku" => "projection",
      "component" => "generation",
      "meter_unit" => "image",
      "effective_at" => "2026-12-29T00:00:00Z",
      "usd_micros_per_unit" => "1.25"
    }

    conflicting_dup = %{first | "usd_micros_per_unit" => "2.50"}

    other = %{
      first
      | "resource_kind" => "video",
        "meter_unit" => "second"
    }

    batch_json = JSON.encode!(%{batch_version: 1, entries: [other, first, conflicting_dup]})
    assert {:error, :price_catalog_conflict} = PriceCatalog.project(Repo, batch_json)
    assert catalog_rows() == []
  end

  test "handles mixed nil and non-nil expires_at rows and empty entry batches" do
    empty_batch = JSON.encode!(%{batch_version: 1, entries: []})
    key = {Repo, [{"catalog-fixture", "empty"}]}
    Cache.put(key, :cached, 60_000)
    assert :ok = PriceCatalog.project(Repo, empty_batch)
    assert Cache.get(key) == :miss
    assert PriceCatalog.current?(Repo, empty_batch)

    no_expiry = %{
      "resource_kind" => "image",
      "provider" => "catalog-fixture",
      "sku" => "projection",
      "component" => "generation",
      "meter_unit" => "image",
      "effective_at" => "2026-12-29T00:00:00Z",
      "expires_at" => nil,
      "usd_micros_per_unit" => "1.25"
    }

    with_expiry = %{
      "resource_kind" => "video",
      "provider" => "catalog-fixture",
      "sku" => "projection",
      "component" => "generation",
      "meter_unit" => "second",
      "effective_at" => "2026-12-29T00:00:00Z",
      "expires_at" => "2027-01-01T00:00:00Z",
      "usd_micros_per_unit" => "2.00"
    }

    mixed = JSON.encode!(%{batch_version: 1, entries: [no_expiry, with_expiry]})
    assert :ok = PriceCatalog.project(Repo, mixed)
    assert PriceCatalog.current?(Repo, mixed)

    # Changing only expires_at on an existing ID must trigger conflict rollback.
    changed_expiry =
      JSON.encode!(%{
        batch_version: 1,
        entries: [%{no_expiry | "expires_at" => "2027-06-01T00:00:00Z"}]
      })

    assert {:error, :price_catalog_conflict} = PriceCatalog.project(Repo, changed_expiry)
    refute PriceCatalog.current?(Repo, changed_expiry)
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

  defp count_data_queries(fun) do
    caller = self()
    counter = :atomics.new(1, [])
    handler_id = {__MODULE__, :query_counter, SystemsRuntime.Proc.unique_integer([:positive])}
    tx_commands = [:begin, :commit, :rollback, :savepoint, :release]

    :ok =
      :telemetry.attach(
        handler_id,
        [:billing_core, :repo, :query],
        &__MODULE__.handle_query_telemetry/4,
        {caller, counter, tx_commands}
      )

    try do
      result = fun.()
      {result, :atomics.get(counter, 1)}
    after
      :telemetry.detach(handler_id)
    end
  end

  @doc false
  def handle_query_telemetry(_event, _measurements, metadata, {pid, ref, ignored}) do
    if self() == pid and metadata[:repo] == Repo do
      data_query? =
        case metadata[:result] do
          {:ok, %Postgrex.Result{command: cmd}} -> cmd not in ignored
          {:error, _} -> true
          _ -> false
        end

      if data_query?, do: :atomics.add(ref, 1, 1)
    end
  end
end
