defmodule SalixAnalytics.MigrationsTest do
  use SystemsClock.Case, async: false

  alias SalixAnalytics.Migrations

  setup do
    start_supervised!(SalixAnalytics.MockClickHouse)

    bandit =
      start_supervised!(
        {Bandit,
         plug: SalixAnalytics.MockClickHouse,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]},
        id: {__MODULE__, :bandit}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

    prev = SystemsRuntime.get_env(:salix_analytics, :clickhouse)

    SystemsRuntime.put_env(:salix_analytics, :clickhouse,
      base_url: "http://127.0.0.1:#{port}/",
      table: "test.analytics_events"
    )

    on_exit(fn ->
      if prev,
        do: SystemsRuntime.put_env(:salix_analytics, :clickhouse, prev),
        else: SystemsRuntime.delete_env(:salix_analytics, :clickhouse)
    end)

    :ok
  end

  test "runs pending ClickHouse migrations once and records their versions" do
    expected_versions = Enum.map(Migrations.migrations(), & &1.version)

    assert {:ok, ^expected_versions} = Migrations.migrate()
    first_query_count = SalixAnalytics.MockClickHouse.queries() |> length()

    assert {:ok, []} = Migrations.migrate()

    second_queries =
      SalixAnalytics.MockClickHouse.queries()
      |> Enum.take(length(SalixAnalytics.MockClickHouse.queries()) - first_query_count)

    assert SalixAnalytics.MockClickHouse.migration_versions() |> Enum.sort() == expected_versions

    queries = SalixAnalytics.MockClickHouse.queries() |> Enum.reverse()
    assert Enum.any?(queries, &String.contains?(&1, "CREATE DATABASE IF NOT EXISTS test"))

    assert Enum.any?(
             queries,
             &String.contains?(&1, "CREATE TABLE IF NOT EXISTS test.analytics_events")
           )

    assert Enum.any?(
             queries,
             &String.contains?(&1, "CREATE TABLE IF NOT EXISTS test.llm_call_events")
           )

    assert Enum.any?(
             queries,
             &String.contains?(&1, "CREATE TABLE IF NOT EXISTS test.tool_call_events")
           )

    assert Enum.any?(
             queries,
             &String.contains?(&1, "CREATE TABLE IF NOT EXISTS test.agent_run_events")
           )

    assert Enum.any?(
             queries,
             &String.contains?(
               &1,
               "ALTER TABLE test.llm_call_events\n  ADD COLUMN IF NOT EXISTS app_revision"
             )
           )

    assert Enum.any?(
             queries,
             &String.contains?(
               &1,
               "ALTER TABLE test.llm_call_events\n  ADD COLUMN IF NOT EXISTS first_token_ms"
             )
           )

    assert Enum.any?(
             queries,
             &String.contains?(
               &1,
               "ALTER TABLE test.llm_call_events\n  ADD COLUMN IF NOT EXISTS attempts"
             )
           )

    assert Enum.any?(
             queries,
             &String.contains?(
               &1,
               "ALTER TABLE test.llm_call_events\n  ADD COLUMN IF NOT EXISTS response_kind"
             )
           )

    assert Enum.any?(
             queries,
             &(String.contains?(&1, "guidance_reason Nullable(String)") and
                 String.contains?(&1, "app_revision Nullable(String)") and
                 String.contains?(&1, "tool_call_events"))
           )

    assert Enum.any?(
             queries,
             &(String.contains?(&1, "task_origin Nullable(String)") and
                 String.contains?(&1, "platform Nullable(String)") and
                 String.contains?(&1, "source_schedule_id Nullable(String)") and
                 String.contains?(&1, "agent_run_events"))
           )

    assert Enum.any?(
             queries,
             &String.contains?(&1, "CREATE TABLE IF NOT EXISTS test.billing_source_events")
           )

    assert Enum.any?(
             queries,
             &String.contains?(
               &1,
               "ALTER TABLE test.fee_control_checks\n  ADD COLUMN IF NOT EXISTS action"
             )
           )

    assert Enum.any?(
             queries,
             &String.contains?(
               &1,
               "ALTER TABLE test.fee_control_checks\n  ADD COLUMN IF NOT EXISTS entitlement_mode"
             )
           )

    assert Enum.any?(
             queries,
             &String.contains?(
               &1,
               "ALTER TABLE test.billing_charge_events\n  ADD COLUMN IF NOT EXISTS entitlement_mode"
             )
           )

    refute Enum.any?(second_queries, &String.contains?(&1, "ALTER TABLE"))

    assert Enum.any?(queries, &String.contains?(&1, "analytics_schema_migrations"))

    v2_layout_queries =
      Enum.filter(queries, fn query ->
        String.contains?(query, "_events_v2") and String.contains?(query, "system.tables")
      end)

    assert length(v2_layout_queries) == 3

    for query <- v2_layout_queries do
      assert query =~ "engine IN ('ReplacingMergeTree', 'SharedReplacingMergeTree')"
      refute query =~ "engine = 'ReplacingMergeTree'"
    end
  end

  test "migrates and becomes ready when ClickHouse Cloud reports SharedReplacingMergeTree" do
    SalixAnalytics.MockClickHouse.report_engine_as("SharedReplacingMergeTree")

    assert {:ok, versions} = Migrations.migrate()
    assert versions != []
    assert :ok = SalixAnalytics.Sink.ClickHouseTyped.readiness()

    engine_queries =
      SalixAnalytics.MockClickHouse.queries()
      |> Enum.filter(&(String.contains?(&1, "system.tables") and String.contains?(&1, "engine")))

    assert length(engine_queries) >= 6

    assert Enum.all?(
             engine_queries,
             &String.contains?(
               &1,
               "engine IN ('ReplacingMergeTree', 'SharedReplacingMergeTree')"
             )
           )
  end

  test "skips cleanly when ClickHouse is not configured" do
    SystemsRuntime.delete_env(:salix_analytics, :clickhouse)

    assert {:ok, []} = Migrations.migrate()
  end

  @tag :tmp_dir
  test "refuses to run when two migration files share a version", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "20260101000001_first.sql"), "SELECT 1;\n")
    File.write!(Path.join(tmp_dir, "20260101000001_second.sql"), "SELECT 2;\n")
    File.write!(Path.join(tmp_dir, "20260101000002_ok.sql"), "SELECT 3;\n")

    assert {:error,
            {:duplicate_migration_versions,
             [{20_260_101_000_001, ["20260101000001_first.sql", "20260101000001_second.sql"]}]}} =
             Migrations.migrate(migration_dir: tmp_dir)

    refute Enum.any?(SalixAnalytics.MockClickHouse.queries(), &String.contains?(&1, "SELECT 1"))
  end

  @tag :tmp_dir
  test "rejects a Slack backfill with a missing SQL fragment", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "20261231000001_backfill.sql"), "SELECT 1;")

    assert_raise ArgumentError, ~r/Slack backfill SQL must contain exactly one occurrence/, fn ->
      Migrations.migrate(migration_dir: tmp_dir)
    end

    assert SalixAnalytics.MockClickHouse.migration_versions() == []
  end

  @tag :tmp_dir
  test "rejects a Slack backfill with a duplicate SQL fragment", %{tmp_dir: tmp_dir} do
    migration = Enum.find(Migrations.migrations(), &(&1.version == 20_261_231_000_001))
    sql = File.read!(migration.path)

    fragment =
      ~S|trimBoth(if(JSONType(f, 'id') = 'String', JSONExtractString(f, 'id'), ''), ' \t\n\r')|

    File.write!(Path.join(tmp_dir, migration.name), sql <> "\n-- " <> fragment <> "\n")

    assert_raise ArgumentError, ~r/exactly one occurrence.*trimBoth/, fn ->
      Migrations.migrate(migration_dir: tmp_dir)
    end

    assert SalixAnalytics.MockClickHouse.migration_versions() == []
  end

  test "bundled migrations have unique versions" do
    versions = Enum.map(Migrations.migrations(), & &1.version)

    assert versions == Enum.uniq(versions)
  end

  @tag :tmp_dir
  test "migration statements use a 300_000ms receive_timeout while ledger queries keep 30_000ms",
       %{tmp_dir: tmp_dir} do
    File.write!(
      Path.join(tmp_dir, "20261231000099_timeout_check.sql"),
      "SELECT 42;\n"
    )

    recorded = start_supervised!({Agent, fn -> [] end})

    adapter = fn req ->
      query =
        case Keyword.get(req.options[:params] || [], :query) do
          nil -> to_string(req.body)
          value -> value
        end

      Agent.update(recorded, &[{query, req.options[:receive_timeout]} | &1])
      {req, %Req.Response{status: 200, body: ""}}
    end

    assert {:ok, [20_261_231_000_099]} =
             Migrations.migrate(
               migration_dir: tmp_dir,
               req_options: [adapter: adapter]
             )

    entries = Agent.get(recorded, & &1)

    assert Enum.any?(entries, fn {q, t} -> q == "SELECT 42" and t == 300_000 end)

    assert Enum.any?(entries, fn {q, t} ->
             String.contains?(q, "analytics_schema_migrations") and t == 30_000
           end)
  end

  test "accepts the legacy #9877 checksum for 20261231000002 while rejecting unknown checksums" do
    version = 20_261_231_000_002
    name = "20261231000002_scrub_attachment_control_values.sql"
    legacy_checksum = "e6850496b5176b5edfc3195d9ae4fa86b6db2e85c1b2262fde36922832d4170a"
    current_checksum = "3eefbd16ad6632c9943afcf28be4004fafe47fc7af53751859fcddad2c26c45d"

    assert {:ok, _} = Migrations.migrate()

    SalixAnalytics.MockClickHouse.put_migration_checksum(version, name, legacy_checksum)

    assert {:ok, %{manifest: manifest, pending: []}} = Migrations.plan()
    assert manifest[version] == current_checksum
    assert {:ok, []} = Migrations.migrate()
    assert {:ok, []} = Migrations.migrate_versions([])

    SalixAnalytics.MockClickHouse.put_migration_checksum(
      version,
      name,
      String.duplicate("0", 64)
    )

    assert {:error, {:checksum_mismatch, ^version, ^name}} = Migrations.plan()
    assert {:error, {:checksum_mismatch, ^version, ^name}} = Migrations.migrate()
    assert {:error, {:checksum_mismatch, ^version, ^name}} = Migrations.migrate_versions([])
  end
end
