defmodule SalixStore.ChannelIsolationRevocationTest do
  use SystemsClock.Case, async: false

  alias SalixStore.{
    ChannelContextBackfill,
    CutoverMarkers,
    GroupTriage,
    Repo,
    SlackGroupTriage,
    TriageProductRuntime
  }

  setup do
    :ok =
      CutoverMarkers.record("channel_context_table_v1", %{
        "phase" => "complete",
        "failed" => 0,
        "backfill_complete" => true,
        "families_completed" => ["lark_suite", "slack"]
      })

    on_exit(fn ->
      Repo.query!(
        "DELETE FROM triage_channel_context_entries WHERE project_id LIKE 'ch-iso-%' OR tenant_id LIKE 'ch-iso-%'"
      )

      Repo.query!("DELETE FROM triage_context_entries WHERE project_id LIKE 'ch-iso-%'")
      Repo.query!("DELETE FROM lark_suite_triage_batches WHERE tenant_id LIKE 'ch-iso-%'")
      Repo.query!("DELETE FROM lark_suite_triage_chats WHERE tenant_id LIKE 'ch-iso-%'")
      Repo.query!("DELETE FROM lark_suite_triage_sources WHERE tenant_id LIKE 'ch-iso-%'")
      Repo.query!("DELETE FROM slack_group_triage_batches WHERE tenant_id LIKE 'ch-iso-%'")
      Repo.query!("DELETE FROM slack_group_triage_chats WHERE tenant_id LIKE 'ch-iso-%'")
      Repo.query!("DELETE FROM slack_group_triage_sources WHERE tenant_id LIKE 'ch-iso-%'")

      Repo.query!(
        "DELETE FROM salix_cutover_markers WHERE name IN ('channel_context_protocol_v1', 'channel_context_table_v1')"
      )
    end)

    :ok
  end

  defp uid(prefix), do: "#{prefix}-#{SystemsRuntime.Proc.unique_integer([:positive])}"

  defp candidate(subject, value, source_ref, ts_ms, extra \\ %{}) do
    Map.merge(
      %{
        "kind" => "decision",
        "subject" => subject,
        "value" => value,
        "confidence" => "explicit",
        "source_refs" => [source_ref],
        "source_attribution" => [
          %{
            "source_ref" => source_ref,
            "actor_id" => "slack:U1",
            "message_ts" => ts_ms,
            "ts_verified" => true
          }
        ]
      },
      extra
    )
  end

  defp binding(tenant_id, provider, connect_id, chat_id, gen) do
    %{
      tenant_id: tenant_id,
      provider: provider,
      connect_id: connect_id,
      chat_id: chat_id,
      channel_key: "#{provider}:#{chat_id}",
      authority_generation: gen
    }
  end

  defp raw_entry(project_id, entry_id) do
    %{rows: [[state, payload, resolved_at]]} =
      Repo.query!(
        "SELECT state, payload, resolved_at FROM triage_channel_context_entries WHERE project_id = $1 AND entry_id = $2",
        [project_id, entry_id]
      )

    %{state: state, payload: payload, resolved_at: resolved_at}
  end

  defp wait_for_pg_blocker(waiter_pid, blocker_pid, lock_type, remaining_iters)
       when remaining_iters > 0 do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT 1
        FROM pg_locks l
        WHERE l.pid = $1
          AND NOT l.granted
          AND l.locktype = $2
          AND $3 = ANY(pg_blocking_pids($1))
        LIMIT 1
        """,
        [waiter_pid, lock_type, blocker_pid]
      )

    case rows do
      [[1]] -> :blocked
      [] -> wait_for_pg_blocker(waiter_pid, blocker_pid, lock_type, remaining_iters - 1)
    end
  end

  defp wait_for_pg_blocker(_waiter_pid, _blocker_pid, _lock_type, 0), do: :not_blocked

  test "same-project two channels: same (kind, subject) isolation, reinforcement, unilateral supersede, unilateral revoke, 3 read paths, and legacy shadowing" do
    tenant = uid("ch-iso-ten")
    proj = uid("ch-iso-proj")
    conn = uid("con")
    t0 = ~U[2026-01-01 00:00:00.000000Z]
    t0_ms = DateTime.to_unix(t0, :millisecond)

    assert {:ok, _} =
             SlackGroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 group_id: "grp-1",
                 router_agent_id: "router-1",
                 enabled: true,
                 knowledge_project_id: proj
               },
               now: t0
             )

    assert {:ok, c_a} =
             SlackGroupTriage.add_or_enable_chat(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 group_id: "grp-1",
                 chat_id: "C_ALPHA",
                 chat_name: "alpha",
                 knowledge_project_id: proj
               },
               now: t0
             )

    assert {:ok, c_b} =
             SlackGroupTriage.add_or_enable_chat(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 group_id: "grp-1",
                 chat_id: "C_BETA",
                 chat_name: "beta",
                 knowledge_project_id: proj
               },
               now: t0
             )

    assert c_a.authority_generation == 1
    assert c_b.authority_generation == 1

    bind_a = binding(tenant, "slack", conn, "C_ALPHA", c_a.authority_generation)
    bind_b = binding(tenant, "slack", conn, "C_BETA", c_b.authority_generation)

    # Seed a legacy project row (no channel_key, no explicit visibility="project")
    # and an explicit project-visible row (visibility="project").
    assert {:ok, %{"entries" => [%{"entry_id" => legacy_id}]}} =
             TriageProductRuntime.record_group_triage_context(proj, "agent-1", "legacy-1", [
               candidate("发布窗口", "旧全局窗口周五", "slack://old/C0/m0", t0_ms + 1_000)
             ])

    assert {:ok, %{"entries" => [%{"entry_id" => explicit_proj_id}]}} =
             TriageProductRuntime.record_group_triage_context(proj, "agent-1", "explicit-proj", [
               candidate("合规策略", "全项目公开策略", "slack://old/C0/m1", t0_ms + 1_000)
             ])

    Repo.query!(
      "UPDATE triage_context_entries SET payload = payload || '{\"visibility\":\"project\"}'::jsonb WHERE entry_id = $1",
      [explicit_proj_id]
    )

    # Two channels write different values for the exact same (kind, subject) "发布窗口"
    assert {:ok, %{"entries" => [%{"entry_id" => id_a1, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "agent-1",
               "b-a1",
               [candidate("发布窗口", "Alpha周二发版", "slack://T/C_ALPHA/1", t0_ms + 10_000)],
               channel: bind_a
             )

    assert {:ok, %{"entries" => [%{"entry_id" => id_b1, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "agent-1",
               "b-b1",
               [candidate("发布窗口", "Beta周四发版", "slack://T/C_BETA/1", t0_ms + 10_000)],
               channel: bind_b
             )

    # Channel A also writes same subject as explicit_proj_id -> must NOT shadow visibility="project"
    assert {:ok, %{"entries" => [%{"entry_id" => id_a_comp, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "agent-1",
               "b-ac",
               [candidate("合规策略", "Alpha补充策略", "slack://T/C_ALPHA/2", t0_ms + 12_000)],
               channel: bind_a
             )

    # Same-value reinforcement in channel A (zero collision with B)
    assert {:ok, %{"entries" => [%{"entry_id" => ^id_a1, "disposition" => "reinforced"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "agent-1",
               "b-a2",
               [candidate("发布窗口", "Alpha周二发版", "slack://T/C_ALPHA/3", t0_ms + 15_000)],
               channel: bind_a
             )

    # Unilateral supersede in channel A -> channel B untouched
    assert {:ok, %{"entries" => [%{"entry_id" => id_a2, "disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "agent-1",
               "b-a3",
               [candidate("发布窗口", "Alpha改为周三发版", "slack://T/C_ALPHA/4", t0_ms + 20_000)],
               channel: bind_a
             )

    # Verify all 3 main read paths:
    # (1) channel == nil (general project read) excludes ALL channel rows
    for read_opts <- [
          [entry_ids: [id_a2, id_b1, legacy_id, explicit_proj_id]],
          [limit: 50],
          [query: "发布窗口"]
        ] do
      assert {:ok, rows} = TriageProductRuntime.list_active_context(proj, read_opts)
      ids = Enum.map(rows, & &1.entry_id)
      refute id_a2 in ids
      refute id_b1 in ids
      refute id_a_comp in ids
      assert legacy_id in ids
    end

    # (2) Channel A read sees A's row, NOT B's row, shadows legacy_id, preserves explicit_proj_id
    for read_opts <- [
          [channel: bind_a, entry_ids: [id_a2, id_b1, legacy_id, explicit_proj_id, id_a_comp]],
          [channel: bind_a, limit: 50],
          [channel: bind_a, query: "发布窗口"]
        ] do
      assert {:ok, rows} = TriageProductRuntime.list_active_context(proj, read_opts)
      ids = Enum.map(rows, & &1.entry_id)
      assert id_a2 in ids
      refute id_b1 in ids
      refute legacy_id in ids
    end

    # Explicit visibility="project" row is NOT shadowed even when channel A has same subject
    assert {:ok, comp_rows} =
             TriageProductRuntime.list_active_context(proj, channel: bind_a, query: "合规策略")

    comp_ids = Enum.map(comp_rows, & &1.entry_id)
    assert explicit_proj_id in comp_ids
    assert id_a_comp in comp_ids

    # Unilateral revoke of Channel A: A's active rows become state='resolved' with
    # resolved_reason='source_authority_stale' (projected as :stopped), preserving
    # source_attribution/source_refs; Channel B's active raw row is completely untouched!
    t1 = ~U[2026-01-01 01:00:00.000000Z]

    assert {:ok, paused_a} =
             SlackGroupTriage.set_chat_enabled(tenant, "slack", conn, "C_ALPHA", false, now: t1)

    assert paused_a.enabled == false

    raw_a = raw_entry(proj, id_a2)
    assert raw_a.state == "resolved"
    assert raw_a.resolved_at != nil
    assert raw_a.payload["resolved_reason"] == "source_authority_stale"
    assert raw_a.payload["source_refs"] == ["slack://T/C_ALPHA/4"]
    assert length(raw_a.payload["source_attribution"]) == 1

    # Public list_context returns [] for channel rows (dedicated table is never exposed on list_context/2)
    assert {:ok, []} = TriageProductRuntime.list_context(proj, entry_id: id_a2)

    # Channel B raw row untouched & still readable on all 3 paths
    raw_b = raw_entry(proj, id_b1)
    assert raw_b.state == "active"

    assert {:ok, rows_b} =
             TriageProductRuntime.list_active_context(proj, channel: bind_b, query: "发布窗口")

    assert Enum.map(rows_b, & &1.entry_id) == [id_b1]

    # Revoked channel A returns [] on all 3 read paths (fail-closed)
    assert {:ok, []} =
             TriageProductRuntime.list_active_context(proj, channel: bind_a, query: "发布窗口")

    assert {:ok, []} = TriageProductRuntime.list_active_context(proj, channel: bind_a, limit: 50)

    assert {:ok, []} =
             TriageProductRuntime.list_active_context(proj,
               channel: bind_a,
               entry_ids: [id_a2, legacy_id]
             )
  end

  test "lifecycle transitions: pause/resume idempotency, A<->B takeover, historical retire, and empty-row tombstone" do
    tenant = uid("ch-iso-ten")
    proj_a = uid("ch-iso-proj-a")
    proj_b = uid("ch-iso-proj-b")
    conn_a = uid("con-a")
    conn_b = uid("con-b")
    t0 = ~U[2026-01-02 00:00:00.000000Z]
    t0_ms = DateTime.to_unix(t0, :millisecond)

    # Configured-disabled source leaves knowledge_project_id=NULL / authority_generation=0
    assert {:ok, _} =
             GroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "feishu",
                 connect_id: conn_a,
                 group_id: "grp-a",
                 router_agent_id: "r-a",
                 enabled: false
               },
               now: t0
             )

    assert {:ok, disabled_chat} =
             GroupTriage.add_or_enable_chat(
               %{
                 tenant_id: tenant,
                 provider: "feishu",
                 connect_id: conn_a,
                 group_id: "grp-a",
                 chat_id: "oc_shared",
                 chat_name: "shared",
                 knowledge_project_id: proj_a
               },
               now: t0
             )

    assert disabled_chat.knowledge_project_id == nil
    assert disabled_chat.authority_generation == 0

    # Enable source A -> chat gets proj_a and gen 1; idempotent retry stays gen 1!
    t1 = ~U[2026-01-02 01:00:00.000000Z]

    assert {:ok, _} =
             GroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "feishu",
                 connect_id: conn_a,
                 group_id: "grp-a",
                 router_agent_id: "r-a",
                 enabled: true,
                 knowledge_project_id: proj_a
               },
               now: t1
             )

    assert {:ok, %{chat: ch1}} =
             GroupTriage.active_source_for_chat(tenant, "feishu", conn_a, "oc_shared")

    assert ch1.knowledge_project_id == proj_a
    assert ch1.authority_generation == 1

    # Same-state retry never rotates generation
    assert {:ok, _} =
             GroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "feishu",
                 connect_id: conn_a,
                 group_id: "grp-a",
                 router_agent_id: "r-a",
                 enabled: true,
                 knowledge_project_id: proj_a
               },
               now: t1
             )

    assert {:ok, %{chat: ch1_again}} =
             GroupTriage.active_source_for_chat(tenant, "feishu", conn_a, "oc_shared")

    assert ch1_again.authority_generation == 1

    # Write entry under A (gen 1)
    assert {:ok, %{"entries" => [%{"entry_id" => id_a, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj_a,
               "agent-a",
               "b-a",
               [candidate("值班表", "A组值班", "feishu://#{conn_a}/oc_shared/1", t0_ms + 7_200_000)],
               channel: binding(tenant, "feishu", conn_a, "oc_shared", 1)
             )

    # Pause source A -> stops A's active entry, then source B takes over oc_shared!
    t2 = ~U[2026-01-02 02:00:00.000000Z]

    assert {:ok, _} =
             GroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "feishu",
                 connect_id: conn_a,
                 group_id: "grp-a",
                 router_agent_id: "r-a",
                 enabled: false
               },
               now: t2
             )

    assert raw_entry(proj_a, id_a).state == "resolved"

    assert {:ok, _} =
             GroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "feishu",
                 connect_id: conn_b,
                 group_id: "grp-b",
                 router_agent_id: "r-b",
                 enabled: true,
                 knowledge_project_id: proj_b
               },
               now: t2
             )

    assert {:ok, ch_b} =
             GroupTriage.add_or_enable_chat(
               %{
                 tenant_id: tenant,
                 provider: "feishu",
                 connect_id: conn_b,
                 group_id: "grp-b",
                 chat_id: "oc_shared",
                 chat_name: "shared",
                 knowledge_project_id: proj_b
               },
               now: t2
             )

    assert ch_b.knowledge_project_id == proj_b
    assert ch_b.authority_generation == 1

    # Write entry under B, then retire B -> stops B's entries and blocks resurrection
    assert {:ok, %{"entries" => [%{"entry_id" => id_b, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj_b,
               "agent-b",
               "b-b",
               [candidate("值班表", "B组值班", "feishu://#{conn_b}/oc_shared/1", t0_ms + 10_000_000)],
               channel: binding(tenant, "feishu", conn_b, "oc_shared", 1)
             )

    t3 = ~U[2026-01-02 03:00:00.000000Z]
    assert :ok = GroupTriage.retire_source(tenant, "feishu", conn_b, group_id: "grp-b", now: t3)
    assert raw_entry(proj_b, id_b).state == "resolved"

    assert {:error, :source_retired} =
             GroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "feishu",
                 connect_id: conn_b,
                 group_id: "grp-b",
                 router_agent_id: "r-b",
                 enabled: true
               },
               now: t3
             )

    # Empty-row tombstone: retiring a connect with NO prior source row still blocks late upsert/add/set
    ghost_conn = uid("con-ghost")

    assert :ok =
             GroupTriage.retire_source(tenant, "feishu", ghost_conn, group_id: "grp-g", now: t3)

    assert {:error, :source_retired} =
             GroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "feishu",
                 connect_id: ghost_conn,
                 group_id: "grp-g",
                 router_agent_id: "r-g",
                 enabled: true
               },
               now: t3
             )

    assert {:error, :source_retired} =
             GroupTriage.add_or_enable_chat(
               %{
                 tenant_id: tenant,
                 provider: "feishu",
                 connect_id: ghost_conn,
                 group_id: "grp-g",
                 chat_id: "oc_ghost",
                 chat_name: "ghost",
                 knowledge_project_id: proj_a
               },
               now: t3
             )
  end

  test "real 2-connection Postgres barrier: in-flight gen=1 write blocks on revoke tx and fails closed; paused-window evidence rejected after re-enable gen=2" do
    tenant = uid("ch-iso-ten")
    proj = uid("ch-iso-proj")
    conn = uid("con")
    t0 = ~U[2026-01-03 00:00:00.000000Z]
    t0_ms = DateTime.to_unix(t0, :millisecond)

    assert {:ok, _} =
             SlackGroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 group_id: "grp-1",
                 router_agent_id: "r-1",
                 enabled: true,
                 knowledge_project_id: proj
               },
               now: t0
             )

    assert {:ok, ch1} =
             SlackGroupTriage.add_or_enable_chat(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 group_id: "grp-1",
                 chat_id: "C_RACE",
                 chat_name: "race",
                 knowledge_project_id: proj
               },
               now: t0
             )

    snap_gen1 = binding(tenant, "slack", conn, "C_RACE", ch1.authority_generation)
    parent = self()
    t1 = ~U[2026-01-03 01:00:00.000000Z]

    # Connection 1 runs real set_chat_enabled(false) inside an outer transaction and holds locks across barrier
    t_revoke =
      Task.async(fn ->
        Repo.transaction(fn ->
          %{rows: [[pg_pid]]} = Repo.query!("SELECT pg_backend_pid()")

          {:ok, _} =
            SlackGroupTriage.set_chat_enabled(tenant, "slack", conn, "C_RACE", false, now: t1)

          send(parent, {:revoke_locked, pg_pid})
          receive do: (:release_revoke -> :ok)
          pg_pid
        end)
      end)

    try do
      revoke_pg_pid = receive do: ({:revoke_locked, pid} -> pid)

      # Connection 2 attempts concurrent channel write with gen=1 -> genuinely blocks on PG row lock (FOR SHARE vs FOR UPDATE)
      t_write =
        Task.async(fn ->
          Repo.checkout(fn ->
            %{rows: [[pg_pid]]} = Repo.query!("SELECT pg_backend_pid()")
            send(parent, {:write_started, pg_pid})

            res =
              TriageProductRuntime.record_group_triage_context(
                proj,
                "agent-1",
                "b-race",
                [candidate("竞态主题", "旧快照写入", "slack://T/C_RACE/1", t0_ms + 50_000)],
                channel: snap_gen1
              )

            {pg_pid, res}
          end)
        end)

      write_pg_pid = receive do: ({:write_started, pid} -> pid)
      assert revoke_pg_pid != write_pg_pid
      assert :blocked == wait_for_pg_blocker(write_pg_pid, revoke_pg_pid, "transactionid", 2_000)

      send(t_revoke.pid, :release_revoke)
      assert {:ok, ^revoke_pg_pid} = Task.await(t_revoke, :infinity)
      assert {^write_pg_pid, {:error, :authority_stale}} = Task.await(t_write, :infinity)
    after
      send(t_revoke.pid, :release_revoke)
    end

    # Re-enable chat -> gen=2, min_evidence_at_ms = t2
    t2 = ~U[2026-01-03 02:00:00.000000Z]
    t2_ms = DateTime.to_unix(t2, :millisecond)

    assert {:ok, ch2} =
             SlackGroupTriage.set_chat_enabled(tenant, "slack", conn, "C_RACE", true,
               knowledge_project_id: proj,
               now: t2
             )

    assert ch2.authority_generation == 2
    assert ch2.min_evidence_at_ms == t2_ms

    # Old gen=1 snapshot is still rejected
    assert {:error, :authority_stale} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "agent-1",
               "b-old-gen",
               [candidate("竞态主题", "旧gen", "slack://T/C_RACE/2", t2_ms + 1_000)],
               channel: snap_gen1
             )

    # New gen=2 snapshot with paused-window evidence (ts <= min_evidence_at_ms) is rejected as stale_ignored
    snap_gen2 = binding(tenant, "slack", conn, "C_RACE", 2)

    assert {:ok, %{"active_count" => 0, "entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "agent-1",
               "b-paused-ev",
               [candidate("竞态主题", "暂停期证据", "slack://T/C_RACE/3", t2_ms)],
               channel: snap_gen2
             )

    # New gen=2 snapshot with post-resume evidence (ts > min_evidence_at_ms) succeeds
    assert {:ok, %{"active_count" => 1, "entries" => [%{"disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "agent-1",
               "b-fresh-ev",
               [candidate("竞态主题", "恢复后新证据", "slack://T/C_RACE/4", t2_ms + 1_000)],
               channel: snap_gen2
             )
  end

  test "full-binding monotonic backfill: gen=7 -> :none stays 7 (closed) -> rebind increments 7->8; :unavailable fails closed" do
    tenant = uid("ch-iso-ten")
    proj = uid("ch-iso-proj")
    conn = uid("con")
    t0 = ~U[2026-01-04 00:00:00.000000Z]
    cutover_ms = DateTime.to_unix(~U[2026-01-04 05:00:00.000000Z], :millisecond)

    assert {:ok, _} =
             SlackGroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 group_id: "grp-bf",
                 router_agent_id: "r-bf",
                 enabled: true,
                 knowledge_project_id: proj
               },
               now: t0
             )

    assert {:ok, _} =
             SlackGroupTriage.add_or_enable_chat(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 group_id: "grp-bf",
                 chat_id: "C_BF",
                 chat_name: "bf",
                 knowledge_project_id: proj
               },
               now: t0
             )

    # Simulate pre-existing gen=7 row
    Repo.query!(
      "UPDATE slack_group_triage_chats SET authority_generation = 7, min_evidence_at_ms = 100 WHERE tenant_id = $1 AND connect_id = $2 AND chat_id = 'C_BF'",
      [tenant, conn]
    )

    # 1. Backfill with same project keeps gen=7 unchanged and advances min_evidence_at_ms to cutover_ms
    assert {:ok, %{processed: processed}} =
             SlackGroupTriage.reconcile_channel_authorities(
               fn t, _g -> if t == tenant, do: {:ok, proj}, else: :none end,
               cutover_ms
             )

    assert processed >= 1

    assert {:ok, %{chat: ch}} =
             SlackGroupTriage.active_source_for_chat(tenant, "slack", conn, "C_BF")

    assert ch.authority_generation == 7
    assert ch.knowledge_project_id == proj
    assert ch.min_evidence_at_ms == cutover_ms

    # 2. Backfill returning :unavailable fails closed without changing state
    assert {:error, :unavailable} =
             SlackGroupTriage.reconcile_channel_authorities(
               fn t, _g -> if t == tenant, do: {:error, :unavailable}, else: :none end,
               cutover_ms + 1_000
             )

    # 3. Backfill returning :none clears knowledge_project_id=NULL while KEEPING gen=7 (retry stays 7)
    assert {:ok, _} =
             SlackGroupTriage.reconcile_channel_authorities(
               fn _t, _g -> :none end,
               cutover_ms
             )

    assert {:ok, %{chat: ch_none}} =
             SlackGroupTriage.active_source_for_chat(tenant, "slack", conn, "C_BF")

    assert ch_none.knowledge_project_id == nil
    assert ch_none.authority_generation == 7

    assert {:ok, _} =
             SlackGroupTriage.reconcile_channel_authorities(
               fn _t, _g -> :none end,
               cutover_ms
             )

    assert {:ok, %{chat: ch_none2}} =
             SlackGroupTriage.active_source_for_chat(tenant, "slack", conn, "C_BF")

    assert ch_none2.authority_generation == 7

    # 4. Re-bind same project increments 7 -> 8; retry stays 8!
    assert {:ok, _} =
             SlackGroupTriage.reconcile_channel_authorities(
               fn t, _g -> if t == tenant, do: {:ok, proj}, else: :none end,
               cutover_ms
             )

    assert {:ok, %{chat: ch_rebind}} =
             SlackGroupTriage.active_source_for_chat(tenant, "slack", conn, "C_BF")

    assert ch_rebind.knowledge_project_id == proj
    assert ch_rebind.authority_generation == 8

    assert {:ok, _} =
             SlackGroupTriage.reconcile_channel_authorities(
               fn t, _g -> if t == tenant, do: {:ok, proj}, else: :none end,
               cutover_ms
             )

    assert {:ok, %{chat: ch_rebind2}} =
             SlackGroupTriage.active_source_for_chat(tenant, "slack", conn, "C_BF")

    assert ch_rebind2.authority_generation == 8
  end

  test "CutoverMarkers.lock_monotonic_floor/3 atomically locks channel_context_protocol_v1 and never lowers floor" do
    Repo.query!(
      "DELETE FROM salix_cutover_markers WHERE name = 'channel_context_protocol_v1'",
      []
    )

    assert {:ok, 1} =
             CutoverMarkers.lock_monotonic_floor("channel_context_protocol_v1", 1, %{
               "backfill_complete" => true,
               "backfill_cutover_at_ms" => 1_700_000_000_000
             })

    assert %{"phase" => "locked", "min_protocol_version" => 1, "backfill_complete" => true} =
             CutoverMarkers.get("channel_context_protocol_v1")

    # Monotonic: raising to 2 succeeds, attempting to lower to 1 keeps 2
    assert {:ok, 2} = CutoverMarkers.lock_monotonic_floor("channel_context_protocol_v1", 2, %{})
    assert {:ok, 2} = CutoverMarkers.lock_monotonic_floor("channel_context_protocol_v1", 1, %{})

    assert %{"phase" => "locked", "min_protocol_version" => 2, "backfill_complete" => true} =
             CutoverMarkers.get("channel_context_protocol_v1")
  end

  test "P1-3 dual-connection lock-wait watermark: clock read AFTER FOR UPDATE rejects paused-window t2 evidence" do
    tenant = uid("ch-iso-ten")
    proj = uid("ch-iso-proj")
    conn = uid("con")
    t0 = ~U[2026-01-05 00:00:00.000000Z]
    t1_ms = DateTime.to_unix(~U[2026-01-05 01:00:00.000000Z], :millisecond)
    t2_ms = DateTime.to_unix(~U[2026-01-05 02:00:00.000000Z], :millisecond)
    t3_ms = DateTime.to_unix(~U[2026-01-05 03:00:00.000000Z], :millisecond)

    assert {:ok, _} =
             SlackGroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 group_id: "grp-lw",
                 router_agent_id: "r-lw",
                 enabled: true,
                 knowledge_project_id: proj
               },
               now: t0
             )

    assert {:ok, _} =
             SlackGroupTriage.add_or_enable_chat(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 group_id: "grp-lw",
                 chat_id: "C_LW",
                 chat_name: "lw",
                 knowledge_project_id: proj
               },
               now: t0
             )

    # Pause at t1
    assert {:ok, _} =
             SlackGroupTriage.set_chat_enabled(tenant, "slack", conn, "C_LW", false,
               now: DateTime.from_unix!(t1_ms, :millisecond)
             )

    clock_ref = :atomics.new(1, signed: true)
    :atomics.put(clock_ref, 1, t1_ms)

    parent = self()

    # Tx A holds FOR SHARE on the chat row from t1 until parent advances clock to t3 and releases
    holder =
      Task.async(fn ->
        Repo.checkout(fn ->
          %{rows: [[pg_pid]]} = Repo.query!("SELECT pg_backend_pid()")
          Repo.query!("BEGIN", [])

          Repo.query!(
            "SELECT chat_id FROM slack_group_triage_chats WHERE tenant_id = $1 AND provider = 'slack' AND connect_id = $2 AND chat_id = 'C_LW' FOR SHARE",
            [tenant, conn]
          )

          send(parent, {:share_lock_held, pg_pid})
          receive do: (:release_share_lock -> :ok)
          Repo.query!("COMMIT", [])
          pg_pid
        end)
      end)

    resumed_chat =
      try do
        holder_pg_pid = receive do: ({:share_lock_held, pid} -> pid)

        # Tx B starts admin resume at t1, blocks on FOR UPDATE waiting for holder
        resumer =
          Task.async(fn ->
            Repo.checkout(fn ->
              %{rows: [[pg_pid]]} = Repo.query!("SELECT pg_backend_pid()")
              send(parent, {:resumer_started, pg_pid})

              res =
                SlackGroupTriage.set_chat_enabled(tenant, "slack", conn, "C_LW", true,
                  knowledge_project_id: proj,
                  now: fn -> DateTime.from_unix!(:atomics.get(clock_ref, 1), :millisecond) end
                )

              {pg_pid, res}
            end)
          end)

        resumer_pg_pid = receive do: ({:resumer_started, pid} -> pid)
        assert holder_pg_pid != resumer_pg_pid

        assert :blocked ==
                 wait_for_pg_blocker(resumer_pg_pid, holder_pg_pid, "transactionid", 2_000)

        # Clock advances to t3 while admin is waiting for FOR UPDATE; then release holder
        :atomics.put(clock_ref, 1, t3_ms)
        send(holder.pid, :release_share_lock)

        assert ^holder_pg_pid = Task.await(holder, :infinity)
        assert {^resumer_pg_pid, {:ok, chat}} = Task.await(resumer, :infinity)
        chat
      after
        send(holder.pid, :release_share_lock)
      end

    # Watermark MUST reflect post-lock clock t3_ms (not pre-lock t1_ms)
    assert resumed_chat.authority_generation == 2
    assert resumed_chat.min_evidence_at_ms == t3_ms

    snap_gen2 = binding(tenant, "slack", conn, "C_LW", 2)

    # Paused-window evidence at t2 (t1 < t2 < t3) MUST be rejected as stale_ignored
    assert {:ok, %{"active_count" => 0, "entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "agent-1",
               "b-lw-t2",
               [candidate("锁等待主题", "暂停期t2证据", "slack://T/C_LW/t2", t2_ms)],
               channel: snap_gen2
             )

    # Fresh evidence after t3 succeeds
    assert {:ok, %{"active_count" => 1, "entries" => [%{"disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "agent-1",
               "b-lw-t4",
               [candidate("锁等待主题", "恢复后t4证据", "slack://T/C_LW/t4", t3_ms + 1_000)],
               channel: snap_gen2
             )
  end

  test "P1-5 paginated resumable backfill deduplicates resolve_project_fn per (tenant_id, group_id) within each page" do
    tenant = uid("ch-iso-page-ten")
    proj1 = uid("ch-iso-page-p1")
    proj2 = uid("ch-iso-page-p2")
    conn1 = uid("con-p1")
    conn2 = uid("con-p2")
    t0 = ~U[2026-01-06 00:00:00.000000Z]
    cutover_ms = DateTime.to_unix(~U[2026-01-06 06:00:00.000000Z], :millisecond)

    for {conn, grp, chats} <- [
          {conn1, "grp-page-1", ["C_P1", "C_P2", "C_P3"]},
          {conn2, "grp-page-2", ["C_P4", "C_P5"]}
        ] do
      assert {:ok, _} =
               SlackGroupTriage.upsert_source(
                 %{
                   tenant_id: tenant,
                   provider: "slack",
                   connect_id: conn,
                   group_id: grp,
                   router_agent_id: "r-#{grp}",
                   enabled: true
                 },
                 now: t0
               )

      for ch <- chats do
        assert {:ok, _} =
                 SlackGroupTriage.add_or_enable_chat(
                   %{
                     tenant_id: tenant,
                     provider: "slack",
                     connect_id: conn,
                     group_id: grp,
                     chat_id: ch,
                     chat_name: ch
                   },
                   now: t0
                 )
      end
    end

    # Page size 2 across 5 chats verifies strict keyset cursor continuity (no skips, no duplicates)
    # AND per-page {tenant_id, group_id} lookup deduplication.
    calls = :atomics.new(1, signed: true)

    resolve_fn = fn t, g ->
      if t == tenant do
        :atomics.add(calls, 1, 1)

        case g do
          "grp-page-1" -> {:ok, proj1}
          "grp-page-2" -> {:ok, proj2}
          _ -> :none
        end
      else
        :none
      end
    end

    page_results =
      Stream.unfold(:start, fn
        :done ->
          nil

        cursor ->
          c = if(cursor == :start, do: nil, else: cursor)

          {:ok, %{processed: count, next_cursor: next}} =
            SlackGroupTriage.reconcile_channel_authorities_page(
              resolve_fn,
              cutover_ms,
              c,
              page_size: 2
            )

          {{count, next}, if(is_nil(next), do: :done, else: next)}
      end)
      |> Enum.to_list()

    pages = length(page_results)
    total_processed = Enum.reduce(page_results, 0, fn {count, _}, acc -> acc + count end)
    cursors = page_results |> Enum.map(&elem(&1, 1)) |> Enum.reject(&is_nil/1)

    assert pages >= 3
    assert total_processed >= 5
    # Cursors strictly advance with zero duplicates
    assert cursors == Enum.uniq(cursors)

    assert cursors ==
             Enum.sort_by(
               cursors,
               &{&1["tenant_id"], &1["provider"], &1["chat_id"], &1["connect_id"]}
             )

    # Deduplication within pages means strictly fewer lookups than total chats (<= 4 vs 5)
    assert :atomics.get(calls, 1) <= 4

    for {conn, ch, expected_proj} <- [
          {conn1, "C_P1", proj1},
          {conn1, "C_P2", proj1},
          {conn1, "C_P3", proj1},
          {conn2, "C_P4", proj2},
          {conn2, "C_P5", proj2}
        ] do
      assert {:ok, %{chat: row}} =
               SlackGroupTriage.active_source_for_chat(tenant, "slack", conn, ch)

      assert row.knowledge_project_id == expected_proj
      assert row.authority_generation >= 1
      assert row.min_evidence_at_ms >= cutover_ms
    end
  end

  test "P2 bidirectional concurrent takeover (A <-> B) completes without deadlock and keeps single active owner" do
    tenant = uid("ch-iso-bidir")
    proj_a = uid("ch-iso-pa")
    proj_b = uid("ch-iso-pb")
    conn_a = uid("con-ba")
    conn_b = uid("con-bb")
    t0 = ~U[2026-01-07 00:00:00.000000Z]

    for {conn, grp, proj} <- [{conn_a, "grp-ba", proj_a}, {conn_b, "grp-bb", proj_b}] do
      assert {:ok, _} =
               SlackGroupTriage.upsert_source(
                 %{
                   tenant_id: tenant,
                   provider: "slack",
                   connect_id: conn,
                   group_id: grp,
                   router_agent_id: "r-#{grp}",
                   enabled: true,
                   knowledge_project_id: proj
                 },
                 now: t0
               )
    end

    # Both sources concurrently race to claim the same chat_id in both directions
    task_a =
      Task.async(fn ->
        SlackGroupTriage.add_or_enable_chat(
          %{
            tenant_id: tenant,
            provider: "slack",
            connect_id: conn_a,
            group_id: "grp-ba",
            chat_id: "C_BIDIR",
            chat_name: "bidir",
            knowledge_project_id: proj_a
          },
          now: t0
        )
      end)

    task_b =
      Task.async(fn ->
        SlackGroupTriage.add_or_enable_chat(
          %{
            tenant_id: tenant,
            provider: "slack",
            connect_id: conn_b,
            group_id: "grp-bb",
            chat_id: "C_BIDIR",
            chat_name: "bidir",
            knowledge_project_id: proj_b
          },
          now: t0
        )
      end)

    res_a = Task.await(task_a, :infinity)
    res_b = Task.await(task_b, :infinity)

    # Exactly one wins, the other gets :chat_already_claimed (zero deadlock!)
    results = [res_a, res_b]
    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &match?({:error, {:chat_already_claimed, _}}, &1)) == 1

    # Now disable winner and race loser takeover vs winner re-enable concurrently
    {winner_conn, winner_grp, winner_proj, loser_conn, loser_grp, loser_proj} =
      if match?({:ok, _}, res_a),
        do: {conn_a, "grp-ba", proj_a, conn_b, "grp-bb", proj_b},
        else: {conn_b, "grp-bb", proj_b, conn_a, "grp-ba", proj_a}

    assert {:ok, _} =
             SlackGroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: winner_conn,
                 group_id: winner_grp,
                 router_agent_id: "r-#{winner_grp}",
                 enabled: false
               },
               now: ~U[2026-01-07 01:00:00.000000Z]
             )

    t_takeover =
      Task.async(fn ->
        SlackGroupTriage.add_or_enable_chat(
          %{
            tenant_id: tenant,
            provider: "slack",
            connect_id: loser_conn,
            group_id: loser_grp,
            chat_id: "C_BIDIR",
            chat_name: "bidir",
            knowledge_project_id: loser_proj
          },
          now: ~U[2026-01-07 02:00:00.000000Z]
        )
      end)

    t_reenable =
      Task.async(fn ->
        SlackGroupTriage.upsert_source(
          %{
            tenant_id: tenant,
            provider: "slack",
            connect_id: winner_conn,
            group_id: winner_grp,
            router_agent_id: "r-#{winner_grp}",
            enabled: true,
            knowledge_project_id: winner_proj
          },
          now: ~U[2026-01-07 02:00:00.000000Z]
        )
      end)

    r1 = Task.await(t_takeover, :infinity)
    r2 = Task.await(t_reenable, :infinity)

    assert match?({:ok, _}, r2)
    assert match?({:ok, _}, r1) or match?({:error, {:chat_already_claimed, _}}, r1)

    %{rows: [[enabled_count]]} =
      Repo.query!(
        "SELECT count(*)::bigint FROM slack_group_triage_chats WHERE tenant_id = $1 AND provider = 'slack' AND chat_id = 'C_BIDIR' AND enabled = true",
        [tenant]
      )

    assert enabled_count == 1
  end

  test "P2-3 dual-channel dual-owner cross-takeover (A holds C1, B holds C2; A claims C2 while B claims C1) completes without deadlock" do
    tenant = uid("ch-iso-cross")
    proj_a = uid("ch-iso-xa")
    proj_b = uid("ch-iso-xb")
    conn_a = uid("con-xa")
    conn_b = uid("con-xb")
    t0 = ~U[2026-01-07 03:00:00.000000Z]

    for {conn, grp, proj, chat_id} <- [
          {conn_a, "grp-xa", proj_a, "C_X1"},
          {conn_b, "grp-xb", proj_b, "C_X2"}
        ] do
      assert {:ok, _} =
               SlackGroupTriage.upsert_source(
                 %{
                   tenant_id: tenant,
                   provider: "slack",
                   connect_id: conn,
                   group_id: grp,
                   router_agent_id: "r-#{grp}",
                   enabled: true,
                   knowledge_project_id: proj
                 },
                 now: t0
               )

      assert {:ok, _} =
               SlackGroupTriage.add_or_enable_chat(
                 %{
                   tenant_id: tenant,
                   provider: "slack",
                   connect_id: conn,
                   group_id: grp,
                   chat_id: chat_id,
                   chat_name: chat_id,
                   knowledge_project_id: proj
                 },
                 now: t0
               )
    end

    # Pause both sources so both C_X1 and C_X2 have inactive owners eligible for takeover
    for {conn, grp} <- [{conn_a, "grp-xa"}, {conn_b, "grp-xb"}] do
      assert {:ok, _} =
               SlackGroupTriage.upsert_source(
                 %{
                   tenant_id: tenant,
                   provider: "slack",
                   connect_id: conn,
                   group_id: grp,
                   router_agent_id: "r-#{grp}",
                   enabled: false
                 },
                 now: ~U[2026-01-07 04:00:00.000000Z]
               )
    end

    # Synchronized barrier start: A claims C_X2 while B claims C_X1 concurrently
    parent = self()

    t_a =
      Task.async(fn ->
        send(parent, {:ready, :a})
        receive do: (:go -> :ok)

        SlackGroupTriage.add_or_enable_chat(
          %{
            tenant_id: tenant,
            provider: "slack",
            connect_id: conn_a,
            group_id: "grp-xa",
            chat_id: "C_X2",
            chat_name: "C_X2",
            knowledge_project_id: proj_a
          },
          now: ~U[2026-01-07 05:00:00.000000Z]
        )
      end)

    t_b =
      Task.async(fn ->
        send(parent, {:ready, :b})
        receive do: (:go -> :ok)

        SlackGroupTriage.add_or_enable_chat(
          %{
            tenant_id: tenant,
            provider: "slack",
            connect_id: conn_b,
            group_id: "grp-xb",
            chat_id: "C_X1",
            chat_name: "C_X1",
            knowledge_project_id: proj_b
          },
          now: ~U[2026-01-07 05:00:00.000000Z]
        )
      end)

    try do
      receive do: ({:ready, :a} -> :ok)
      receive do: ({:ready, :b} -> :ok)
      send(t_a.pid, :go)
      send(t_b.pid, :go)

      assert {:ok, _} = Task.await(t_a, :infinity)
      assert {:ok, _} = Task.await(t_b, :infinity)
    after
      send(t_a.pid, :go)
      send(t_b.pid, :go)
    end

    for {chat_id, expected_new_owner, expected_old_owner} <- [
          {"C_X1", conn_b, conn_a},
          {"C_X2", conn_a, conn_b}
        ] do
      %{rows: enabled_rows} =
        Repo.query!(
          "SELECT connect_id FROM slack_group_triage_chats WHERE tenant_id = $1 AND provider = 'slack' AND chat_id = $2 AND enabled = true",
          [tenant, chat_id]
        )

      assert enabled_rows == [[expected_new_owner]]

      %{rows: [[old_enabled]]} =
        Repo.query!(
          "SELECT enabled FROM slack_group_triage_chats WHERE tenant_id = $1 AND provider = 'slack' AND chat_id = $2 AND connect_id = $3",
          [tenant, chat_id, expected_old_owner]
        )

      assert old_enabled == false
    end
  end

  defp collect_plan_nodes(%{} = node) do
    children = Map.get(node, "Plans", []) |> Enum.flat_map(&collect_plan_nodes/1)
    [node | children]
  end

  defp assert_index_in_plan(rows, expected_indexes) do
    [[[plan_root]]] = rows
    assert is_number(plan_root["Execution Time"])
    nodes = collect_plan_nodes(plan_root["Plan"])

    matched =
      Enum.any?(nodes, fn n ->
        n["Index Name"] in expected_indexes and
          n["Relation Name"] == "triage_channel_context_entries"
      end)

    seen =
      nodes
      |> Enum.filter(& &1["Index Name"])
      |> Enum.map(&{&1["Relation Name"], &1["Index Name"]})

    assert matched,
           "expected one of #{inspect(expected_indexes)} on triage_channel_context_entries in plan indexes #{inspect(seen)}"
  end

  defp wait_for_pg_blocker_any(waiter_pid, blocker_pid, remaining_iters)
       when remaining_iters > 0 do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT 1
        FROM pg_locks l
        WHERE l.pid = $1
          AND NOT l.granted
          AND $2 = ANY(pg_blocking_pids($1))
        LIMIT 1
        """,
        [waiter_pid, blocker_pid]
      )

    case rows do
      [[1]] -> :blocked
      [] -> wait_for_pg_blocker_any(waiter_pid, blocker_pid, remaining_iters - 1)
    end
  end

  defp wait_for_pg_blocker_any(_waiter_pid, _blocker_pid, 0), do: :not_blocked

  defp wait_for_any_waiter_blocked_by(blocker_pid, remaining_iters) when remaining_iters > 0 do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT l.pid
        FROM pg_locks l
        WHERE NOT l.granted
          AND $1 = ANY(pg_blocking_pids(l.pid))
        LIMIT 1
        """,
        [blocker_pid]
      )

    case rows do
      [[waiter_pid]] -> {:blocked, waiter_pid}
      [] -> wait_for_any_waiter_blocked_by(blocker_pid, remaining_iters - 1)
    end
  end

  defp wait_for_any_waiter_blocked_by(_blocker_pid, 0), do: :not_blocked

  defp pg_backend_pid do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()", [])
    pid
  end

  test "EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) verifies dedicated channel indexes on all read paths and revocation UPDATE at 2,000+ rows" do
    tenant = uid("ch-iso-exp-ten")
    proj = uid("ch-iso-explain")
    conn = "con-1"

    assert {:ok, _} =
             SlackGroupTriage.upsert_source(%{
               tenant_id: tenant,
               provider: "slack",
               connect_id: conn,
               group_id: "grp-exp",
               router_agent_id: "r-exp",
               enabled: true
             })

    for i <- 0..19 do
      assert {:ok, _} =
               SlackGroupTriage.add_or_enable_chat(
                 %{
                   tenant_id: tenant,
                   provider: "slack",
                   connect_id: conn,
                   chat_id: "C#{i}",
                   group_id: "grp-exp",
                   chat_name: "C#{i}"
                 },
                 knowledge_project_id: proj
               )
    end

    Repo.query!(
      """
      INSERT INTO triage_channel_context_entries
        (entry_id, tenant_id, project_id, agent_id, provider, slack_provider, connect_id, chat_id,
         authority_generation, kind, subject_key, value_key, evidence_key, state, payload)
      SELECT
        $1 || '-ch-' || g, $2, $1, 'agent-1', 'slack', 'slack', $3, 'C' || (g % 20), 1,
        'project_fact',
        md5('sub-ch-' || g) || md5('sub-ch-' || g),
        md5('val-' || g) || md5('val-' || g),
        md5('ev-' || g) || md5('ev-' || g),
        'active',
        jsonb_build_object(
          'knowledge_scope', 'channel',
          'visibility', 'channel',
          'channel_key', 'slack:C' || (g % 20),
          'channel_id', 'C' || (g % 20),
          'connect_id', $3::text,
          'authority_generation', 1,
          'subject', 'subject-' || (g % 200),
          'value', 'alpha beta value-' || g
        )
      FROM generate_series(1, 2000) AS g
      """,
      [proj, tenant, conn]
    )

    Repo.query!(
      """
      INSERT INTO triage_context_entries
        (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key, state, payload, next_check_at)
      SELECT
        $1 || '-leg-' || g, $1, 'agent-1', 'project_fact',
        md5('sub-leg-' || g) || md5('sub-leg-' || g),
        md5('val-leg-' || g) || md5('val-leg-' || g),
        md5('ev-leg-' || g) || md5('ev-leg-' || g),
        'active',
        jsonb_build_object('knowledge_scope', 'project', 'subject', 'subject-' || g, 'value', 'alpha beta legacy-' || g),
        NULL
      FROM generate_series(1, 200) AS g
      """,
      [proj]
    )

    Repo.query!("ANALYZE triage_channel_context_entries", [])
    Repo.query!("ANALYZE triage_context_entries", [])

    channel_ctx = binding(tenant, "slack", conn, "C2", 1)

    for {{sql, params}, expected} <- [
          {TriageProductRuntime.pinned_context_query(
             proj,
             ["#{proj}-leg-42", "#{proj}-ch-42"],
             ["project_fact", "decision"],
             ["project", "channel"],
             channel_ctx
           ),
           ["triage_channel_context_entries_shadow_idx", "triage_channel_context_entries_pkey"]},
          {TriageProductRuntime.active_context_query(
             proj,
             50,
             ["project_fact", "decision"],
             ["project", "channel"],
             channel_ctx
           ),
           [
             "triage_channel_context_entries_recent_idx",
             "triage_channel_context_entries_shadow_idx"
           ]},
          {TriageProductRuntime.matching_context_query(
             proj,
             8,
             ["alpha", "beta"],
             ["project_fact", "decision"],
             ["project", "channel"],
             channel_ctx
           ),
           [
             "triage_channel_context_entries_search_idx",
             "triage_channel_context_entries_shadow_idx",
             "triage_channel_context_entries_recent_idx"
           ]},
          {TriageProductRuntime.combined_active_context_query(
             proj,
             20,
             ["#{proj}-ch-42"],
             ["project_fact", "decision"],
             ["project", "channel"],
             channel_ctx
           ),
           [
             "triage_channel_context_entries_recent_idx",
             "triage_channel_context_entries_shadow_idx"
           ]},
          {TriageProductRuntime.combined_matching_context_query(
             proj,
             20,
             ["alpha", "beta"],
             ["#{proj}-ch-42"],
             ["project_fact", "decision"],
             ["project", "channel"],
             channel_ctx
           ),
           [
             "triage_channel_context_entries_search_idx",
             "triage_channel_context_entries_shadow_idx",
             "triage_channel_context_entries_recent_idx"
           ]}
        ] do
      %{rows: plan} = Repo.query!("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)\n" <> sql, params)
      assert_index_in_plan(plan, expected)
    end

    {:error, :explained_rollback} =
      Repo.transaction(fn ->
        {revoke_sql, revoke_params} =
          GroupTriage.stop_channel_entries_query(
            tenant,
            "slack",
            conn,
            "C2",
            ~U[2026-01-08 00:00:00.000000Z]
          )

        %{rows: revoke_plan} =
          Repo.query!("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)\n" <> revoke_sql, revoke_params)

        assert_index_in_plan(revoke_plan, [
          "triage_channel_context_entries_revocation_idx",
          "triage_channel_context_entries_recent_idx",
          "triage_channel_context_entries_shadow_idx"
        ])

        Repo.rollback(:explained_rollback)
      end)
  end

  test "v4 constraints & FK negatives: double-NULL, mismatched split, bad payload, orphan chat, old-table channel guard, NO ACTION self-FK" do
    tenant = uid("ch-iso-neg-ten")
    proj = uid("ch-iso-neg-proj")
    conn = uid("con-neg")
    h64 = String.duplicate("a", 64)

    assert {:ok, _} =
             SlackGroupTriage.upsert_source(%{
               tenant_id: tenant,
               provider: "slack",
               connect_id: conn,
               group_id: "g-neg",
               router_agent_id: "r-neg",
               enabled: true
             })

    assert {:ok, ch} =
             SlackGroupTriage.add_or_enable_chat(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 chat_id: "C_NEG",
                 group_id: "g-neg",
                 chat_name: "C_NEG"
               },
               knowledge_project_id: proj
             )

    valid_payload = %{
      "knowledge_scope" => "channel",
      "channel_key" => "slack:C_NEG",
      "connect_id" => conn,
      "authority_generation" => ch.authority_generation,
      "subject" => "S",
      "value" => "V"
    }

    insert_raw = fn id, prov, lp, sp, cid, gen, payload ->
      Repo.query(
        """
        INSERT INTO triage_channel_context_entries
          (entry_id, tenant_id, project_id, agent_id, provider, lark_provider, slack_provider,
           connect_id, chat_id, authority_generation, kind, subject_key, value_key, evidence_key, state, payload)
        VALUES ($1,$2,$3,'a1',$4,$5,$6,$7,$8,$9,'decision',$10,$11,$12,'active',$13)
        """,
        [id, tenant, proj, prov, lp, sp, conn, cid, gen, h64, h64, h64, payload]
      )
    end

    # Double-NULL provider split -> check violation
    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             insert_raw.(
               uid("e1"),
               "slack",
               nil,
               nil,
               "C_NEG",
               ch.authority_generation,
               valid_payload
             )

    # Mismatched split -> check violation
    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             insert_raw.(
               uid("e2"),
               "slack",
               "slack",
               nil,
               "C_NEG",
               ch.authority_generation,
               valid_payload
             )

    # Missing payload keys / JSON null / float authority_generation -> check violation
    for bad_payload <- [
          Map.delete(valid_payload, "channel_key"),
          Map.delete(valid_payload, "connect_id"),
          Map.put(valid_payload, "authority_generation", nil),
          Map.put(valid_payload, "authority_generation", 1.5),
          Map.put(valid_payload, "knowledge_scope", "project")
        ] do
      assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
               insert_raw.(
                 uid("ebad"),
                 "slack",
                 nil,
                 "slack",
                 "C_NEG",
                 ch.authority_generation,
                 bad_payload
               )
    end

    # Orphan chat (no parent in slack_group_triage_chats) -> foreign key violation
    orphan_payload = Map.put(valid_payload, "channel_key", "slack:C_ORPHAN")

    assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation}}} =
             insert_raw.(uid("eorp"), "slack", nil, "slack", "C_ORPHAN", 1, orphan_payload)

    # Old triage_context_entries forbids knowledge_scope='channel'
    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Repo.query(
               """
               INSERT INTO triage_context_entries
                 (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key, state, payload)
               VALUES ($1,$2,'a1','decision',$3,$4,$5,'active',$6)
               """,
               [uid("old-ch"), proj, h64, h64, h64, valid_payload]
             )

    # Single-row delete of superseded successor is rejected by ON DELETE NO ACTION self-FK
    bind = binding(tenant, "slack", conn, "C_NEG", ch.authority_generation)
    t0 = ch.min_evidence_at_ms

    assert {:ok, %{"entries" => [%{"entry_id" => id1}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "a1",
               "b1",
               [candidate("S1", "V1", "slack://T/C_NEG/1", t0 + 1_000)],
               channel: bind
             )

    assert {:ok, %{"entries" => [%{"entry_id" => id2, "disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "a1",
               "b2",
               [candidate("S1", "V2", "slack://T/C_NEG/2", t0 + 2_000)],
               channel: bind
             )

    assert id1 != id2

    assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation}}} =
             Repo.query("DELETE FROM triage_channel_context_entries WHERE entry_id = $1", [id2])
  end

  test "v4 hard-stop FOR SHARE 2-connection concurrency, legacy protocol marker isolation, and reads active when write switch is off" do
    tenant = uid("ch-iso-fs-ten")
    proj = uid("ch-iso-fs-proj")
    conn = uid("con-fs")

    assert {:ok, _} =
             SlackGroupTriage.upsert_source(%{
               tenant_id: tenant,
               provider: "slack",
               connect_id: conn,
               group_id: "g-fs",
               router_agent_id: "r-fs",
               enabled: true
             })

    assert {:ok, ch} =
             SlackGroupTriage.add_or_enable_chat(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 chat_id: "C_FS",
                 group_id: "g-fs",
                 chat_name: "C_FS"
               },
               knowledge_project_id: proj
             )

    t0 = ch.min_evidence_at_ms
    bind = binding(tenant, "slack", conn, "C_FS", ch.authority_generation)

    # Seed one active row first
    assert {:ok, %{"entries" => [%{"entry_id" => seed_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "a1",
               "b-seed",
               [candidate("开关主题", "初始值", "slack://T/C_FS/1", t0 + 1_000)],
               channel: bind
             )

    # Reads remain active when marker is paused
    assert {:ok, :paused} = ChannelContextBackfill.pause_writes()

    assert {:error, :channel_writes_disabled} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "a1",
               "b-off",
               [candidate("开关主题", "新值", "slack://T/C_FS/2", t0 + 2_000)],
               channel: bind
             )

    assert {:ok, [%{entry_id: ^seed_id}]} =
             TriageProductRuntime.list_active_context(proj, channel: bind, query: "开关主题")

    assert {:ok, :complete} = ChannelContextBackfill.resume_writes()

    # Locking ONLY legacy channel_context_protocol_v1 never enables writes
    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = 'channel_context_table_v1'")

    assert {:ok, 1} =
             CutoverMarkers.lock_monotonic_floor("channel_context_protocol_v1", 1, %{
               "backfill_complete" => true
             })

    assert {:error, :channel_writes_disabled} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "a1",
               "b-leg",
               [candidate("旧锁", "不应写", "slack://T/C_FS/3", t0 + 3_000)],
               channel: bind
             )

    # JSON null manual_pause / requires_rescan individually reject both fast-check and real writes
    for bad_ev <- [
          %{
            "phase" => "complete",
            "failed" => 0,
            "backfill_complete" => true,
            "families_completed" => ["lark_suite", "slack"],
            "manual_pause" => nil
          },
          %{
            "phase" => "complete",
            "failed" => 0,
            "backfill_complete" => true,
            "families_completed" => ["lark_suite", "slack"],
            "requires_rescan" => nil
          }
        ] do
      :ok = CutoverMarkers.record("channel_context_table_v1", bad_ev)
      refute TriageProductRuntime.channel_context_writes_enabled?()

      assert {:error, :channel_writes_disabled} =
               TriageProductRuntime.record_group_triage_context(
                 proj,
                 "a1",
                 "b-null-#{SystemsRuntime.Proc.unique_integer([:positive])}",
                 [candidate("空值标记", "应被拒", "slack://T/C_FS/null", t0 + 3_500)],
                 channel: bind
               )
    end

    # Explicit false and missing keys both allow writes
    for ok_ev <- [
          %{
            "phase" => "complete",
            "failed" => 0,
            "backfill_complete" => true,
            "families_completed" => ["lark_suite", "slack"]
          },
          %{
            "phase" => "complete",
            "failed" => 0,
            "backfill_complete" => true,
            "families_completed" => ["lark_suite", "slack"],
            "manual_pause" => false,
            "requires_rescan" => false
          }
        ] do
      :ok = CutoverMarkers.record("channel_context_table_v1", ok_ev)
      assert TriageProductRuntime.channel_context_writes_enabled?()
    end

    parent = self()

    # 1. Pause-first: Connection A holds FOR UPDATE on marker; real writer blocks on A (proven via pg_blocking_pids),
    # then A commits paused -> writer returns {:error, :channel_writes_disabled} and inserts 0 rows!
    pauser =
      Task.async(fn ->
        Repo.transaction(fn ->
          p_pid = pg_backend_pid()

          Repo.query!(
            "SELECT evidence FROM salix_cutover_markers WHERE name = 'channel_context_table_v1' FOR UPDATE",
            []
          )

          send(parent, {:pause_locked, p_pid})

          receive do
            :commit_pause ->
              Repo.query!(
                "UPDATE salix_cutover_markers SET evidence = $1 WHERE name = 'channel_context_table_v1'",
                [
                  %{
                    "phase" => "paused",
                    "failed" => 0,
                    "backfill_complete" => false,
                    "manual_pause" => true,
                    "requires_rescan" => true
                  }
                ]
              )
          end
        end)
      end)

    pauser_pg_pid =
      receive do
        {:pause_locked, p_pid} -> p_pid
      end

    writer =
      Task.async(fn ->
        TriageProductRuntime.record_group_triage_context(
          proj,
          "a1",
          "b-race",
          [candidate("并发主题", "应被拒", "slack://T/C_FS/4", t0 + 4_000)],
          channel: bind
        )
      end)

    assert {:blocked, _writer_pg_pid} = wait_for_any_waiter_blocked_by(pauser_pg_pid, 200)

    send(pauser.pid, :commit_pause)
    assert {:ok, _} = Task.await(pauser, :infinity)
    assert {:error, :channel_writes_disabled} = Task.await(writer, :infinity)

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM triage_channel_context_entries WHERE project_id = $1 AND payload->>'subject' = '并发主题'",
               [proj]
             )

    # 2. Writer-first: real writer holds FOR SHARE inside outer tx; pauser2 blocks on writer (proven via pg_blocking_pids);
    # after writer commits, pauser2 commits paused and subsequent write returns {:error, :channel_writes_disabled}!
    :ok =
      CutoverMarkers.record("channel_context_table_v1", %{
        "phase" => "complete",
        "failed" => 0,
        "backfill_complete" => true,
        "families_completed" => ["lark_suite", "slack"]
      })

    writer2 =
      Task.async(fn ->
        Repo.transaction(fn ->
          w_pid = pg_backend_pid()

          res =
            TriageProductRuntime.record_group_triage_context(
              proj,
              "a1",
              "b-writer-first",
              [candidate("写先主题", "应落库", "slack://T/C_FS/4b", t0 + 4_500)],
              channel: bind
            )

          send(parent, {:writer_holding, w_pid})

          receive do
            :commit_writer -> res
          end
        end)
      end)

    writer2_pg_pid =
      receive do
        {:writer_holding, w_pid} -> w_pid
      end

    pauser2 =
      Task.async(fn ->
        Repo.transaction(fn ->
          p_pid = pg_backend_pid()
          send(parent, {:pauser2_started, p_pid})

          Repo.query!(
            "SELECT evidence FROM salix_cutover_markers WHERE name = 'channel_context_table_v1' FOR UPDATE",
            []
          )

          Repo.query!(
            "UPDATE salix_cutover_markers SET evidence = $1 WHERE name = 'channel_context_table_v1'",
            [
              %{
                "phase" => "paused",
                "failed" => 0,
                "backfill_complete" => false,
                "manual_pause" => true,
                "requires_rescan" => true
              }
            ]
          )
        end)
      end)

    pauser2_pg_pid =
      receive do
        {:pauser2_started, p_pid} -> p_pid
      end

    assert :blocked = wait_for_pg_blocker_any(pauser2_pg_pid, writer2_pg_pid, 200)

    send(writer2.pid, :commit_writer)
    assert {:ok, {:ok, %{"active_count" => 1}}} = Task.await(writer2, :infinity)
    assert {:ok, _} = Task.await(pauser2, :infinity)

    assert {:error, :channel_writes_disabled} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "a1",
               "b-after-pause",
               [candidate("暂停后", "应被拒", "slack://T/C_FS/5", t0 + 5_000)],
               channel: bind
             )

    # 3. Lock-order proof (marker BEFORE source): conn1 locks source FOR UPDATE, conn2 locks marker FOR UPDATE;
    # real writer blocks on marker (conn2) first and NOT source (conn1), then after conn2 commits it blocks on conn1!
    :ok =
      CutoverMarkers.record("channel_context_table_v1", %{
        "phase" => "complete",
        "failed" => 0,
        "backfill_complete" => true,
        "families_completed" => ["lark_suite", "slack"]
      })

    src_holder =
      Task.async(fn ->
        Repo.transaction(fn ->
          s_pid = pg_backend_pid()

          Repo.query!(
            "SELECT 1 FROM slack_group_triage_sources WHERE tenant_id = $1 AND provider = 'slack' AND connect_id = $2 FOR UPDATE",
            [tenant, conn]
          )

          send(parent, {:src_locked, s_pid})

          receive do
            :release_src -> :ok
          end
        end)
      end)

    src_pg_pid =
      receive do
        {:src_locked, s_pid} -> s_pid
      end

    marker_holder =
      Task.async(fn ->
        Repo.transaction(fn ->
          m_pid = pg_backend_pid()

          Repo.query!(
            "SELECT evidence FROM salix_cutover_markers WHERE name = 'channel_context_table_v1' FOR UPDATE",
            []
          )

          send(parent, {:marker_locked, m_pid})

          receive do
            :release_marker -> :ok
          end
        end)
      end)

    marker_pg_pid =
      receive do
        {:marker_locked, m_pid} -> m_pid
      end

    ordered_writer =
      Task.async(fn ->
        TriageProductRuntime.record_group_triage_context(
          proj,
          "a1",
          "b-lock-order",
          [candidate("锁序主题", "先标后源", "slack://T/C_FS/6", t0 + 6_000)],
          channel: bind
        )
      end)

    assert {:blocked, ow_pg_pid} = wait_for_any_waiter_blocked_by(marker_pg_pid, 200)

    %{rows: [[blockers_now]]} =
      Repo.query!("SELECT pg_blocking_pids($1)", [ow_pg_pid])

    assert marker_pg_pid in blockers_now
    refute src_pg_pid in blockers_now

    send(marker_holder.pid, :release_marker)
    assert {:ok, :ok} = Task.await(marker_holder, :infinity)

    assert :blocked = wait_for_pg_blocker_any(ow_pg_pid, src_pg_pid, 200)
    send(src_holder.pid, :release_src)
    assert {:ok, :ok} = Task.await(src_holder, :infinity)
    assert {:ok, %{"active_count" => 1}} = Task.await(ordered_writer, :infinity)
  end

  test "v4 mixed #7935 g7->g8 isolation, nil-project revocation, empty auth gate, cross-channel same-gen isolation, and 5-step chain cascade latency" do
    tenant = uid("ch-iso-mix-ten")
    other_tenant = uid("ch-iso-oth-ten")
    proj = uid("ch-iso-mix-proj")
    conn = uid("con-mix")

    assert {:ok, _} =
             SlackGroupTriage.upsert_source(%{
               tenant_id: tenant,
               provider: "slack",
               connect_id: conn,
               group_id: "g-mix",
               router_agent_id: "r-mix",
               enabled: true
             })

    assert {:ok, ch1} =
             SlackGroupTriage.add_or_enable_chat(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 chat_id: "C_M1",
                 group_id: "g-mix",
                 chat_name: "C_M1"
               },
               knowledge_project_id: proj
             )

    assert {:ok, ch2} =
             SlackGroupTriage.add_or_enable_chat(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 chat_id: "C_M2",
                 group_id: "g-mix",
                 chat_name: "C_M2"
               },
               knowledge_project_id: proj
             )

    t0 = max(ch1.min_evidence_at_ms, ch2.min_evidence_at_ms)
    assert ch1.authority_generation == 1 and ch2.authority_generation == 1

    b1 = binding(tenant, "slack", conn, "C_M1", 1)
    b2 = binding(tenant, "slack", conn, "C_M2", 1)

    # Seed legacy project row + explicit project row
    assert {:ok, %{"entries" => [%{"entry_id" => leg_id}]}} =
             TriageProductRuntime.record_group_triage_context(proj, "a1", "b-leg", [
               candidate("共用主题", "项目旧值", "slack://T/P/1", t0 + 500)
             ])

    assert {:ok, %{"entries" => [%{"entry_id" => exp_id}]}} =
             TriageProductRuntime.record_group_triage_context(proj, "a1", "b-exp", [
               candidate("显式主题", "项目显式", "slack://T/P/2", t0 + 500)
             ])

    Repo.query!(
      "UPDATE triage_context_entries SET payload = payload || '{\"visibility\":\"project\"}'::jsonb WHERE entry_id = $1",
      [exp_id]
    )

    # Same project + same authority_generation=1 across C_M1 and C_M2 -> 0 cross-channel read/shadowing
    assert {:ok, %{"entries" => [%{"entry_id" => c1_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "a1",
               "b-c1",
               [candidate("共用主题", "频道1值", "slack://T/C_M1/1", t0 + 1_000)],
               channel: b1
             )

    assert {:ok, rows_c1} =
             TriageProductRuntime.list_active_context(proj,
               channel: b1,
               entry_ids: [exp_id],
               query: ""
             )

    assert Enum.map(rows_c1, & &1.entry_id) == [exp_id]

    assert {:ok, rows_c1_all} =
             TriageProductRuntime.list_active_context(proj, channel: b1, limit: 20)

    assert c1_id in Enum.map(rows_c1_all, & &1.entry_id)
    refute leg_id in Enum.map(rows_c1_all, & &1.entry_id)

    assert {:ok, rows_c2_all} =
             TriageProductRuntime.list_active_context(proj, channel: b2, limit: 20)

    refute c1_id in Enum.map(rows_c2_all, & &1.entry_id)
    assert leg_id in Enum.map(rows_c2_all, & &1.entry_id)

    # Add an extra non-pinned relevant channel row to assert full deduplicated bucket ASC, rn ASC order
    assert {:ok, %{"entries" => [%{"entry_id" => c1_extra_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "a1",
               "b-c1-extra",
               [candidate("补充主题", "频道补充值", "slack://T/C_M1/1b", t0 + 1_500)],
               channel: b1
             )

    # Combined pinned + relevant overlap ordering (bucket ASC, rn ASC) with extra non-pinned relevant row
    assert {:ok, combined} =
             TriageProductRuntime.list_active_context(proj,
               channel: b1,
               entry_ids: [exp_id, c1_id],
               limit: 10
             )

    assert Enum.map(combined, & &1.entry_id) == Enum.sort([exp_id, c1_id]) ++ [c1_extra_id]

    # knowledge_scopes: ["project"] filter returns only project rows (still shadowed by active channel row!)
    assert {:ok, proj_only_rows} =
             TriageProductRuntime.list_active_context(proj,
               channel: b1,
               knowledge_scopes: ["project"],
               limit: 20
             )

    assert Enum.map(proj_only_rows, & &1.entry_id) == [exp_id]

    # Query matching ONLY the legacy project row's value is STILL shadowed by the active channel row of same (kind, subject)
    assert {:ok, legacy_val_search} =
             TriageProductRuntime.list_active_context(proj,
               channel: b1,
               query: "项目旧值",
               limit: 20
             )

    assert legacy_val_search == []

    # Empty auth returns {:ok, []} even with explicit project rows, legacy rows, and pinned entry_ids hits
    stale_bind = binding(tenant, "slack", conn, "C_M1", 99)

    assert {:ok, []} =
             TriageProductRuntime.list_active_context(proj,
               channel: stale_bind,
               entry_ids: [exp_id, leg_id, c1_id],
               limit: 20
             )

    assert {:ok, []} =
             TriageProductRuntime.list_active_context(proj,
               channel: stale_bind,
               query: "显式主题",
               entry_ids: [exp_id]
             )

    # Mixed #7935: g1 row physically active in new table, bump chats.authority_generation -> 2 directly
    Repo.query!(
      "UPDATE slack_group_triage_chats SET authority_generation = 2 WHERE tenant_id = $1 AND chat_id = 'C_M1'",
      [tenant]
    )

    b1_g2 = binding(tenant, "slack", conn, "C_M1", 2)

    assert {:ok, g2_reads} =
             TriageProductRuntime.list_active_context(proj, channel: b1_g2, limit: 20)

    refute c1_id in Enum.map(g2_reads, & &1.entry_id)
    assert leg_id in Enum.map(g2_reads, & &1.entry_id)

    assert {:ok, %{"entries" => [%{"entry_id" => c1_g2_id, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "a1",
               "b-g2",
               [candidate("共用主题", "代次2值", "slack://T/C_M1/2", t0 + 2_000)],
               channel: b1_g2
             )

    assert c1_g2_id != c1_id

    # Revocation with knowledge_project_id == nil still stops active rows in triage_channel_context_entries
    Repo.query!(
      "UPDATE slack_group_triage_chats SET knowledge_project_id = NULL WHERE tenant_id = $1 AND chat_id = 'C_M1'",
      [tenant]
    )

    assert {:ok, _} = SlackGroupTriage.set_chat_enabled(tenant, "slack", conn, "C_M1", false)
    assert raw_entry(proj, c1_id).state == "resolved"
    assert raw_entry(proj, c1_g2_id).state == "resolved"

    # 5-step supersede chain + unrelated-tenant volume + parent DELETE cascade latency
    assert {:ok, _} =
             SlackGroupTriage.upsert_source(%{
               tenant_id: other_tenant,
               provider: "slack",
               connect_id: "con-oth",
               group_id: "g-oth",
               router_agent_id: "r-oth",
               enabled: true
             })

    assert {:ok, _} =
             SlackGroupTriage.add_or_enable_chat(
               %{
                 tenant_id: other_tenant,
                 provider: "slack",
                 connect_id: "con-oth",
                 chat_id: "C_OTH",
                 group_id: "g-oth",
                 chat_name: "C_OTH"
               },
               knowledge_project_id: uid("ch-iso-oth-proj")
             )

    Repo.query!(
      """
      INSERT INTO triage_channel_context_entries
        (entry_id, tenant_id, project_id, agent_id, provider, slack_provider, connect_id, chat_id,
         authority_generation, kind, subject_key, value_key, evidence_key, state, payload)
      SELECT 'oth-' || g, $1, 'ch-iso-oth-p', 'a1', 'slack', 'slack', 'con-oth', 'C_OTH', 1, 'decision',
             md5('os-' || g) || md5('os-' || g), md5('ov-' || g) || md5('ov-' || g), md5('oe-' || g) || md5('oe-' || g),
             'active', jsonb_build_object('knowledge_scope','channel','channel_key','slack:C_OTH','connect_id','con-oth','authority_generation',1,'subject','s'||g,'value','v'||g)
      FROM generate_series(1, 500) g
      """,
      [other_tenant]
    )

    chain_ids =
      for step <- 1..5 do
        assert {:ok, %{"entries" => [%{"entry_id" => eid}]}} =
                 TriageProductRuntime.record_group_triage_context(
                   proj,
                   "a1",
                   "chain-#{step}",
                   [candidate("链条主题", "值-#{step}", "slack://T/C_M2/#{step}", t0 + step * 10_000)],
                   channel: b2
                 )

        eid
      end

    # Explicitly prove 4 superseded rows linked sequentially via superseded_by to 1 active head before DELETE
    %{rows: chain_rows} =
      Repo.query!(
        "SELECT entry_id, state, superseded_by FROM triage_channel_context_entries WHERE entry_id = ANY($1::text[])",
        [chain_ids]
      )

    by_id = Map.new(chain_rows, fn [id, st, sup] -> {id, {st, sup}} end)
    [c1, c2, c3, c4, c5] = chain_ids
    assert by_id[c1] == {"superseded", c2}
    assert by_id[c2] == {"superseded", c3}
    assert by_id[c3] == {"superseded", c4}
    assert by_id[c4] == {"superseded", c5}
    assert by_id[c5] == {"active", nil}

    {elapsed_us, _} =
      :timer.tc(fn ->
        Repo.query!("DELETE FROM slack_group_triage_chats WHERE tenant_id = $1", [tenant])
      end)

    # Must stay well within tenant_erasure's 500ms lock_timeout budget (and 5s statement_timeout)
    assert elapsed_us < 500_000

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM triage_channel_context_entries WHERE tenant_id = $1",
               [tenant]
             )

    assert %{rows: [[500]]} =
             Repo.query!(
               "SELECT count(*) FROM triage_channel_context_entries WHERE tenant_id = $1",
               [other_tenant]
             )
  end

  test "v4 Migration 1 & 2 idempotent re-run and incompatible same-named constraint raises loudly" do
    migrations_dir = Path.expand("../priv/repo/migrations", __DIR__)

    [{mig1, _}] =
      Code.require_file(
        Path.join(migrations_dir, "20261217010000_create_triage_channel_context_entries.exs")
      )

    [{mig2, _}] =
      Code.require_file(
        Path.join(
          migrations_dir,
          "20261217010100_forbid_channel_scope_in_triage_context_entries.exs"
        )
      )

    run_m1 = fn ->
      Ecto.Migration.Runner.run(Repo, [], 20_261_217_010_000, mig1, :forward, :up, :up,
        log: false
      )
    end

    run_m2 = fn ->
      Ecto.Migration.Runner.run(Repo, [], 20_261_217_010_100, mig2, :forward, :up, :up,
        log: false
      )
    end

    # Re-running Migration 1 and Migration 2 up/0 is idempotent
    assert :ok = run_m1.()
    assert :ok = run_m2.()

    # M2 forged 5-keyword constraint must raise loudly inside rolled-back tx
    assert_raise RuntimeError, ~r/incompatible/, fn ->
      Repo.transaction(fn ->
        Repo.query!(
          "ALTER TABLE triage_context_entries DROP CONSTRAINT triage_context_entries_no_channel_scope",
          []
        )

        Repo.query!(
          "ALTER TABLE triage_context_entries ADD CONSTRAINT triage_context_entries_no_channel_scope CHECK (((COALESCE(payload->>'knowledge_scope','') <> 'channel') OR state='active') IS TRUE)",
          []
        )

        run_m2.()
        Repo.rollback(:should_have_raised)
      end)
    end

    # M2 NOT VALID interrupted resume converges to convalidated = true
    assert {:error, :rolled_back_after_resume} =
             Repo.transaction(fn ->
               Repo.query!(
                 "ALTER TABLE triage_context_entries DROP CONSTRAINT triage_context_entries_no_channel_scope",
                 []
               )

               Repo.query!(
                 "ALTER TABLE triage_context_entries ADD CONSTRAINT triage_context_entries_no_channel_scope CHECK ((COALESCE(payload->>'knowledge_scope', '') <> 'channel') IS TRUE) NOT VALID",
                 []
               )

               assert :ok = run_m2.()

               assert %{rows: [[true]]} =
                        Repo.query!(
                          "SELECT convalidated FROM pg_constraint WHERE conrelid = 'triage_context_entries'::regclass AND conname = 'triage_context_entries_no_channel_scope'",
                          []
                        )

               Repo.rollback(:rolled_back_after_resume)
             end)

    # M1 wrong FK (superseded_fkey changed to ON DELETE CASCADE) must raise
    assert_raise RuntimeError, ~r/invalid|incompatible/, fn ->
      Repo.transaction(fn ->
        Repo.query!(
          "ALTER TABLE triage_channel_context_entries DROP CONSTRAINT triage_channel_context_entries_superseded_fkey",
          []
        )

        Repo.query!(
          "ALTER TABLE triage_channel_context_entries ADD CONSTRAINT triage_channel_context_entries_superseded_fkey FOREIGN KEY (tenant_id, project_id, provider, connect_id, chat_id, authority_generation, kind, subject_key, superseded_by) REFERENCES triage_channel_context_entries (tenant_id, project_id, provider, connect_id, chat_id, authority_generation, kind, subject_key, entry_id) ON DELETE CASCADE",
          []
        )

        run_m1.()
        Repo.rollback(:should_have_raised)
      end)
    end

    # M1 wrong index (active_subject_idx missing authority_generation & WHERE predicate) must raise
    assert_raise RuntimeError, ~r/incompatible/, fn ->
      Repo.transaction(fn ->
        Repo.query!("DROP INDEX triage_channel_context_entries_active_subject_idx", [])

        Repo.query!(
          "CREATE UNIQUE INDEX triage_channel_context_entries_active_subject_idx ON triage_channel_context_entries (tenant_id, project_id, provider, connect_id, chat_id, kind, subject_key)",
          []
        )

        run_m1.()
        Repo.rollback(:should_have_raised)
      end)
    end

    # M1 same-named index on another table must raise (indrelid bound strictly to target table)
    assert_raise RuntimeError, ~r/invalid/, fn ->
      Repo.transaction(fn ->
        Repo.query!("DROP INDEX triage_channel_context_entries_revocation_idx", [])

        Repo.query!(
          "CREATE INDEX triage_channel_context_entries_revocation_idx ON triage_context_entries (project_id)",
          []
        )

        run_m1.()
        Repo.rollback(:should_have_raised)
      end)
    end
  end
end
