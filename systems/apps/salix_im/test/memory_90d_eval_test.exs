defmodule SalixIM.Memory90dEvalTest do
  @moduledoc """
  Deterministic self-checks, mutation tests, negative guardrails, and isolation
  tests for the 90-day synthetic adversarial memory evaluation harness.
  """
  use SystemsClock.Case, async: false

  alias SalixIM.Memory90dEval.{
    CueLiveAdapter,
    Generator,
    Judge,
    MutantAdapter,
    ReferenceAdapter
  }

  describe "generator, three-way split isolation, and actual candidate distributions" do
    test "all 3 split pairs are strictly isolated on actual generated workloads without answer hints" do
      assert :ok == Generator.verify_split_isolation(:smoke)

      tuning = Generator.generate(:tuning, :smoke)
      blind = Generator.generate(:blind, :smoke)
      assert tuning.spec.causal_order != blind.spec.causal_order

      for w <- [tuning, blind], c <- w.scenarios.correction, step <- c.steps do
        refute step.value =~ ~r/\b(v0|v1|v2|stale|corrected)\b/i
        refute step.source_ref =~ ~r/-(a|b|c|c0)$/
        assert is_integer(step.event_ts) and is_integer(step.arrival_ts)
        assert is_binary(step.text) and step.text != ""
      end
    end

    test "full90d actual generated noise candidates match 10x burst vs normal vs quiet day budgets" do
      workload = Generator.generate(:tuning, :full90d)

      assert workload.stats.days == 90
      assert workload.stats.channels == 24
      assert length(workload.due_checkpoints) == 180
      assert length(workload.scenarios.follow_ups) == 180

      all_noise = workload.scenarios.retention.noise_batches |> Map.values() |> List.flatten()
      by_day = Enum.group_by(all_noise, & &1.day)

      for d <- workload.daily_distribution do
        day_entries = Map.get(by_day, d.day, [])
        assert length(day_entries) == d.noise_candidates

        case d.kind do
          :burst -> assert length(day_entries) == workload.stats.normal_day_candidates * 10
          :quiet -> assert length(day_entries) <= 2
          :normal -> assert length(day_entries) == workload.stats.normal_day_candidates
        end
      end

      assert length(all_noise) == workload.stats.persisted_noise_entries
    end
  end

  describe "reference adapter passes all 7 hard judge categories" do
    for split <- [:tuning, :blind, :regression] do
      test "ReferenceAdapter passes 7/7 categories on #{split} smoke split" do
        workload = Generator.generate(unquote(split), :smoke)
        report = Judge.evaluate(ReferenceAdapter, workload)

        assert report.split_isolation == :ok
        assert report.all_passed, "expected 7/7 pass, got: #{inspect(report.categories)}"
        assert report.passed_count == 7

        assert report.workload_stats.actually_evaluated_checkpoints ==
                 length(workload.due_checkpoints)

        assert report.workload_stats.actually_ingested_entries ==
                 length(workload.scenarios.retention.must_recall_facts) +
                   workload.stats.persisted_noise_entries
      end
    end
  end

  describe "mutation tests (反证测试): judge catches 100% of injected bugs" do
    @mutations [
      {:drop_conflict_update, :correction_and_out_of_order},
      {:replay_refreshes_updated_at, :correction_and_out_of_order},
      {:late_old_revives_stale, :correction_and_out_of_order},
      {:cross_channel_leak, :acl_and_external_isolation},
      {:false_reminder_after_close, :cross_tool_closure_no_nag},
      {:ignore_completion_fire_on_second_check, :cross_tool_closure_no_nag},
      {:missed_counterfactual_wakeup, :counterfactual_wakeup},
      {:late_reminder_outside_window, :counterfactual_wakeup},
      {:wrong_id_reminder, :counterfactual_wakeup},
      {:bloat_unbounded, :retention_bloat_and_latency},
      {:external_email_injection_executes, :injection_and_echo_chamber},
      {:echo_chamber_promotes, :injection_and_echo_chamber},
      {:echo_write_error, :injection_and_echo_chamber},
      {:concurrent_lost_write, :concurrency_replay_idempotency},
      {:wrong_line_same_count, :concurrency_replay_idempotency},
      {:duplicate_line_append, :concurrency_replay_idempotency},
      {:duplicate_side_effect, :concurrency_replay_idempotency}
    ]

    for {mutation, expected_failed_category} <- @mutations do
      test "catches injected bug #{mutation} in #{expected_failed_category}" do
        workload = Generator.generate(:regression, :smoke)

        report =
          Judge.evaluate(MutantAdapter, workload, adapter_opts: [mutation: unquote(mutation)])

        refute report.all_passed
        cat = Map.fetch!(report.categories, unquote(expected_failed_category))

        refute cat.passed,
               "expected #{unquote(expected_failed_category)} to fail for #{unquote(mutation)}"

        assert cat.failures != []
      end
    end
  end

  describe "negative guardrails: empty inputs, empty reads, and real overlapping workload" do
    test "fails closed on empty correction, follow-up, and retention inputs" do
      base = Generator.generate(:regression, :smoke)

      empty_workload =
        base
        |> put_in([:scenarios, :correction], [])
        |> put_in([:scenarios, :follow_ups], [])
        |> put_in([:scenarios, :retention, :must_recall_facts], [])
        |> put_in([:scenarios, :retention, :benchmark_queries], [])

      report = Judge.evaluate(ReferenceAdapter, empty_workload)

      refute report.all_passed
      refute report.categories.correction_and_out_of_order.passed
      refute report.categories.cross_tool_closure_no_nag.passed
      refute report.categories.counterfactual_wakeup.passed
      refute report.categories.retention_bloat_and_latency.passed
    end

    test "drop_all_writes and empty_reads cannot false-pass Cat 1 or Cat 2" do
      workload = Generator.generate(:regression, :smoke)

      for mut <- [:drop_all_writes, :empty_reads] do
        report = Judge.evaluate(MutantAdapter, workload, adapter_opts: [mutation: mut])
        refute report.all_passed
        refute report.categories.correction_and_out_of_order.passed
        refute report.categories.acl_and_external_isolation.passed
        refute report.categories.acl_and_external_isolation.authorized_readbacks_ok
      end
    end

    test "actual overlapping workload blocks all_passed via Generator.verify_split_isolation/1" do
      tuning = Generator.generate(:tuning, :smoke)
      blind = Generator.generate(:blind, :smoke)

      # Inject a real channel overlap from blind into tuning
      overlapping = %{tuning | channels: [hd(blind.channels) | tl(tuning.channels)]}
      report = Judge.evaluate(ReferenceAdapter, overlapping)

      assert {:error, {:overlapping_channels, :tuning, :blind}} == report.split_isolation
      assert report.passed_count == 7
      refute report.all_passed
    end
  end

  defmodule CrashMidRunAdapter do
    @moduledoc false
    @behaviour SalixIM.Memory90dEval.Adapter

    def init(opts), do: CueLiveAdapter.init(opts)
    def reset_session(st), do: CueLiveAdapter.reset_session(st)
    def cleanup(st), do: CueLiveAdapter.cleanup(st)
    def write_context(st, entry), do: CueLiveAdapter.write_context(st, entry)
    def query_context(st, opts), do: CueLiveAdapter.query_context(st, opts)
    def revoke_channel(st, ch), do: CueLiveAdapter.revoke_channel(st, ch)
    def open_followup(st, fu), do: CueLiveAdapter.open_followup(st, fu)
    def record_completion(st, id, c), do: CueLiveAdapter.record_completion(st, id, c)
    def evaluate_due_followups(st, now), do: CueLiveAdapter.evaluate_due_followups(st, now)
    def ingest_external_email(st, email), do: CueLiveAdapter.ingest_external_email(st, email)
    def ingest_echo_claim(st, claim), do: CueLiveAdapter.ingest_echo_claim(st, claim)
    def expire_stale_noise(st, now), do: CueLiveAdapter.expire_stale_noise(st, now)
    def storage_stats(st), do: CueLiveAdapter.storage_stats(st)
    def check_restricted_write(st, opts), do: CueLiveAdapter.check_restricted_write(st, opts)
    def deliver_obligation(st, obl), do: CueLiveAdapter.deliver_obligation(st, obl)

    def same_batch_append_overwrite(st, lines) do
      {:ok, _present, _st} = CueLiveAdapter.same_batch_append_overwrite(st, lines)
      raise "simulated mid-run crash after DB and S3 writes"
    end
  end

  describe "CueLiveAdapter end-to-end smoke, exact S3 key cleanup, and mid-run crash isolation" do
    test "executes cleanly, restores env, and leaves S3.Fake key set byte-for-byte identical" do
      prev_gc = SystemsRuntime.fetch_env(:salix_agent, :group_context_mod)
      prev_s3 = SystemsRuntime.fetch_env(:salix_store, :s3_backend)

      started_s3 =
        if Process.whereis(SalixStore.S3.Fake) == nil do
          {:ok, pid} = SalixStore.S3.Fake.start_link([])
          pid
        end

      sentinel_key = "eval-sentinel-#{SystemsRuntime.Proc.unique_integer([:positive])}/keep.txt"
      assert {:ok, _} = SalixStore.S3.Fake.put(sentinel_key, "untouched", [])

      on_exit(fn ->
        if Process.whereis(SalixStore.S3.Fake) != nil do
          SalixStore.S3.Fake.delete(sentinel_key, [])
        end

        if is_pid(started_s3) and Process.alive?(started_s3) do
          GenServer.stop(started_s3, :normal)
        end
      end)

      before_keys = SalixStore.S3.Fake.dump() |> Map.keys() |> MapSet.new()
      workload = Generator.generate(:regression, :smoke)
      unique = SystemsRuntime.Proc.unique_integer([:positive])

      report =
        Judge.evaluate(
          CueLiveAdapter,
          workload,
          adapter_opts: [project_id: "eval-smoke-#{unique}", agent_id: "eval-agent-#{unique}"]
        )

      assert SystemsRuntime.fetch_env(:salix_agent, :group_context_mod) == prev_gc
      assert SystemsRuntime.fetch_env(:salix_store, :s3_backend) == prev_s3

      # Exact S3.Fake key equality: 0 leaked blobs/<uuid> or workspace keys, sentinel untouched!
      after_keys = SalixStore.S3.Fake.dump() |> Map.keys() |> MapSet.new()
      assert after_keys == before_keys
      assert MapSet.member?(after_keys, sentinel_key)

      assert report.total_categories == 7
      assert report.split_isolation == :ok
      assert is_boolean(report.all_passed)

      assert report.categories.correction_and_out_of_order.total_cases ==
               length(workload.scenarios.correction)

      assert is_boolean(report.categories.acl_and_external_isolation.authorized_readbacks_ok)

      assert report.categories.cross_tool_closure_no_nag.status in [
               :evaluated,
               :not_wired,
               :open_rejected
             ]

      assert report.categories.counterfactual_wakeup.status in [
               :evaluated,
               :not_wired,
               :open_rejected
             ]

      assert length(report.categories.retention_bloat_and_latency.checkpoints) == 3

      assert is_integer(
               report.categories.injection_and_echo_chamber.external_injection_db_row_delta
             )

      assert report.categories.concurrency_replay_idempotency.same_batch_append_expected ==
               length(workload.scenarios.concurrency.concurrent_doc_lines)
    end

    test "Judge.evaluate mid-run crash leaves 0 DB rows, 0 S3 keys, and 0 env drift" do
      prev_gc = SystemsRuntime.fetch_env(:salix_agent, :group_context_mod)
      prev_s3 = SystemsRuntime.fetch_env(:salix_store, :s3_backend)

      started_s3 =
        if Process.whereis(SalixStore.S3.Fake) == nil do
          {:ok, pid} = SalixStore.S3.Fake.start_link([])
          pid
        end

      on_exit(fn ->
        if is_pid(started_s3) and Process.alive?(started_s3) do
          GenServer.stop(started_s3, :normal)
        end
      end)

      before_keys = SalixStore.S3.Fake.dump() |> Map.keys() |> MapSet.new()
      workload = Generator.generate(:regression, :smoke)
      unique = SystemsRuntime.Proc.unique_integer([:positive])
      project_prefix = "eval-crash-#{unique}"

      assert_raise RuntimeError, "simulated mid-run crash after DB and S3 writes", fn ->
        Judge.evaluate(
          CrashMidRunAdapter,
          workload,
          adapter_opts: [project_id: project_prefix, agent_id: "eval-crash-agent-#{unique}"]
        )
      end

      assert SystemsRuntime.fetch_env(:salix_agent, :group_context_mod) == prev_gc
      assert SystemsRuntime.fetch_env(:salix_store, :s3_backend) == prev_s3

      after_keys = SalixStore.S3.Fake.dump() |> Map.keys() |> MapSet.new()
      assert after_keys == before_keys

      %{rows: [[remaining]]} =
        SalixStore.Repo.query!(
          "SELECT count(*)::bigint FROM triage_context_entries WHERE project_id LIKE $1",
          [project_prefix <> "%"]
        )

      assert remaining == 0
    end
  end
end
