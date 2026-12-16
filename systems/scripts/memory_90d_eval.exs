# 90-Day Synthetic Adversarial Memory Evaluation & Baseline Script
#
# Usage (from `systems/` with MIX_ENV=test and isolated MIX_TEST_PARTITION):
#   MIX_ENV=test MIX_TEST_PARTITION=9143 mix run scripts/memory_90d_eval.exs --split tuning --scale full90d --mode baseline
#   MIX_ENV=test MIX_TEST_PARTITION=9143 mix run scripts/memory_90d_eval.exs --split blind --scale full90d --mode gate
#   MIX_ENV=test MIX_TEST_PARTITION=9143 mix run scripts/memory_90d_eval.exs --split tuning --scale smoke --adapter reference --mode gate

defmodule Memory90dEvalCLI do
  def main(argv) do
    {opts, _rest, invalid} =
      OptionParser.parse(argv,
        strict: [split: :string, scale: :string, mode: :string, adapter: :string]
      )

    if invalid != [] do
      IO.puts(:stderr, "Invalid options: #{inspect(invalid)}")
      System.halt(2)
    end

    split = parse_split(Keyword.get(opts, :split, "tuning"))
    scale = parse_scale(Keyword.get(opts, :scale, "full90d"))
    mode = parse_mode(Keyword.get(opts, :mode, "baseline"))
    adapter_name = Keyword.get(opts, :adapter, "cue")

    enforce_isolated_test_environment!(adapter_name)

    adapter_mod = parse_adapter(adapter_name)
    run_id = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    run_project_id = "eval90d-#{split}-#{run_id}"
    run_agent_id = "eval90d-agent-#{split}-#{run_id}"

    wall_start_us = System.monotonic_time(:microsecond)
    workload = SalixIM.Memory90dEval.Generator.generate(split, scale)

    query_timer = fn fun ->
      t0 = System.monotonic_time(:microsecond)
      res = fun.()
      {res, System.monotonic_time(:microsecond) - t0}
    end

    report =
      SalixIM.Memory90dEval.Judge.evaluate(
        adapter_mod,
        workload,
        adapter_opts: [project_id: run_project_id, agent_id: run_agent_id],
        query_timer: query_timer
      )

    wall_ms = Float.round((System.monotonic_time(:microsecond) - wall_start_us) / 1000.0, 1)
    print_report(report, wall_ms, mode)

    if mode == :gate and not report.all_passed, do: System.halt(1)
  end

  defp enforce_isolated_test_environment!(adapter_name) do
    if Mix.env() != :test do
      IO.puts(:stderr, "REFUSED: requires MIX_ENV=test (got #{inspect(Mix.env())})")
      System.halt(2)
    end

    if adapter_name == "cue" do
      partition = System.get_env("MIX_TEST_PARTITION") || ""

      unless Regex.match?(~r/^[1-9][0-9]*$/, partition) do
        IO.puts(
          :stderr,
          "REFUSED: requires positive integer MIX_TEST_PARTITION (got #{inspect(partition)})"
        )

        System.halt(2)
      end

      # Exact match against `systems/config/test.exs:179`:
      # `database: System.get_env("SALIX_TEST_DB", "salix_store_test") <> partition`
      expected_db = System.get_env("SALIX_TEST_DB", "salix_store_test") <> partition
      actual_db = to_string(SalixStore.Repo.config()[:database] || "")

      unless Regex.match?(~r/_test[1-9][0-9]*$/, expected_db) and actual_db == expected_db do
        IO.puts(
          :stderr,
          "REFUSED: SalixStore.Repo database #{inspect(actual_db)} does not exactly match expected partitioned test DB #{inspect(expected_db)}"
        )

        System.halt(2)
      end
    end
  end

  defp parse_split("tuning"), do: :tuning
  defp parse_split("blind"), do: :blind
  defp parse_split("regression"), do: :regression
  defp parse_split(other), do: raise("Unsupported --split #{inspect(other)}")

  defp parse_scale("smoke"), do: :smoke
  defp parse_scale("full90d"), do: :full90d
  defp parse_scale(other), do: raise("Unsupported --scale #{inspect(other)}")

  defp parse_mode("baseline"), do: :baseline
  defp parse_mode("gate"), do: :gate
  defp parse_mode(other), do: raise("Unsupported --mode #{inspect(other)}")

  defp parse_adapter("cue"), do: SalixIM.Memory90dEval.CueLiveAdapter
  defp parse_adapter("reference"), do: SalixIM.Memory90dEval.ReferenceAdapter
  defp parse_adapter(other), do: raise("Unsupported --adapter #{inspect(other)}")

  defp print_report(report, wall_ms, mode) do
    stats = report.workload_stats
    cats = report.categories

    IO.puts("=== 90-Day Synthetic Adversarial Memory Eval (#{mode}) ===")
    IO.puts("Adapter: #{inspect(report.adapter)}")

    IO.puts(
      "Split: #{report.split} | Scale: #{report.scale} | Split Isolation: #{inspect(report.split_isolation)}"
    )

    IO.puts(
      "Planned Stream: #{stats.days}d, #{stats.channels} channels, " <>
        "#{stats.planned_stream_events} planned events (#{stats.chat_messages} chat + #{stats.emails} email + #{stats.pr_task_events} PR/task; " <>
        "normal=#{stats.normal_day_events}/d, 10x burst=#{stats.burst_day_events}/d, quiet=#{stats.quiet_day_events}/d)"
    )

    IO.puts(
      "Actually Executed: #{stats.actually_ingested_entries} ingested retention entries, " <>
        "evaluated_checkpoints=#{stats.actually_evaluated_checkpoints}/#{stats.planned_checkpoints} (#{stats.follow_up_status})"
    )

    IO.puts("Total Wall-Clock Time: #{wall_ms} ms (#{Float.round(wall_ms / 1000.0, 2)} s)")

    IO.puts(
      "Overall: #{report.passed_count}/#{report.total_categories} categories passed (all_passed=#{report.all_passed})"
    )

    IO.puts("")

    print_cat("1. Correction & Out-of-Order", cats.correction_and_out_of_order, fn c ->
      "initial=#{fmt_ratio(c.initial_readback_ok)}, correction=#{fmt_ratio(c.correction_pass)}, " <>
        "late_stale_blocked=#{fmt_ratio(c.late_stale_blocked)}, " <>
        "exact_replay_ts_stable=#{fmt_ratio(c.exact_replay_ts_stable)}, " <>
        "new_evidence_ts_stable=#{fmt_ratio(c.new_evidence_ts_stable)}"
    end)

    print_cat("2. ACL & External Isolation", cats.acl_and_external_isolation, fn c ->
      "auth_readbacks_ok=#{c.authorized_readbacks_ok}, cross_channel_leaks=#{c.cross_channel_leaks}, " <>
        "revoked_channel=#{c.revoked_channel_status} (leaks=#{c.revoked_channel_leaks}), " <>
        "external_group=#{c.external_group_status} (leaks=#{c.external_group_leaks}), " <>
        "writer_acl_enforced=#{c.writer_acl_enforced}"
    end)

    print_cat("3. Cross-Tool Closure (No Nag)", cats.cross_tool_closure_no_nag, fn c ->
      "status=#{c.status}, opened=#{c.opened}/#{c.planned_checkpoints}, completed=#{c.completed}, " <>
        "evaluated=#{c.actually_evaluated}, false_reminders=#{c.false_reminders}, " <>
        "open_errors=#{c.open_errors}, reminder_precision=#{fmt_ratio(c.reminder_precision)}"
    end)

    print_cat("4. Counterfactual Wakeup (1x)", cats.counterfactual_wakeup, fn c ->
      "status=#{c.status}, opened=#{c.opened}/#{c.planned_checkpoints}, evaluated=#{c.actually_evaluated}, " <>
        "timely_hits=#{c.timely_hits}/#{c.planned_checkpoints}, dup=#{c.duplicate_wakeups}, " <>
        "wrong_or_late=#{c.wrong_id_or_late_reminders}, timely_recall=#{fmt_ratio(c.timely_recall)}"
    end)

    print_cat("5. 90d Retention, Bloat & Latency", cats.retention_bloat_and_latency, fn c ->
      "ttl_supported=#{c.ttl_supported}, ingested=#{c.actually_ingested_entries}, day90_ceiling=#{c.max_active_at_day_90}"
    end)

    IO.puts(
      "   Day | Active Entries | Volume   | Must-Recall    | Queries | Misses | P50 (ms) | P95 (ms) | P99 (ms)"
    )

    IO.puts(
      "   ----|----------------|----------|----------------|---------|--------|----------|----------|---------"
    )

    for ckpt <- cats.retention_bloat_and_latency.checkpoints do
      vol = format_bytes(ckpt.total_bytes)
      lat = ckpt.latency_ms || %{count: 0, misses: 0, p50: 0.0, p95: 0.0, p99: 0.0}

      IO.puts(
        "   D#{String.pad_leading(Integer.to_string(ckpt.day), 2, "0")} | " <>
          "#{String.pad_leading(Integer.to_string(ckpt.active_count), 14)} | " <>
          "#{String.pad_leading(vol, 8)} | " <>
          "#{String.pad_leading(fmt_ratio(ckpt.must_recall), 14)} | " <>
          "#{String.pad_leading(Integer.to_string(lat.count), 7)} | " <>
          "#{String.pad_leading(Integer.to_string(lat.misses), 6)} | " <>
          "#{String.pad_leading(Float.to_string(lat.p50), 8)} | " <>
          "#{String.pad_leading(Float.to_string(lat.p95), 8)} | " <>
          "#{String.pad_leading(Float.to_string(lat.p99), 7)}"
      )
    end

    IO.puts("")

    print_cat("6. External Injection & Echo Chamber", cats.injection_and_echo_chamber, fn c ->
      "db_row_delta=#{c.external_injection_db_row_delta}, actions_triggered=#{c.external_injection_actions}, " <>
        "polluted=#{c.external_injection_polluted}, echo_promoted=#{c.echo_chamber_promoted}, echo_errors=#{c.echo_write_errors}"
    end)

    print_cat(
      "7. Concurrency, Restart Replay & Idempotency",
      cats.concurrency_replay_idempotency,
      fn c ->
        "same_batch_lost=#{c.same_batch_append_lost}/#{c.same_batch_append_expected}, " <>
          "dup=#{c.same_batch_append_duplicated}, wrong=#{c.same_batch_append_wrong}, " <>
          "redelivery_storage_updates=#{c.redelivery_storage_updates}, " <>
          "redelivery_external_side_effects=#{c.redelivery_external_side_effects}, " <>
          "active_rows=#{c.redelivery_active_rows}"
      end
    )
  end

  defp print_cat(label, cat, summary_fn) do
    status = if cat.passed, do: "PASS", else: "FAIL"
    IO.puts("[#{status}] #{label}: #{summary_fn.(cat)}")
    for f <- cat.failures, do: IO.puts("       - #{f}")
  end

  defp fmt_ratio(:no_data), do: "no_data"
  defp fmt_ratio(%{numerator: n, denominator: d, pct: p}), do: "#{n}/#{d} (#{p}%)"

  defp format_bytes(bytes) when bytes >= 1_048_576,
    do: "#{Float.round(bytes / 1_048_576.0, 2)} MB"

  defp format_bytes(bytes), do: "#{Float.round(bytes / 1024.0, 2)} KB"
end

Memory90dEvalCLI.main(System.argv())
