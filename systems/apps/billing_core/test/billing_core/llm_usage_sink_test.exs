defmodule BillingCore.Metering.LLMUsageSinkTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BillingCore", "Elixir.SalixAnalytics.TypedSinkWorker"]

  alias BillingCore.{LLMMetering, Repo}
  alias BillingCore.Metering.LLMUsageSink
  alias SalixAnalytics.TypedSinkWorker
  @worker BillingCore.Metering.LLMUsageWorker

  defmodule ControlledSink do
    def insert(rows) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.whereis(:llm_usage_test_owner),
        {:raw_write, SystemsRuntime.Proc.self(), rows}
      )

      SystemsRuntime.Proc.receive do
        :accept -> {:ok, length(rows)}
        :reject -> {:error, :clickhouse_down}
      end
    end
  end

  # Hands the queued entries to the test instead of delivering them.
  defmodule CaptureSink do
    def insert(entries) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.whereis(:llm_usage_test_owner),
        {:queued, entries}
      )

      {:ok, length(entries)}
    end
  end

  defmodule FailingClickHouseSink do
    def insert(_rows), do: {:error, :clickhouse_down}
  end

  defmodule RaisingClickHouseSink do
    def insert(_rows), do: raise("clickhouse down")
  end

  defmodule BlockingAnalyticsSink do
    def insert(rows) do
      if Enum.any?(rows, &(&1["source_key"] == "seed:block")) do
        SystemsRuntime.Proc.send(
          SystemsRuntime.Proc.whereis(:llm_usage_test_owner),
          {:analytics_blocked, SystemsRuntime.Proc.self(), rows}
        )

        SystemsRuntime.Proc.receive do
          :release -> {:ok, length(rows)}
        end
      else
        {:ok, length(rows)}
      end
    end
  end

  defmodule IsolationRepo do
    def transaction(fun) do
      try do
        {:ok, fun.()}
      catch
        {:rollback, reason} -> {:error, reason}
      end
    end

    def rollback(reason), do: throw({:rollback, reason})
  end

  defmodule IsolationSQL do
    def query!(_repo, query, params, _opts \\ []) do
      state_pid = SystemsRuntime.Proc.whereis(:isolation_sql_state)

      cond do
        query =~ "SELECT surface" and query =~ "FROM billing_accounts" ->
          %{rows: [], num_rows: 0}

        query =~ "INSERT INTO billing_accounts" ->
          %{rows: [[List.first(params)]], num_rows: 1}

        query =~ "FROM billing_accounts" ->
          account_id = List.first(params)
          mode = Agent.get(state_pid, &Map.get(&1.modes, account_id, :ok))

          case mode do
            :ok ->
              %{rows: [["active"]], num_rows: 1}

            :raise_argument_error ->
              raise ArgumentError, "corrupt billing account #{account_id}"

            :transient_always ->
              Agent.update(state_pid, fn s -> %{s | attempts: s.attempts ++ [account_id]} end)
              IsolationRepo.rollback(:db_timeout)

            {:transient_once, _} ->
              should_fail? =
                Agent.get_and_update(state_pid, fn s ->
                  attempts = s.attempts ++ [account_id]

                  case Map.get(s.modes, account_id) do
                    {:transient_once, true} ->
                      {true, %{s | attempts: attempts, modes: Map.put(s.modes, account_id, :ok)}}

                    _ ->
                      {false, %{s | attempts: attempts}}
                  end
                end)

              if should_fail?,
                do: IsolationRepo.rollback(:db_timeout),
                else: %{rows: [["active"]], num_rows: 1}
          end

        query =~ "FROM credit_ledger" and query =~ "SELECT" ->
          %{rows: [], num_rows: 0}

        query =~ "FROM pending_meter_charges" and query =~ "SELECT" ->
          %{rows: [], num_rows: 0}

        query =~ "FROM meter_pricing_catalog" ->
          %{rows: [["v1", 2, "token", nil]], num_rows: 1}

        query =~ "jsonb_agg(policy_snapshot)" ->
          %{rows: [[1_000, []]], num_rows: 1}

        query =~ "FROM credit_balances" ->
          %{rows: [[1_000]], num_rows: 1}

        query =~ "FROM credit_grants" ->
          account_id = List.first(params)
          %{rows: [["grant_#{account_id}", 1_000]], num_rows: 1}

        query =~ "FROM meter_rounding_remainders" ->
          %{rows: [[0]], num_rows: 1}

        query =~ "INSERT INTO credit_ledger" ->
          account_id = Enum.at(params, 1)
          source_key = Enum.at(params, 2)

          Agent.update(state_pid, fn s ->
            %{s | charged: s.charged ++ [{account_id, source_key}]}
          end)

          %{rows: [], num_rows: 1}

        true ->
          %{rows: [], num_rows: 0}
      end
    end
  end

  defmodule RetryToggleSQL do
    def query!(repo, query, params, opts \\ []) do
      state_pid = SystemsRuntime.Proc.whereis(:retry_toggle_sql_state)

      if query =~ "FROM billing_accounts" and is_list(params) do
        account_id = List.first(params)

        if Agent.get(state_pid, &Map.get(&1, account_id, :ok)) == :retry do
          repo.rollback(:db_timeout)
        end
      end

      Ecto.Adapters.SQL.query!(repo, query, params, opts)
    end
  end

  setup do
    Process.register(SystemsRuntime.Proc.self(), :llm_usage_test_owner)
    previous = SystemsRuntime.get_env(:billing_core, :llm_typed_sink)
    SystemsRuntime.put_env(:billing_core, :llm_typed_sink, ControlledSink)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: @worker,
         sink: BillingCore.Metering.LLMUsageSink,
         sink_name: "llm_usage",
         retry_on_error: true,
         max_buffer: 2,
         flush_ms: 10}
      )

    on_exit(fn ->
      if pid = SystemsRuntime.Proc.whereis(@worker), do: SystemsRuntime.Proc.exit(pid, :kill)

      if previous,
        do: SystemsRuntime.put_env(:billing_core, :llm_typed_sink, previous),
        else: SystemsRuntime.delete_env(:billing_core, :llm_typed_sink)
    end)

    %{worker: worker}
  end

  test "session hook returns while ClickHouse is blocked and does not block subsequent rows on ClickHouse error",
       %{worker: worker} do
    assert :ok = LLMMetering.after_llm_call(fact("first"))
    settle_receive({:raw_write, ^worker, [_first]})
    task = SystemsRuntime.Task.async(fn -> LLMMetering.after_llm_call(fact("second")) end)
    assert settled_await(task) == :ok
    assert {:error, :queue_full} = LLMMetering.after_llm_call(fact("overflow"))
    # ClickHouse failure is best-effort and must not head-of-line block or retry the entry.
    SystemsRuntime.Proc.send(worker, :reject)
    settle_receive({:raw_write, ^worker, [%{"source_key" => "second"}]})
    SystemsRuntime.Proc.send(worker, :accept)
    :sys.get_state(worker, :infinity)
  end

  test "graceful shutdown drains accepted LLM usage and stores no credentials", %{worker: worker} do
    assert :ok =
             LLMMetering.after_llm_call(
               Map.merge(fact("shutdown"), %{api_key: "private-key", prompt: "private-prompt"})
             )

    settle_receive({:raw_write, ^worker, [_]})
    entries = :ets.tab2list(@worker) |> Enum.filter(&(tuple_size(&1) == 3))
    refute inspect(entries) =~ "private-key"
    refute inspect(entries) =~ "private-prompt"
    stopper = SystemsRuntime.Task.async(fn -> GenServer.stop(worker, :normal, 2_000) end)
    SystemsRuntime.Proc.send(worker, :accept)
    assert :ok = settled_await(stopper)
  end

  test "a one-hour cache write queued by the session hook is charged at its own price" do
    stop_supervised!(@worker)

    account_id = "ba_cache_write"
    source_key = "claude:1h:queued"
    prices = [{"input", 2}, {"cache_write", 3}, {"cache_write_1h", 4}]
    fund_llm_account(account_id, "ws_cache_write", prices)
    SystemsRuntime.put_env(:billing_core, :llm_typed_sink, FailingClickHouseSink)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: @worker,
         sink: LLMUsageSink,
         sink_name: "llm_usage",
         max_buffer: 4,
         flush_ms: 60_000}
      )

    # 100 prompt tokens: 60 written to the cache, 50 of them for an hour.
    fact =
      Map.put(llm_fact(account_id, "ws_cache_write", source_key), :usage, %{
        prompt_tokens: 100,
        cache_write_input_tokens: 60,
        cache_write_1h_input_tokens: 50
      })

    assert :ok = LLMMetering.after_llm_call(fact)
    assert ledger_charges(account_id, source_key) == []
    assert {:ok, 1} = TypedSinkWorker.flush(worker)

    charged_credits = 40 * 2 + 10 * 3 + 50 * 4
    assert ledger_charges(account_id, source_key) == [[charged_credits]]

    assert :ok = LLMMetering.after_llm_call(fact)
    assert {:ok, 1} = TypedSinkWorker.flush(worker)
    assert ledger_charges(account_id, source_key) == [[charged_credits]]
  end

  test "ClickHouse failure or exception does not block Postgres charging in sync or async paths" do
    account_id = "ba_ch_fail"
    owner_id = "ws_ch_fail"
    fund_llm_account(account_id, owner_id, [{"input", 2}])

    for {source_key, sink} <- [
          {"llm:ch-down-sync", FailingClickHouseSink},
          {"llm:ch-raise-sync", RaisingClickHouseSink}
        ] do
      fact = Map.put(llm_fact(account_id, owner_id, source_key), :typed_sink, sink)

      assert {:ok, %{charged_credits: 20}} =
               LLMMetering.deliver(LLMMetering.usage_row(fact), fact)

      assert ledger_charges(account_id, source_key) == [[20]]
    end

    # The production analytics sink is dispatched separately from the charge worker.
    stop_supervised!(@worker)
    SystemsRuntime.put_env(:billing_core, :llm_typed_sink, TypedSinkWorker)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: @worker, sink: CaptureSink, sink_name: "llm_usage", max_buffer: 4, flush_ms: 60_000}
      )

    source_key = "llm:ch-async-decoupled"
    assert :ok = LLMMetering.after_llm_call(llm_fact(account_id, owner_id, source_key))
    assert ledger_charges(account_id, source_key) == []
    assert {:ok, 1} = TypedSinkWorker.flush(worker)
    assert_received {:queued, [%{analytics_dispatched: true} = entry]}
    assert {:ok, 1} = LLMUsageSink.insert([entry])
    assert ledger_charges(account_id, source_key) == [[20]]
  end

  test "poison pill row raising non-retryable exception does not head-of-line block other accounts" do
    state_pid =
      start_supervised!(
        {Agent,
         fn ->
           %{modes: %{"ba_bad" => :raise_argument_error}, charged: [], attempts: []}
         end}
      )

    Process.register(state_pid, :isolation_sql_state)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: :llm_poison_pill_worker,
         sink: BillingCore.Metering.LLMUsageSink,
         sink_name: "llm_usage",
         retry_on_error: true,
         max_retries: 3,
         batch_size: 10,
         flush_ms: 60_000}
      )

    entries = [
      repo_entry("ba_a", "src_a"),
      repo_entry("ba_bad", "src_bad"),
      repo_entry("ba_c", "src_c")
    ]

    assert :ok = TypedSinkWorker.enqueue(entries, server: :llm_poison_pill_worker)
    assert {:ok, 3} = TypedSinkWorker.flush(worker)

    assert Agent.get(state_pid, & &1.charged) == [{"ba_a", "src_a"}, {"ba_c", "src_c"}]
    assert ets_entry_count(:llm_poison_pill_worker) == 0
  end

  test "persistent failing row is isolated, dropped at max_retries, and does not replay or block other accounts" do
    state_pid =
      start_supervised!(
        {Agent,
         fn ->
           %{modes: %{"ba_b" => :transient_always}, charged: [], attempts: []}
         end}
      )

    Process.register(state_pid, :isolation_sql_state)

    owner = SystemsRuntime.Proc.self()
    handler = {__MODULE__, :llm_drop_handler, SystemsRuntime.Proc.make_ref()}

    SystemsRuntime.Telemetry.attach(
      handler,
      [:salix, :reporting, :drop],
      fn _, measurements, metadata, _ ->
        if metadata.sink == "llm_usage" do
          SystemsRuntime.Proc.send(owner, {:llm_dropped, measurements.value})
        end
      end,
      nil
    )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: :llm_max_retries_worker,
         sink: BillingCore.Metering.LLMUsageSink,
         sink_name: "llm_usage",
         retry_on_error: true,
         max_retries: 3,
         batch_size: 10,
         flush_ms: 60_000}
      )

    entries = [
      repo_entry("ba_a", "src_a"),
      repo_entry("ba_b", "src_b"),
      repo_entry("ba_c", "src_c")
    ]

    assert :ok = TypedSinkWorker.enqueue(entries, server: :llm_max_retries_worker)

    # Flush 1: ba_a and ba_c charge once and leave ETS; only ba_b stays.
    assert {:partial, 2, [1]} = TypedSinkWorker.flush(worker)
    assert Agent.get(state_pid, & &1.charged) == [{"ba_a", "src_a"}, {"ba_c", "src_c"}]
    assert ets_entry_count(:llm_max_retries_worker) == 1

    # Flush 2: only ba_b is retried; ba_a and ba_c are not replayed.
    assert {:partial, 0, [0]} = TypedSinkWorker.flush(worker)
    assert Agent.get(state_pid, & &1.charged) == [{"ba_a", "src_a"}, {"ba_c", "src_c"}]
    assert ets_entry_count(:llm_max_retries_worker) == 1

    # Flush 3: ba_b hits max_retries=3 and is dropped; ETS is now empty.
    assert {:partial, 0, [0]} = TypedSinkWorker.flush(worker)
    assert_received {:llm_dropped, 1}
    assert ets_entry_count(:llm_max_retries_worker) == 0
    assert Agent.get(state_pid, & &1.attempts) == ["ba_b", "ba_b", "ba_b"]

    # New account ba_d charges cleanly.
    assert :ok =
             TypedSinkWorker.enqueue([repo_entry("ba_d", "src_d")],
               server: :llm_max_retries_worker
             )

    assert {:ok, 1} = TypedSinkWorker.flush(worker)

    assert Agent.get(state_pid, & &1.charged) == [
             {"ba_a", "src_a"},
             {"ba_c", "src_c"},
             {"ba_d", "src_d"}
           ]
  end

  test "transient DB failure on one row recovers on retry without replaying succeeded peers" do
    state_pid =
      start_supervised!(
        {Agent,
         fn ->
           %{modes: %{"ba_b" => {:transient_once, true}}, charged: [], attempts: []}
         end}
      )

    Process.register(state_pid, :isolation_sql_state)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: :llm_transient_recovery_worker,
         sink: BillingCore.Metering.LLMUsageSink,
         sink_name: "llm_usage",
         retry_on_error: true,
         max_retries: 3,
         batch_size: 10,
         flush_ms: 60_000}
      )

    entries = [
      repo_entry("ba_a", "src_a"),
      repo_entry("ba_b", "src_b"),
      repo_entry("ba_c", "src_c")
    ]

    assert :ok = TypedSinkWorker.enqueue(entries, server: :llm_transient_recovery_worker)

    # Flush 1: ba_a and ba_c succeed; ba_b hits transient error and stays.
    assert {:partial, 2, [1]} = TypedSinkWorker.flush(worker)
    assert Agent.get(state_pid, & &1.charged) == [{"ba_a", "src_a"}, {"ba_c", "src_c"}]
    assert ets_entry_count(:llm_transient_recovery_worker) == 1

    # Flush 2: ba_b recovers; ba_a and ba_c are not replayed.
    assert {:ok, 1} = TypedSinkWorker.flush(worker)
    assert ets_entry_count(:llm_transient_recovery_worker) == 0

    assert Agent.get(state_pid, & &1.charged) == [
             {"ba_a", "src_a"},
             {"ba_c", "src_c"},
             {"ba_b", "src_b"}
           ]
  end

  test "blocked ClickHouse TypedSinkWorker never blocks ResourceMetering or LLMMetering.deliver" do
    fund_llm_account("ba_nonblock", "ws_1", [{"input", 2}])
    previous_charge_sink = SystemsRuntime.get_env(:billing_core, :charge_typed_sink)
    SystemsRuntime.put_env(:billing_core, :charge_typed_sink, TypedSinkWorker)

    on_exit(fn ->
      if previous_charge_sink,
        do: SystemsRuntime.put_env(:billing_core, :charge_typed_sink, previous_charge_sink),
        else: SystemsRuntime.delete_env(:billing_core, :charge_typed_sink)
    end)

    state_pid =
      start_supervised!({Agent, fn -> %{modes: %{}, charged: [], attempts: []} end})

    Process.register(state_pid, :isolation_sql_state)

    :ok = Supervisor.terminate_child(SalixAnalytics.Supervisor, SalixAnalytics.TypedSinkWorker)

    on_exit(fn ->
      if pid = SystemsRuntime.Proc.whereis(SalixAnalytics.TypedSinkWorker) do
        SystemsRuntime.Proc.exit(pid, :kill)
      end

      _ = Supervisor.restart_child(SalixAnalytics.Supervisor, SalixAnalytics.TypedSinkWorker)
    end)

    ch_worker =
      start_supervised!(
        Supervisor.child_spec(
          {TypedSinkWorker,
           name: SalixAnalytics.TypedSinkWorker,
           sink: BlockingAnalyticsSink,
           max_buffer: 10,
           batch_size: 10,
           flush_ms: 10},
          id: :blocked_ch_analytics_worker
        )
      )

    # Trigger and block SalixAnalytics.TypedSinkWorker inside ClickHouse insert.
    assert :ok = TypedSinkWorker.enqueue([%{"source_key" => "seed:block"}])
    settle_receive({:analytics_blocked, ^ch_worker, [%{"source_key" => "seed:block"}]})

    owner_snapshot = %{
      "billing_account_id" => "ba_nonblock",
      "surface" => "comma",
      "product_owner_type" => "workspace",
      "product_owner_id" => "ws_1",
      "salix_tenant_id" => "tenant_1",
      "salix_group_id" => "group_1"
    }

    # While ClickHouse is blocked, ResourceMetering (VM & storage) and LLMMetering.deliver
    # all complete charging immediately via non-blocking enqueue.
    assert {:ok, vm_charge} =
             BillingCore.ResourceMetering.meter_vm_interval(%{
               repo: IsolationRepo,
               sql_runner: IsolationSQL,
               typed_sink: SalixAnalytics.TypedSinkWorker,
               source_key: "vm:ch_blocked",
               provider: "sprites",
               sku: "cloud-vm",
               quantity: 10,
               duration_seconds: 10,
               metered_at: ~U[2026-09-14 06:00:00Z],
               owner_snapshot: owner_snapshot
             })

    assert vm_charge.charged_credits == 20

    assert {:ok, storage_charge} =
             BillingCore.ResourceMetering.meter_storage_sample(%{
               repo: IsolationRepo,
               sql_runner: IsolationSQL,
               typed_sink: SalixAnalytics.TypedSinkWorker,
               source_key: "storage:ch_blocked",
               provider: "r2",
               sku: "standard",
               storage_tier: "standard",
               quantity: 10,
               byte_seconds: 10,
               metered_at: ~U[2026-09-14 06:00:00Z],
               owner_snapshot: owner_snapshot
             })

    assert storage_charge.charged_credits == 20

    llm_fact =
      Map.merge(llm_fact("ba_nonblock", "ws_1", "llm:ch_blocked"), %{
        tenant_id: owner_snapshot["salix_tenant_id"],
        group_id: owner_snapshot["salix_group_id"],
        typed_sink: TypedSinkWorker
      })

    assert {:ok, %{charged_credits: 20}} =
             LLMMetering.deliver(LLMMetering.usage_row(llm_fact), llm_fact)

    assert ledger_charges("ba_nonblock", "llm:ch_blocked") == [[20]]

    # All analytics and charge rows were enqueued into the ETS buffer while ClickHouse stayed blocked.
    buffered_rows =
      :ets.tab2list(SalixAnalytics.TypedSinkWorker)
      |> Enum.filter(&(tuple_size(&1) == 3))
      |> Enum.map(&elem(&1, 2))

    assert Enum.any?(
             buffered_rows,
             &(&1["source"] == "billing_core" and &1["resource_kind"] == "vm" and
                 &1["source_key"] == "vm:ch_blocked")
           )

    assert Enum.any?(
             buffered_rows,
             &(&1["source"] == "billing_core" and &1["resource_kind"] == "storage" and
                 &1["source_key"] == "storage:ch_blocked")
           )

    assert Enum.any?(
             buffered_rows,
             &(&1["source"] == "salix_agent.llm" and &1["resource_kind"] == "llm" and
                 &1["source_key"] == "llm:ch_blocked")
           )

    assert Enum.any?(
             buffered_rows,
             &(&1["source"] == "billing_core.ledger" and &1["resource_kind"] == "charge" and
                 &1["source_key"] == "llm:ch_blocked")
           )

    {:messages, pending_msgs} = Process.info(ch_worker, :messages)
    refute Enum.any?(pending_msgs, &match?({:"$gen_call", _, _}, &1))

    # Release the blocked worker and drain cleanly before teardown.
    SystemsRuntime.Proc.send(ch_worker, :release)
    :sys.get_state(ch_worker, :infinity)
    stop_supervised!(:blocked_ch_analytics_worker)
  end

  test "LLMUsageWorker production config drops poison pills on first pass without dropping transient PG errors after 10 retries" do
    state_pid =
      start_supervised!(
        {Agent,
         fn ->
           %{
             modes: %{"ba_bad" => :raise_argument_error, "ba_transient" => :transient_always},
             charged: [],
             attempts: []
           }
         end}
      )

    Process.register(state_pid, :isolation_sql_state)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         BillingCore.Application.llm_usage_worker_opts(%{
           name: :llm_infinite_retry_worker,
           batch_size: 10,
           flush_ms: 60_000
         })}
      )

    entries = [
      repo_entry("ba_bad", "src_bad_inf"),
      repo_entry("ba_transient", "src_transient_inf"),
      repo_entry("ba_good", "src_good_inf")
    ]

    assert :ok = TypedSinkWorker.enqueue(entries, server: :llm_infinite_retry_worker)

    # First pass drops the malformed/non-retryable row and charges ba_good; only ba_transient remains.
    assert {:partial, 2, [1]} = TypedSinkWorker.flush(worker)
    assert Agent.get(state_pid, & &1.charged) == [{"ba_good", "src_good_inf"}]
    assert ets_entry_count(:llm_infinite_retry_worker) == 1

    # Transient PG outage lasting > 10 retries (11 additional flushes) must not drop the billable row.
    for _ <- 1..11 do
      assert {:partial, 0, [0]} = TypedSinkWorker.flush(worker)
      assert ets_entry_count(:llm_infinite_retry_worker) == 1
    end

    assert length(Agent.get(state_pid, & &1.attempts)) == 12

    # Once PG recovers, the retained row charges cleanly without replaying ba_good.
    Agent.update(state_pid, fn s -> %{s | modes: Map.put(s.modes, "ba_transient", :ok)} end)
    assert {:ok, 1} = TypedSinkWorker.flush(worker)
    assert ets_entry_count(:llm_infinite_retry_worker) == 0

    assert Agent.get(state_pid, & &1.charged) == [
             {"ba_good", "src_good_inf"},
             {"ba_transient", "src_transient_inf"}
           ]
  end

  test "real BillingCore.Repo with production charge_typed_sink and typed_sink does not block on ClickHouse" do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    previous_charge_sink = SystemsRuntime.get_env(:billing_core, :charge_typed_sink, :unset)
    previous_typed_sink = SystemsRuntime.get_env(:billing_core, :typed_sink, :unset)

    on_exit(fn ->
      case previous_charge_sink do
        :unset -> SystemsRuntime.delete_env(:billing_core, :charge_typed_sink)
        sink -> SystemsRuntime.put_env(:billing_core, :charge_typed_sink, sink)
      end

      case previous_typed_sink do
        :unset -> SystemsRuntime.delete_env(:billing_core, :typed_sink)
        sink -> SystemsRuntime.put_env(:billing_core, :typed_sink, sink)
      end
    end)

    :ok = Supervisor.terminate_child(SalixAnalytics.Supervisor, SalixAnalytics.TypedSinkWorker)

    on_exit(fn ->
      result = Supervisor.restart_child(SalixAnalytics.Supervisor, SalixAnalytics.TypedSinkWorker)

      assert match?({:ok, _}, result) or
               result in [{:error, :running}, {:error, :already_started}]
    end)

    ch_worker =
      start_supervised!(
        Supervisor.child_spec(
          {TypedSinkWorker,
           name: SalixAnalytics.TypedSinkWorker,
           sink: BlockingAnalyticsSink,
           max_buffer: 20,
           batch_size: 20,
           flush_ms: 10},
          id: :real_repo_blocked_ch_worker
        )
      )

    on_exit(fn ->
      if Process.alive?(ch_worker) do
        ref = SystemsRuntime.Proc.monitor(ch_worker)
        SystemsRuntime.Proc.exit(ch_worker, :kill)

        SystemsRuntime.Proc.receive do
          {:DOWN, ^ref, :process, ^ch_worker, _} -> :ok
        end
      end
    end)

    SystemsRuntime.put_env(:billing_core, :charge_typed_sink, SalixAnalytics.TypedSinkWorker)
    SystemsRuntime.put_env(:billing_core, :typed_sink, SalixAnalytics.TypedSinkWorker)

    # Seed isolated pricing catalog entries and two funded accounts in real Postgres.
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, version, effective_at, inserted_at
      ) VALUES
        ('price_nonblock_llm', 'llm', 'test_nonblock_llm', 'gpt-nonblock', 'input', 'token', 2, 1, '2026-01-01T00:00:00Z', now()),
        ('price_nonblock_vm', 'vm', 'test_nonblock_vm', 'vm-nonblock', 'runtime', 'second', 2, 1, '2026-01-01T00:00:00Z', now()),
        ('price_nonblock_storage', 'storage', 'test_nonblock_storage', 'storage-nonblock', 'byte_second', 'byte_second', 2, 1, '2026-01-01T00:00:00Z', now())
      ON CONFLICT DO NOTHING
      """
    )

    acct_a = "ba_real_nonblock_a"
    acct_b = "ba_real_nonblock_b"

    for {acct, owner_id} <- [{acct_a, "ws_nb_a"}, {acct_b, "ws_nb_b"}] do
      assert :ok =
               BillingCore.Accounts.ensure_account(%{
                 repo: BillingCore.Repo,
                 billing_account_id: acct,
                 surface: "comma",
                 product_owner_type: "workspace",
                 product_owner_id: owner_id
               })

      assert {:ok, _grant} =
               BillingCore.Credits.issue_grant(%{
                 repo: BillingCore.Repo,
                 billing_account_id: acct,
                 credits: 1_000,
                 valid_from: ~U[2026-01-01 00:00:00Z],
                 expires_at: ~U[2026-12-31 00:00:00Z],
                 source_type: "manual_contract",
                 source_id: "nb_grant_" <> acct,
                 source_event_id: "nb_grant_" <> acct,
                 idempotency_key: "nb_grant:" <> acct
               })
    end

    # Occupy SalixAnalytics.TypedSinkWorker inside its underlying ClickHouse insert.
    assert :ok = TypedSinkWorker.enqueue([%{"source_key" => "seed:block"}])
    settle_receive({:analytics_blocked, ^ch_worker, [%{"source_key" => "seed:block"}]})

    # While ClickHouse is still blocked:
    # 1) LLMUsageSink charges both accounts in real Postgres without blocking on charge_typed_sink.
    entry_a = real_repo_llm_entry(acct_a, "ws_nb_a", "llm:real_nonblock_a")
    entry_b = real_repo_llm_entry(acct_b, "ws_nb_b", "llm:real_nonblock_b")

    assert {:ok, 2} = BillingCore.Metering.LLMUsageSink.insert([entry_a, entry_b])

    ledger_rows =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        SELECT billing_account_id, source_key, charged_credits
        FROM credit_ledger
        WHERE source_key IN ($1, $2)
        ORDER BY billing_account_id
        """,
        ["llm:real_nonblock_a", "llm:real_nonblock_b"]
      ).rows

    assert ledger_rows == [
             [acct_a, "llm:real_nonblock_a", 20],
             [acct_b, "llm:real_nonblock_b", 20]
           ]

    # 2) ResourceMetering (VM & storage) with both typed_sink and charge_typed_sink pointing to
    # the blocked TypedSinkWorker completes immediately and debits real Postgres.
    owner_snapshot = %{
      "billing_account_id" => acct_a,
      "surface" => "comma",
      "product_owner_type" => "workspace",
      "product_owner_id" => "ws_nb_a",
      "salix_tenant_id" => "tenant_nb",
      "salix_group_id" => "group_nb"
    }

    assert {:ok, vm_charge} =
             BillingCore.ResourceMetering.meter_vm_interval(%{
               repo: BillingCore.Repo,
               source_key: "vm:real_nonblock",
               provider: "test_nonblock_vm",
               sku: "vm-nonblock",
               quantity: 10,
               duration_seconds: 10,
               metered_at: ~U[2026-09-14 06:00:00Z],
               owner_snapshot: owner_snapshot
             })

    assert vm_charge.charged_credits == 20

    assert {:ok, storage_charge} =
             BillingCore.ResourceMetering.meter_storage_sample(%{
               repo: BillingCore.Repo,
               source_key: "storage:real_nonblock",
               provider: "test_nonblock_storage",
               sku: "storage-nonblock",
               storage_tier: "storage-nonblock",
               quantity: 10,
               byte_seconds: 10,
               metered_at: ~U[2026-09-14 06:00:00Z],
               owner_snapshot: owner_snapshot
             })

    assert storage_charge.charged_credits == 20

    resource_ledger_rows =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        SELECT billing_account_id, source_key, charged_credits
        FROM credit_ledger
        WHERE source_key IN ($1, $2)
        ORDER BY source_key
        """,
        ["vm:real_nonblock", "storage:real_nonblock"]
      ).rows

    assert resource_ledger_rows == [
             [acct_a, "storage:real_nonblock", 20],
             [acct_a, "vm:real_nonblock", 20]
           ]

    # All charge events and resource usage events landed in the ETS ring while ClickHouse stayed blocked.
    buffered_rows =
      :ets.tab2list(SalixAnalytics.TypedSinkWorker)
      |> Enum.filter(&(tuple_size(&1) == 3))
      |> Enum.map(&elem(&1, 2))

    charge_event_keys =
      buffered_rows
      |> Enum.filter(&(&1["source"] == "billing_core.ledger" and &1["resource_kind"] == "charge"))
      |> Enum.map(& &1["source_key"])

    assert "llm:real_nonblock_a" in charge_event_keys
    assert "llm:real_nonblock_b" in charge_event_keys
    assert "vm:real_nonblock" in charge_event_keys
    assert "storage:real_nonblock" in charge_event_keys

    # Both VM and storage usage analytics rows (distinct from billing_core.ledger) also enqueued nonblockingly.
    assert Enum.any?(
             buffered_rows,
             &(&1["source"] == "billing_core" and &1["resource_kind"] == "vm" and
                 &1["source_key"] == "vm:real_nonblock")
           )

    assert Enum.any?(
             buffered_rows,
             &(&1["source"] == "billing_core" and &1["resource_kind"] == "storage" and
                 &1["source_key"] == "storage:real_nonblock")
           )

    # Zero synchronous GenServer.call messages reached the blocked worker mailbox.
    {:messages, pending_msgs} = Process.info(ch_worker, :messages)
    refute Enum.any?(pending_msgs, &match?({:"$gen_call", _, _}, &1))

    # Release the blocked worker and drain cleanly before teardown.
    SystemsRuntime.Proc.send(ch_worker, :release)
    :sys.get_state(ch_worker, :infinity)
    stop_supervised!(:real_repo_blocked_ch_worker)
  end

  test "production LLMUsageWorker config rotates failing account entries so healthy accounts still charge in Postgres" do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, version, effective_at, inserted_at
      ) VALUES
        ('price_fair_rotation_llm', 'llm', 'test_fair_llm', 'gpt-fair', 'input', 'token', 2, 1, '2026-01-01T00:00:00Z', now())
      ON CONFLICT DO NOTHING
      """
    )

    acct_a = "ba_fair_retry_a"
    acct_b = "ba_fair_retry_b"

    for {acct, owner_id} <- [{acct_a, "ws_fair_a"}, {acct_b, "ws_fair_b"}] do
      assert :ok =
               BillingCore.Accounts.ensure_account(%{
                 repo: BillingCore.Repo,
                 billing_account_id: acct,
                 surface: "comma",
                 product_owner_type: "workspace",
                 product_owner_id: owner_id
               })

      assert {:ok, _grant} =
               BillingCore.Credits.issue_grant(%{
                 repo: BillingCore.Repo,
                 billing_account_id: acct,
                 credits: 1_000,
                 valid_from: ~U[2026-01-01 00:00:00Z],
                 expires_at: ~U[2026-12-31 00:00:00Z],
                 source_type: "manual_contract",
                 source_id: "fair_grant_" <> acct,
                 source_event_id: "fair_grant_" <> acct,
                 idempotency_key: "fair_grant:" <> acct
               })
    end

    toggle_pid = start_supervised!({Agent, fn -> %{acct_a => :retry} end})
    Process.register(toggle_pid, :retry_toggle_sql_state)

    worker_name = :llm_fair_rotation_pg_worker

    worker =
      start_supervised!(
        {TypedSinkWorker,
         BillingCore.Application.llm_usage_worker_opts(
           name: worker_name,
           batch_size: 2,
           max_buffer: 5,
           flush_ms: 60_000
         )}
      )

    entry_a1 = fair_rotation_pg_entry(acct_a, "ws_fair_a", "llm:fair_a1")
    entry_a2 = fair_rotation_pg_entry(acct_a, "ws_fair_a", "llm:fair_a2")
    entry_b3 = fair_rotation_pg_entry(acct_b, "ws_fair_b", "llm:fair_b3")

    assert :ok = TypedSinkWorker.enqueue([entry_a1, entry_a2, entry_b3], server: worker_name)

    # Flush 1: [A1, A2] both return :retry and rotate behind untried B3.
    assert {:partial, 0, [0, 1]} = TypedSinkWorker.flush(worker)
    assert ledger_rows_for_account(acct_b) == []

    # Flush 2: [B3, A1] charges B3 once in Postgres while A1 still retries.
    assert {:partial, 1, [1]} = TypedSinkWorker.flush(worker)
    assert ledger_rows_for_account(acct_b) == [["llm:fair_b3", 20]]
    assert used_credits_for_account(acct_b) == 20
    assert ledger_rows_for_account(acct_a) == []
    assert used_credits_for_account(acct_a) == 0
    assert ets_entry_count(worker_name) == 2

    # Recover account A and flush: A1 and A2 each charge exactly once, B3 is not duplicated.
    Agent.update(toggle_pid, fn _ -> %{} end)
    assert {:ok, 2} = TypedSinkWorker.flush(worker)
    assert ets_entry_count(worker_name) == 0

    assert ledger_rows_for_account(acct_a) == [
             ["llm:fair_a1", 20],
             ["llm:fair_a2", 20]
           ]

    assert used_credits_for_account(acct_a) == 40
    assert ledger_rows_for_account(acct_b) == [["llm:fair_b3", 20]]
    assert used_credits_for_account(acct_b) == 20
  end

  defp fair_rotation_pg_entry(account_id, owner_id, source_key) do
    %{
      row: %{"source_key" => source_key},
      analytics_dispatched: true,
      fact: %{
        billing_account_id: account_id,
        source_key: source_key,
        provider: "test_fair_llm",
        sku: "gpt-fair",
        metered_at: ~U[2026-09-14 06:00:00Z],
        usage: %{prompt_tokens: 10},
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: owner_id,
        tenant_id: "tenant_fair",
        group_id: "group_fair",
        entrypoint: "llm_call",
        actor_type: "user",
        repo: BillingCore.Repo,
        sql_runner: RetryToggleSQL
      }
    }
  end

  defp ledger_rows_for_account(account_id) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      SELECT source_key, charged_credits
      FROM credit_ledger
      WHERE billing_account_id = $1
      ORDER BY source_key
      """,
      [account_id]
    ).rows
  end

  defp used_credits_for_account(account_id) do
    [[used]] =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        SELECT COALESCE(SUM(original_credits - remaining_credits), 0)::bigint
        FROM credit_grants
        WHERE billing_account_id = $1
        """,
        [account_id]
      ).rows

    used
  end

  defp real_repo_llm_entry(account_id, owner_id, source_key) do
    %{
      row: %{"source_key" => source_key},
      analytics_dispatched: true,
      fact: %{
        billing_account_id: account_id,
        source_key: source_key,
        provider: "test_nonblock_llm",
        sku: "gpt-nonblock",
        metered_at: ~U[2026-09-14 06:00:00Z],
        usage: %{prompt_tokens: 10},
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: owner_id,
        tenant_id: "tenant_nb",
        group_id: "group_nb",
        entrypoint: "llm_call",
        actor_type: "user",
        repo: BillingCore.Repo
      }
    }
  end

  defp ets_entry_count(table) do
    :ets.tab2list(table) |> Enum.count(&(tuple_size(&1) == 3))
  end

  defp repo_entry(account_id, source_key) do
    %{
      row: %{"source_key" => source_key},
      analytics_dispatched: true,
      fact: %{
        billing_account_id: account_id,
        source_key: source_key,
        provider: "openai",
        sku: "gpt-x",
        metered_at: ~U[2026-09-14 06:00:00Z],
        usage: %{prompt_tokens: 10},
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: "ws_1",
        tenant_id: "tenant_1",
        group_id: "group_1",
        entrypoint: "llm_call",
        actor_type: "user",
        repo: IsolationRepo,
        sql_runner: IsolationSQL
      }
    }
  end

  defp fund_llm_account(account_id, owner_id, prices) do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    for {component, unit_price} <- prices do
      Repo.query!(
        """
        INSERT INTO meter_pricing_catalog (
          id, resource_kind, provider, sku, component, meter_unit,
          usd_micros_per_unit, version, effective_at, inserted_at
        ) VALUES ($1, 'llm', 'anthropic', 'claude-x', $2, 'token', $3, 1, '2026-09-14T00:00:00Z', now())
        """,
        ["arch6:#{component}", component, unit_price]
      )
    end

    assert :ok =
             BillingCore.Accounts.ensure_account(%{
               repo: Repo,
               billing_account_id: account_id,
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: owner_id
             })

    assert {:ok, _grant} =
             BillingCore.Credits.issue_grant(%{
               repo: Repo,
               billing_account_id: account_id,
               credits: 1_000,
               valid_from: ~U[2026-09-14 00:00:00Z],
               expires_at: ~U[2026-09-15 00:00:00Z],
               source_type: "manual_contract",
               source_id: account_id,
               source_event_id: account_id,
               idempotency_key: account_id
             })
  end

  defp llm_fact(account_id, owner_id, source_key) do
    %{
      repo: Repo,
      source_key: source_key,
      provider: "anthropic",
      model: "claude-x",
      billing_account_id: account_id,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: owner_id,
      credential_scope: "platform",
      metered_at: ~U[2026-09-14 06:00:00Z],
      usage: %{prompt_tokens: 10}
    }
  end

  defp ledger_charges(account_id, source_key) do
    Repo.query!(
      "SELECT charged_credits FROM credit_ledger WHERE billing_account_id = $1 AND source_key = $2",
      [account_id, source_key]
    ).rows
  end

  test "Vertex Helium exclusive reasoning tokens settle to 528 micro-USD without async double-counting" do
    account_id = "ba_helium_reasoning_e2e"
    source_key = "src_helium_reasoning_e2e"
    metered_at = ~U[2026-12-29 00:00:00Z]

    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    for {component, unit_price} <- [
          {"input", "1.50"},
          {"output", "7.50"},
          {"cache_read", "0.075"}
        ] do
      Repo.query!(
        """
        INSERT INTO meter_pricing_catalog (
          id, resource_kind, provider, sku, component, meter_unit,
          usd_micros_per_unit, version, effective_at, inserted_at
        ) VALUES ($1, 'llm', 'catalog', 'gemini-helium', $2, 'token', $3, 1, '2026-12-28T13:00:00Z', now())
        ON CONFLICT (id) DO NOTHING
        """,
        ["helium_test:#{component}", component, Decimal.new(unit_price)]
      )
    end

    assert :ok =
             BillingCore.Accounts.ensure_account(%{
               repo: Repo,
               billing_account_id: account_id,
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: "ws_helium"
             })

    assert {:ok, _grant} =
             BillingCore.Credits.issue_grant(%{
               repo: Repo,
               billing_account_id: account_id,
               credits: 10_000,
               valid_from: ~U[2026-12-28 00:00:00Z],
               expires_at: ~U[2027-01-28 00:00:00Z],
               source_type: "manual_contract",
               source_id: account_id,
               source_event_id: account_id,
               idempotency_key: account_id
             })

    # Normalized Vertex AI via Cloudflare AI Gateway usage payload
    # (raw: prompt 97, completion 17, reasoning 34, total 148 -> billable completion 51).
    usage = %{
      "prompt_tokens" => 97,
      "completion_tokens" => 51,
      "total_tokens" => 148,
      "cache_read_input_tokens" => 0,
      "cache_write_input_tokens" => 0,
      "reasoning_tokens" => 34
    }

    unless SystemsRuntime.Proc.whereis(:llm_usage_test_owner) do
      Process.register(self(), :llm_usage_test_owner)
    end

    previous_charge_sink = SystemsRuntime.get_env(:billing_core, :charge_typed_sink)
    SystemsRuntime.put_env(:billing_core, :charge_typed_sink, TypedSinkWorker)

    on_exit(fn ->
      if previous_charge_sink,
        do: SystemsRuntime.put_env(:billing_core, :charge_typed_sink, previous_charge_sink),
        else: SystemsRuntime.delete_env(:billing_core, :charge_typed_sink)
    end)

    stop_supervised!(@worker)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: @worker, sink: CaptureSink, sink_name: "llm_usage", max_buffer: 4, flush_ms: 60_000}
      )

    fact = %{
      repo: Repo,
      typed_sink: false,
      source_key: source_key,
      provider: "cloudflare-ai-gateway",
      model: "google-vertex-ai/google/gemini-helium",
      catalog_id: "gemini-helium",
      catalog_model: "gemini-helium",
      settlement: "deduct",
      billing_account_id: account_id,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: "ws_helium",
      tenant_id: "tenant_helium",
      group_id: "group_helium",
      credential_scope: "platform",
      metered_at: metered_at,
      usage: usage
    }

    assert :ok = LLMMetering.after_llm_call(fact)
    assert {:ok, 1} = TypedSinkWorker.flush(worker)
    assert_received {:queued, [entry]}
    assert entry.row["prompt_tokens"] == 97
    assert entry.row["completion_tokens"] == 51
    assert entry.row["reasoning_tokens"] == 34
    assert entry.fact.usage.completion_tokens == 51

    # Async consumption via LLMUsageSink must charge 97 input + 51 output = 528 micro-USD once.
    assert {:ok, 1} =
             LLMUsageSink.insert([
               %{entry | fact: Map.merge(entry.fact, %{repo: Repo, typed_sink: false})}
             ])

    [[calculated, charged, components]] =
      Repo.query!(
        """
        SELECT calculated_credits, charged_credits, pricing_components
        FROM credit_ledger
        WHERE billing_account_id = $1 AND source_key = $2
        """,
        [account_id, source_key]
      ).rows

    components = if is_binary(components), do: Jason.decode!(components), else: components
    assert calculated == 528
    assert charged == 528

    quantities = Map.new(components, &{&1["component"], &1["quantity"]})
    assert quantities == %{"input" => 97, "output" => 51}
  end

  defp fact(key) do
    %{
      source_key: key,
      provider: "openai",
      model: "gpt-x",
      tenant_account_pool: true,
      billing_account_id: "tenant-account",
      usage: %{prompt_tokens: 10},
      metered_at: ~U[2026-09-14 06:00:00Z]
    }
  end
end
