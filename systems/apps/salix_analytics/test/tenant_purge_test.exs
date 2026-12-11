defmodule SalixAnalytics.TenantPurgeTest do
  use SystemsClock.Case, async: false

  alias SalixAnalytics.{Migrations, TenantPurge}
  alias SalixStore.{Repo, TenantPurgeQueue}

  defmodule FakeClickHouse do
    use Agent
    import Plug.Conn

    def start_link(_opts) do
      Agent.start_link(
        fn ->
          %{
            queries: [],
            tables: [],
            pending_mutations: 0,
            failed_mutations: [],
            fail_on_table: nil
          }
        end,
        name: __MODULE__
      )
    end

    def configure(attrs) do
      Agent.update(__MODULE__, &Map.merge(&1, Map.new(attrs)))
    end

    def queries do
      Agent.get(__MODULE__, &Enum.reverse(&1.queries))
    end

    def clear_queries do
      Agent.update(__MODULE__, &%{&1 | queries: []})
    end

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = read_body(conn)
      sql = String.trim(body)
      state = Agent.get_and_update(__MODULE__, fn s -> {s, %{s | queries: [sql | s.queries]}} end)

      cond do
        String.contains?(sql, "FROM system.mutations") and
            String.contains?(sql, "count() AS pending") ->
          row = %{
            "pending" => state.pending_mutations,
            "failed" => length(state.failed_mutations)
          }

          send_resp(conn, 200, Jason.encode!(row) <> "\n")

        String.contains?(sql, "FROM system.mutations") and
            String.contains?(sql, "latest_fail_reason !=") ->
          lines = Enum.map_join(state.failed_mutations, "\n", &Jason.encode!/1)
          send_resp(conn, 200, if(lines == "", do: "", else: lines <> "\n"))

        String.contains?(sql, "FROM system.tables") ->
          lines =
            Enum.map_join(state.tables, "\n", fn {db, name} ->
              Jason.encode!(%{"database" => db, "name" => name})
            end)

          send_resp(conn, 200, if(lines == "", do: "", else: lines <> "\n"))

        String.starts_with?(sql, "ALTER TABLE ") ->
          if is_binary(state.fail_on_table) and String.contains?(sql, state.fail_on_table) do
            send_resp(conn, 503, "Code: 202. DB::Exception: Too many simultaneous mutations")
          else
            send_resp(conn, 200, "")
          end

        true ->
          send_resp(conn, 200, "")
      end
    end
  end

  setup do
    start_supervised!(FakeClickHouse)

    bandit =
      start_supervised!(
        {Bandit,
         plug: FakeClickHouse,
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
      table: "test_ch.events"
    )

    Repo.query!(
      "WITH _a AS (DELETE FROM salix_llm_usage_hours) DELETE FROM salix_tenant_purge_queue"
    )

    on_exit(fn ->
      Repo.query!(
        "WITH _a AS (DELETE FROM salix_llm_usage_hours) DELETE FROM salix_tenant_purge_queue"
      )

      if prev,
        do: SystemsRuntime.put_env(:salix_analytics, :clickhouse, prev),
        else: SystemsRuntime.delete_env(:salix_analytics, :clickhouse)
    end)

    {:ok, port: port}
  end

  test "every ClickHouse migration table is explicitly classified as retained billing or purgeable" do
    migration_tables =
      Migrations.migrations()
      |> Enum.flat_map(fn %{path: path} ->
        path
        |> File.read!()
        |> String.split("\n")
        |> Enum.reject(&(String.trim_leading(&1) |> String.starts_with?("--")))
        |> Enum.join("\n")
        |> then(&Regex.scan(~r/CREATE TABLE IF NOT EXISTS\s+([^\s(]+)/, &1))
        |> Enum.map(fn [_, raw] ->
          raw
          |> String.replace("{{database}}.", "")
          |> String.replace("{{table}}", "events")
        end)
      end)
      |> Enum.uniq()
      |> Enum.sort()

    retained = TenantPurge.retained_billing_tables()
    tenant = TenantPurge.tenant_tables()
    agent = Enum.map(TenantPurge.agent_tables(), &elem(&1, 0)) ++ ["events"]

    # Zero overlap between retained billing tables and purge targets.
    assert MapSet.disjoint?(MapSet.new(retained), MapSet.new(tenant ++ agent))

    classified = (retained ++ tenant ++ agent) |> Enum.uniq() |> Enum.sort()
    assert classified == migration_tables
  end

  test "returns {:ok, :disabled} without touching queue when ClickHouse is unconfigured" do
    now = SystemsClock.utc_now()
    :ok = TenantPurgeQueue.enqueue("ten_ch_disabled", ["agt_1"], now: now)
    SystemsRuntime.delete_env(:salix_analytics, :clickhouse)

    assert {:ok, :disabled} = TenantPurge.run_batch(now: now)
    entry = TenantPurgeQueue.get("ten_ch_disabled")
    assert entry.status == "pending"
    assert entry.pass == 1
  end

  test "executes full two-pass ClickHouse purge lifecycle, skips billing tables and pass=0 rows, polls mutations, and cleans late PG usage hours" do
    t0 = ~U[2026-12-08 00:00:00.000000Z]

    all_tables =
      Enum.map(
        TenantPurge.retained_billing_tables() ++
          TenantPurge.tenant_tables() ++
          Enum.map(TenantPurge.agent_tables(), &elem(&1, 0)) ++ ["events"],
        &{"test_ch", &1}
      )

    FakeClickHouse.configure(tables: all_tables, pending_mutations: 0, failed_mutations: [])

    # Seed one in-progress Salix erasure row (pass=0, must be ignored) and two ready rows.
    :ok = TenantPurgeQueue.mark_phase1_completed("ten_in_progress", now: t0)
    :ok = TenantPurgeQueue.enqueue("ten_in_progress", ["agt_wip"], ready: false, now: t0)
    :ok = TenantPurgeQueue.enqueue("ten_purge_1", ["agt_1", "agt_2"], ready: true, now: t0)
    :ok = TenantPurgeQueue.enqueue("ten_purge_2", ["agt_3"], ready: true, now: t0)

    seed_llm_usage_hour!("ten_purge_1", t0)
    seed_llm_usage_hour!("ten_purge_2", t0)
    seed_llm_usage_hour!("ten_live_keep", t0)

    # Tick 1: submits Pass 1 mutations for ten_purge_1 and ten_purge_2 (never ten_in_progress, never billing tables).
    assert {:ok,
            %{
              status: :submitted,
              submitted_tenants: 2,
              submitted_agents: 3,
              submitted_mutations: 26
            }} = TenantPurge.run_batch(now: t0)

    alters =
      FakeClickHouse.queries()
      |> Enum.filter(&String.starts_with?(&1, "ALTER TABLE "))

    assert length(alters) == 26

    for billing_table <- TenantPurge.retained_billing_tables() do
      refute Enum.any?(alters, &String.contains?(&1, "test_ch.#{billing_table} "))
    end

    refute Enum.any?(alters, &String.contains?(&1, "ten_in_progress"))

    assert Enum.any?(
             alters,
             &(&1 ==
                 "ALTER TABLE test_ch.llm_call_events_v2 DELETE WHERE tenant_id IN ('ten_purge_1','ten_purge_2') SETTINGS mutations_sync = 0")
           )

    assert Enum.any?(
             alters,
             &(&1 ==
                 "ALTER TABLE test_ch.agent_session_history DELETE WHERE agent_id IN ('agt_1','agt_2','agt_3') SETTINGS mutations_sync = 0")
           )

    assert Enum.any?(
             alters,
             &(&1 ==
                 "ALTER TABLE test_ch.events DELETE WHERE agent IN ('agt_1','agt_2','agt_3') SETTINGS mutations_sync = 0")
           )

    assert TenantPurgeQueue.get("ten_in_progress").pass == 0
    assert TenantPurgeQueue.get("ten_in_progress").status == "pending"
    assert TenantPurgeQueue.get("ten_purge_1").status == "running"
    assert TenantPurgeQueue.get("ten_purge_2").status == "running"

    # Tick 2: mutations still in flight -> no overlap, no advancement.
    FakeClickHouse.clear_queries()
    FakeClickHouse.configure(pending_mutations: 4, failed_mutations: [])

    assert {:ok, %{status: :mutations_in_flight, pending: 4}} =
             TenantPurge.run_batch(now: DateTime.add(t0, 60, :second))

    assert TenantPurgeQueue.get("ten_purge_1").status == "running"
    refute Enum.any?(FakeClickHouse.queries(), &String.starts_with?(&1, "ALTER TABLE "))

    # Tick 3: failed ClickHouse mutation blocks advancement and returns error.
    FakeClickHouse.configure(
      pending_mutations: 1,
      failed_mutations: [
        %{
          "database" => "test_ch",
          "table" => "llm_call_events_v2",
          "mutation_id" => "mutation_42",
          "latest_fail_reason" => "disk full"
        }
      ]
    )

    assert {:error, {:clickhouse_mutation_failed, [%{"mutation_id" => "mutation_42"}]}} =
             TenantPurge.run_batch(now: DateTime.add(t0, 120, :second))

    stuck = TenantPurgeQueue.get("ten_purge_1")
    assert stuck.status == "running"
    assert stuck.last_error =~ "mutation_42"
    assert stuck.last_error =~ "disk full"

    # Tick 4: mutations drained -> deletes late PG salix_llm_usage_hours and moves pass 1 -> pass 2 (+15m).
    t1 = DateTime.add(t0, 180, :second)
    FakeClickHouse.configure(pending_mutations: 0, failed_mutations: [])

    assert {:ok,
            %{
              status: :idle,
              advanced: %{to_second_pass: 2, completed: 0, late_llm_hours_deleted: 2}
            }} = TenantPurge.run_batch(now: t1)

    assert count_llm_usage_hours("ten_purge_1") == 0
    assert count_llm_usage_hours("ten_purge_2") == 0
    assert count_llm_usage_hours("ten_live_keep") == 1

    p1 = TenantPurgeQueue.get("ten_purge_1")
    assert p1.pass == 2
    assert p1.status == "pending"
    assert p1.next_attempt_at == DateTime.add(t1, 900, :second)

    # Tick 5: before 15m delay expires -> idle, does not run Pass 2 early.
    FakeClickHouse.clear_queries()

    assert {:ok, %{status: :idle, submitted_tenants: 0}} =
             TenantPurge.run_batch(now: DateTime.add(t1, 300, :second))

    # Tick 6: after 15m delay -> submits Pass 2. Seed a late PG hour and simulate
    # a late agent_id arriving on ten_purge_1 while Pass 2 is running.
    t2 = DateTime.add(t1, 901, :second)
    seed_llm_usage_hour!("ten_purge_1", t2)
    FakeClickHouse.clear_queries()

    assert {:ok, %{status: :submitted, submitted_tenants: 2, submitted_mutations: 26}} =
             TenantPurge.run_batch(now: t2)

    assert TenantPurgeQueue.get("ten_purge_1").status == "running"
    assert TenantPurgeQueue.get("ten_purge_2").status == "running"

    # Late agent discovered during running Pass 2 drops pass back to 1 so it gets purged too.
    :ok = TenantPurgeQueue.enqueue("ten_purge_1", ["agt_late"], ready: true, now: t2)
    assert TenantPurgeQueue.get("ten_purge_1").pass == 1
    assert TenantPurgeQueue.get("ten_purge_1").status == "running"
    assert "agt_late" in TenantPurgeQueue.get("ten_purge_1").agent_ids

    # Tick 7: Pass 2 drains -> ten_purge_2 completes; ten_purge_1 schedules one more pass for agt_late.
    t3 = DateTime.add(t2, 60, :second)

    assert {:ok,
            %{
              status: :idle,
              advanced: %{to_second_pass: 1, completed: 1, late_llm_hours_deleted: 1}
            }} = TenantPurge.run_batch(now: t3)

    assert count_llm_usage_hours("ten_purge_1") == 0
    assert TenantPurgeQueue.get("ten_purge_2").status == "completed"
    assert %DateTime{} = TenantPurgeQueue.get("ten_purge_2").completed_at
    assert TenantPurgeQueue.get("ten_purge_1").status == "pending"
    assert TenantPurgeQueue.get("ten_purge_1").pass == 2

    # Tick 8 & 9: ten_purge_1 purges agt_late and completes.
    t4 = DateTime.add(t3, 901, :second)
    FakeClickHouse.clear_queries()
    assert {:ok, %{status: :submitted, submitted_tenants: 1}} = TenantPurge.run_batch(now: t4)

    assert Enum.any?(
             FakeClickHouse.queries(),
             &String.contains?(&1, "'agt_late'")
           )

    t5 = DateTime.add(t4, 60, :second)

    assert {:ok, %{status: :idle, advanced: %{completed: 1}}} =
             TenantPurge.run_batch(now: t5)

    assert TenantPurgeQueue.get("ten_purge_1").status == "completed"

    # Late compensation erasure after completion: ready: false captures new agent_id
    # at pass=0 (pending), and ready: true promotes it to pass=1 for ClickHouse purge.
    t6 = DateTime.add(t5, 600, :second)
    :ok = TenantPurgeQueue.enqueue("ten_purge_1", ["agt_very_late"], ready: false, now: t6)
    rearming = TenantPurgeQueue.get("ten_purge_1")
    assert rearming.status == "pending"
    assert rearming.pass == 0
    assert is_nil(rearming.completed_at)
    assert "agt_very_late" in rearming.agent_ids

    :ok = TenantPurgeQueue.enqueue("ten_purge_1", [], ready: true, now: t6)
    rearmed = TenantPurgeQueue.get("ten_purge_1")
    assert rearmed.status == "pending"
    assert rearmed.pass == 1
    assert "agt_very_late" in rearmed.agent_ids
  end

  test "skips unmigrated tables, handles zero target tables gracefully, and backs off / fails on HTTP errors" do
    t0 = ~U[2026-12-08 01:00:00.000000Z]
    :ok = TenantPurgeQueue.enqueue("ten_partial", ["agt_p1"], ready: true, now: t0)
    seed_llm_usage_hour!("ten_partial", t0)

    # Only two target tables exist in ClickHouse.
    FakeClickHouse.configure(
      tables: [{"test_ch", "llm_call_events_v2"}, {"test_ch", "agent_session_history"}],
      pending_mutations: 0,
      failed_mutations: [],
      fail_on_table: "agent_session_history"
    )

    # First attempt fails on agent_session_history -> increments attempts, backs off, stays pending.
    assert {:error, {:clickhouse_delete_failed, "test_ch.agent_session_history", {:http, 503, _}}} =
             TenantPurge.run_batch(now: t0, max_attempts: 2)

    entry = TenantPurgeQueue.get("ten_partial")
    assert entry.status == "pending"
    assert entry.attempts == 1
    assert entry.last_error =~ "agent_session_history"
    assert DateTime.compare(entry.next_attempt_at, t0) == :gt

    # Second failure at max_attempts=2 transitions row to failed.
    t1 = DateTime.add(entry.next_attempt_at, 1, :second)

    assert {:error, {:clickhouse_delete_failed, "test_ch.agent_session_history", _}} =
             TenantPurge.run_batch(now: t1, max_attempts: 2)

    failed = TenantPurgeQueue.get("ten_partial")
    assert failed.status == "failed"
    assert failed.attempts == 2

    # When zero target tables exist in ClickHouse, ready rows still clean PG and advance cleanly.
    :ok = TenantPurgeQueue.enqueue("ten_no_tables", [], ready: true, now: t1)
    seed_llm_usage_hour!("ten_no_tables", t1)
    FakeClickHouse.configure(tables: [], fail_on_table: nil)

    assert {:ok,
            %{
              status: :no_target_tables,
              advanced: %{to_second_pass: 1, completed: 0, late_llm_hours_deleted: 1}
            }} = TenantPurge.run_batch(now: t1)

    assert count_llm_usage_hours("ten_no_tables") == 0
    assert TenantPurgeQueue.get("ten_no_tables").pass == 2
  end

  defp seed_llm_usage_hour!(tenant_id, %DateTime{} = now) do
    day = DateTime.to_date(now)
    hour = %NaiveDateTime{DateTime.to_naive(now) | minute: 0, second: 0, microsecond: {0, 0}}

    Repo.query!(
      """
      INSERT INTO salix_llm_usage_hours
        (day, key, tenant_id, group_id, hour, calls, unpriced_calls, input, output, cache_read, cache_write, cost)
      VALUES ($1, $2, $3, $4, $5, 1, 0, 10, 5, 0, 0, 0.01)
      ON CONFLICT (day, key) DO NOTHING
      """,
      [
        day,
        "k_#{tenant_id}_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        tenant_id,
        "grp_#{tenant_id}",
        hour
      ]
    )
  end

  defp count_llm_usage_hours(tenant_id) do
    [[count]] =
      Repo.query!(
        "SELECT count(*) FROM salix_llm_usage_hours WHERE tenant_id = $1",
        [tenant_id]
      ).rows

    count
  end
end
