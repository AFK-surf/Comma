defmodule SalixStore.TriageContextMaintenanceTest do
  use SystemsClock.Case, async: false

  import ExUnit.CaptureLog

  alias SalixStore.{
    Crypto,
    Repo,
    TriageContextMaintenance,
    TriageContextSweeper,
    TriageProductRuntime
  }

  @now ~U[2026-12-20 00:00:00.000000Z]

  setup do
    :ok = SystemsClock.manual(epoch: @now)
    on_exit(&SystemsClock.reset/0)
    Repo.query!("TRUNCATE triage_context_entries")
    :ok
  end

  test "expires stale project_fact rows by effective evidence_at_ms (45d boundary) and spares reinforced facts, decisions, follow_ups, and non-project scopes" do
    stale_ts = DateTime.add(@now, -46 * 86_400, :second)
    exact_boundary = DateTime.add(@now, -45 * 86_400, :second)
    past_boundary = DateTime.add(@now, -45 * 86_400 - 1, :second)
    fresh_ts = DateTime.add(@now, -10 * 86_400, :second)
    stale_evidence_ms = DateTime.to_unix(stale_ts, :millisecond)

    # Real reinforcement via TriageProductRuntime: created 46d ago, reinforced today
    # (updated_at stays 46d ago while evidence_at_ms advances to @now -> MUST stay active).
    {:ok, %{"entries" => [%{"entry_id" => reinforced_id}]}} =
      TriageProductRuntime.record_group_triage_context("proj-maint", "agt", "b1", [
        %{
          "kind" => "project_fact",
          "subject" => "Reinforced fact",
          "value" => "Still true",
          "confidence" => "explicit",
          "source_refs" => ["slack://T1/C1/1/1"],
          "source_attribution" => [
            %{
              "source_ref" => "slack://T1/C1/1/1",
              "actor_id" => "U1",
              "message_ts" => DateTime.to_iso8601(stale_ts),
              "ts_verified" => true
            }
          ]
        }
      ])

    Repo.query!(
      "UPDATE triage_context_entries SET inserted_at = $2, updated_at = $2 WHERE entry_id = $1",
      [reinforced_id, stale_ts]
    )

    {:ok, _} =
      TriageProductRuntime.record_group_triage_context("proj-maint", "agt", "b2", [
        %{
          "kind" => "project_fact",
          "subject" => "Reinforced fact",
          "value" => "Still true",
          "confidence" => "explicit",
          "source_refs" => ["slack://T1/C1/2/2"],
          "source_attribution" => [
            %{
              "source_ref" => "slack://T1/C1/2/2",
              "actor_id" => "U2",
              "message_ts" => DateTime.to_iso8601(@now),
              "ts_verified" => true
            }
          ]
        }
      ])

    insert_entry!("fact-exact-45d", "project_fact", "project", exact_boundary, %{})
    insert_entry!("fact-past-45d", "project_fact", "project", past_boundary, %{})

    insert_entry!("fact-stale-evidence", "project_fact", "project", fresh_ts, %{
      "evidence_at_ms" => stale_evidence_ms
    })

    insert_entry!("fact-fresh", "project_fact", "project", fresh_ts, %{
      "evidence_at_ms" => DateTime.to_unix(fresh_ts, :millisecond)
    })

    insert_entry!("decision-stale", "decision", "project", stale_ts, %{
      "evidence_at_ms" => stale_evidence_ms
    })

    insert_entry!("follow-up-stale", "follow_up", "project", stale_ts, %{},
      next_check_at: fresh_ts
    )

    insert_entry!("fact-person-stale", "project_fact", "person", stale_ts, %{})
    insert_entry!("fact-unattributed-stale", "project_fact", "unattributed", stale_ts, %{})

    assert {:ok, 2} = TriageContextMaintenance.expire_stale_project_facts(now: @now)
    # Idempotent second pass.
    assert {:ok, 0} = TriageContextMaintenance.expire_stale_project_facts(now: @now)

    rows = fetch_states()

    assert rows[reinforced_id] == {"active", nil, nil}
    assert rows["fact-exact-45d"] == {"active", nil, nil}
    assert rows["fact-past-45d"] == {"resolved", "stale_expired", @now}
    assert rows["fact-stale-evidence"] == {"resolved", "stale_expired", @now}
    assert rows["fact-fresh"] == {"active", nil, nil}
    assert rows["decision-stale"] == {"active", nil, nil}
    assert rows["follow-up-stale"] == {"active", nil, nil}
    assert rows["fact-person-stale"] == {"active", nil, nil}
    assert rows["fact-unattributed-stale"] == {"active", nil, nil}
  end

  test "skips locked rows via FOR UPDATE SKIP LOCKED and respects limit" do
    t1 = DateTime.add(@now, -60 * 86_400, :second)
    t2 = DateTime.add(t1, 60, :second)
    t3 = DateTime.add(t2, 60, :second)
    insert_entry!("fact-lock-1", "project_fact", "project", t1, %{})
    insert_entry!("fact-lock-2", "project_fact", "project", t2, %{})
    insert_entry!("fact-lock-3", "project_fact", "project", t3, %{})

    parent = SystemsRuntime.Proc.self()

    holder =
      SystemsRuntime.Proc.spawn_link(fn ->
        Repo.transaction(fn ->
          Repo.query!(
            "SELECT entry_id FROM triage_context_entries WHERE entry_id = $1 FOR UPDATE",
            ["fact-lock-1"]
          )

          SystemsRuntime.Proc.send(parent, :locked)

          receive do
            :release -> :ok
          end
        end)

        SystemsRuntime.Proc.send(parent, :released)
      end)

    # Wait for holder to acquire lock via deterministic receive on local task message.
    receive do
      :locked -> :ok
    end

    assert {:ok, 1} = TriageContextMaintenance.expire_stale_project_facts(now: @now, limit: 1)
    rows_during = fetch_states()
    assert rows_during["fact-lock-1"] == {"active", nil, nil}
    assert rows_during["fact-lock-2"] == {"resolved", "stale_expired", @now}
    assert rows_during["fact-lock-3"] == {"active", nil, nil}

    SystemsRuntime.Proc.send(holder, :release)

    receive do
      :released -> :ok
    end

    assert {:ok, 1} = TriageContextMaintenance.expire_stale_project_facts(now: @now, limit: 1)
    rows_after = fetch_states()
    assert rows_after["fact-lock-1"] == {"resolved", "stale_expired", @now}
    assert rows_after["fact-lock-3"] == {"active", nil, nil}
  end

  test "sweeper validates interval_ms, runs scheduled :sweep, and stays alive across errors" do
    stale_ts = DateTime.add(@now, -60 * 86_400, :second)
    insert_entry!("fact-scheduled", "project_fact", "project", stale_ts, %{})

    {:ok, bad_pid} = start_supervised({TriageContextSweeper, name: nil, interval_ms: 0}, id: :bad)
    assert :sys.get_state(bad_pid).interval_ms == :timer.hours(6)

    {:ok, err_pid} =
      start_supervised(
        {TriageContextSweeper, name: nil, interval_ms: 1_000, stale_days: 0},
        id: :err
      )

    {:ok, pid} =
      start_supervised(
        {TriageContextSweeper, name: nil, interval_ms: 1_000, stale_days: 45},
        id: :good
      )

    log =
      capture_log(fn ->
        SystemsClock.advance(1_000)
        :sys.get_state(err_pid)
        :sys.get_state(pid)
      end)

    assert log =~ "triage context stale cleanup failed: :invalid"
    assert Process.alive?(err_pid)

    assert fetch_states()["fact-scheduled"] ==
             {"resolved", "stale_expired", DateTime.add(@now, 1, :second)}

    # Verify next scheduled :sweep still fires after the earlier failure.
    insert_entry!("fact-scheduled-2", "project_fact", "project", stale_ts, %{})

    log2 =
      capture_log(fn ->
        SystemsClock.advance(1_000)
        :sys.get_state(err_pid)
        :sys.get_state(pid)
      end)

    assert log2 =~ "triage context stale cleanup failed: :invalid"
    assert Process.alive?(err_pid)

    assert fetch_states()["fact-scheduled-2"] ==
             {"resolved", "stale_expired", DateTime.add(@now, 2, :second)}
  end

  test "sweeper defaults to a 5 minute initial delay, logs expired counts, then sweeps every 6h" do
    stale_ts = DateTime.add(@now, -60 * 86_400, :second)
    overdue_ts = DateTime.add(@now, -20 * 86_400, :second)
    insert_entry!("fact-initial", "project_fact", "project", stale_ts, %{})
    insert_entry!("fu-initial", "follow_up", "project", stale_ts, %{}, next_check_at: overdue_ts)

    {:ok, pid} = start_supervised({TriageContextSweeper, name: nil}, id: :default_delay)
    state = :sys.get_state(pid)
    assert state.initial_delay_ms == :timer.minutes(5)
    assert state.interval_ms == :timer.hours(6)

    log =
      capture_log(fn ->
        SystemsClock.advance(:timer.minutes(5))
        :sys.get_state(pid)
      end)

    assert log =~ "triage context stale cleanup expired 1 entries"
    assert log =~ "triage context follow-up expiry expired 1 entries"
    t1 = DateTime.add(@now, 5 * 60, :second)
    assert fetch_states()["fact-initial"] == {"resolved", "stale_expired", t1}
    assert fetch_states()["fu-initial"] == {"resolved", "follow_up_expired", t1}

    empty_log =
      capture_log(fn ->
        SystemsClock.advance(:timer.hours(6))
        :sys.get_state(pid)
      end)

    refute empty_log =~ "expired"

    insert_entry!("fact-next", "project_fact", "project", stale_ts, %{})
    SystemsClock.advance(:timer.hours(6) - 1)
    :sys.get_state(pid)
    assert fetch_states()["fact-next"] == {"active", nil, nil}

    next_log =
      capture_log(fn ->
        SystemsClock.advance(1)
        :sys.get_state(pid)
      end)

    assert next_log =~ "triage context stale cleanup expired 1 entries"
    assert {"resolved", "stale_expired", _} = fetch_states()["fact-next"]
  end

  test "sweeper honors a positive initial_delay_ms and falls back for an invalid one" do
    {:ok, custom} =
      start_supervised({TriageContextSweeper, name: nil, initial_delay_ms: 2_000}, id: :custom)

    assert :sys.get_state(custom).initial_delay_ms == 2_000

    {:ok, invalid} =
      start_supervised({TriageContextSweeper, name: nil, initial_delay_ms: 0}, id: :invalid)

    assert :sys.get_state(invalid).initial_delay_ms == :timer.minutes(5)

    {:ok, short} =
      start_supervised(
        {TriageContextSweeper, name: nil, interval_ms: 1_000, initial_delay_ms: 0},
        id: :short
      )

    assert :sys.get_state(short).initial_delay_ms == 1_000

    stale_ts = DateTime.add(@now, -60 * 86_400, :second)
    insert_entry!("fact-custom-delay", "project_fact", "project", stale_ts, %{})
    stop_supervised(:invalid)
    stop_supervised(:short)

    SystemsClock.advance(1_999)
    :sys.get_state(custom)
    assert fetch_states()["fact-custom-delay"] == {"active", nil, nil}

    log =
      capture_log(fn ->
        SystemsClock.advance(1)
        :sys.get_state(custom)
      end)

    assert log =~ "triage context stale cleanup expired 1 entries"

    assert fetch_states()["fact-custom-delay"] ==
             {"resolved", "stale_expired", DateTime.add(@now, 2, :second)}
  end

  test "expire_stale_follow_ups expires 14d-overdue project follow_ups, spares boundary/future/other kinds, respects SKIP LOCKED, and runs in sweeper" do
    exact_14d = DateTime.add(@now, -14 * 86_400, :second)
    past_14d = DateTime.add(@now, -14 * 86_400 - 1, :second)
    older_20d = DateTime.add(@now, -20 * 86_400, :second)
    fresh_ts = DateTime.add(@now, -2 * 86_400, :second)
    future_ts = DateTime.add(@now, 2 * 86_400, :second)

    insert_entry!("fu-exact-14d", "follow_up", "project", fresh_ts, %{}, next_check_at: exact_14d)
    insert_entry!("fu-past-14d", "follow_up", "project", fresh_ts, %{}, next_check_at: past_14d)
    insert_entry!("fu-older-20d", "follow_up", "project", fresh_ts, %{}, next_check_at: older_20d)
    insert_entry!("fu-fresh", "follow_up", "project", fresh_ts, %{}, next_check_at: fresh_ts)
    insert_entry!("fu-future", "follow_up", "project", fresh_ts, %{}, next_check_at: future_ts)

    insert_entry!("fu-person-old", "follow_up", "person", fresh_ts, %{}, next_check_at: older_20d)
    insert_entry!("fact-fresh", "project_fact", "project", fresh_ts, %{})

    assert {:error, :invalid} = TriageContextMaintenance.expire_stale_follow_ups(stale_days: 0)
    assert {:error, :invalid} = TriageContextMaintenance.expire_stale_follow_ups(limit: 0)

    # Lock oldest row and verify FOR UPDATE SKIP LOCKED + limit: 1 expires the next oldest row.
    parent = SystemsRuntime.Proc.self()

    holder =
      SystemsRuntime.Proc.spawn_link(fn ->
        Repo.transaction(fn ->
          Repo.query!(
            "SELECT entry_id FROM triage_context_entries WHERE entry_id = $1 FOR UPDATE",
            ["fu-older-20d"]
          )

          SystemsRuntime.Proc.send(parent, :locked)

          receive do
            :release -> :ok
          end
        end)

        SystemsRuntime.Proc.send(parent, :released)
      end)

    receive do
      :locked -> :ok
    end

    assert {:ok, 1} = TriageContextMaintenance.expire_stale_follow_ups(now: @now, limit: 1)
    during = fetch_states()
    assert during["fu-older-20d"] == {"active", nil, nil}
    assert during["fu-past-14d"] == {"resolved", "follow_up_expired", @now}
    assert during["fu-exact-14d"] == {"active", nil, nil}
    assert during["fu-fresh"] == {"active", nil, nil}
    assert during["fu-future"] == {"active", nil, nil}
    assert during["fu-person-old"] == {"active", nil, nil}
    assert during["fact-fresh"] == {"active", nil, nil}

    SystemsRuntime.Proc.send(holder, :release)

    receive do
      :released -> :ok
    end

    # Error isolation 1: ONLY a sweeper with stale_days: 0 (invalid for facts) still expires overdue follow_ups.
    stale_fact_ts = DateTime.add(@now, -60 * 86_400, :second)
    insert_entry!("fact-sweep-err1", "project_fact", "project", stale_fact_ts, %{})

    {:ok, err_fact_pid} =
      start_supervised(
        {TriageContextSweeper, name: nil, interval_ms: 1_000, stale_days: 0},
        id: :err_fact_only
      )

    log1 =
      capture_log(fn ->
        SystemsClock.advance(1_000)
        :sys.get_state(err_fact_pid)
      end)

    assert log1 =~ "triage context stale cleanup failed: :invalid"
    assert Process.alive?(err_fact_pid)
    stop_supervised(:err_fact_only)

    t1 = DateTime.add(@now, 1, :second)
    after_err1 = fetch_states()
    assert after_err1["fact-sweep-err1"] == {"active", nil, nil}
    assert after_err1["fu-older-20d"] == {"resolved", "follow_up_expired", t1}
    assert after_err1["fu-exact-14d"] == {"resolved", "follow_up_expired", t1}
    assert after_err1["fu-fresh"] == {"active", nil, nil}
    assert after_err1["fu-future"] == {"active", nil, nil}

    # Error isolation 2: ONLY a sweeper with follow_up_stale_days: 0 (invalid for follow_ups) still expires stale project_facts.
    insert_entry!("fu-sweep-err2", "follow_up", "project", fresh_ts, %{},
      next_check_at: older_20d
    )

    {:ok, err_fu_pid} =
      start_supervised(
        {TriageContextSweeper, name: nil, interval_ms: 1_000, follow_up_stale_days: 0},
        id: :err_fu_only
      )

    log2 =
      capture_log(fn ->
        SystemsClock.advance(1_000)
        :sys.get_state(err_fu_pid)
      end)

    assert log2 =~ "triage context follow-up expiry failed: :invalid"
    assert Process.alive?(err_fu_pid)

    t2 = DateTime.add(@now, 2, :second)
    after_err2 = fetch_states()
    assert after_err2["fact-sweep-err1"] == {"resolved", "stale_expired", t2}
    assert after_err2["fu-sweep-err2"] == {"active", nil, nil}
    assert after_err2["fu-fresh"] == {"active", nil, nil}
    assert after_err2["fu-future"] == {"active", nil, nil}
  end

  defp insert_entry!(entry_id, kind, scope, updated_at, extra_payload, opts \\ []) do
    subject_key = Crypto.hex(["maint-subj", entry_id])
    value_key = Crypto.hex(["maint-val", entry_id])
    evidence_key = Crypto.hex(["maint-ev", entry_id])
    next_check_at = Keyword.get(opts, :next_check_at)

    payload =
      Map.merge(
        %{
          "subject" => "Subject #{entry_id}",
          "value" => "Value #{entry_id}",
          "knowledge_scope" => scope,
          "confidence" => "explicit",
          "source_refs" => ["slack://T1/C1/1/1"]
        },
        extra_payload
      )

    Repo.query!(
      """
      INSERT INTO triage_context_entries
        (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key, state, payload, next_check_at, inserted_at, updated_at)
      VALUES ($1, 'proj-maint', 'agt', $2, $3, $4, $5, 'active', $6, $7, $8, $8)
      """,
      [entry_id, kind, subject_key, value_key, evidence_key, payload, next_check_at, updated_at]
    )
  end

  defp fetch_states do
    %{rows: rows} =
      Repo.query!(
        "SELECT entry_id, state, payload->>'resolved_reason', resolved_at FROM triage_context_entries"
      )

    Map.new(rows, fn [id, state, reason, resolved_at] -> {id, {state, reason, resolved_at}} end)
  end
end
