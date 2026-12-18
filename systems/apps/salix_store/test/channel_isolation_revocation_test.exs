defmodule SalixStore.ChannelIsolationRevocationTest do
  use SystemsClock.Case, async: false

  alias SalixStore.{
    CutoverMarkers,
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

  defp candidate(subject, value, source_ref, ts_ms) do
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
    }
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

    # (2) Channel A read sees active project rows taking precedence over same-subject legacy
    # channel rows (no conflicting duplicate rows), and channel rows only fill subjects without
    # an active project row (and never leak across channels).
    assert {:ok, %{"entries" => [%{"entry_id" => id_a_only, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "agent-1",
               "b-a-only",
               [candidate("频道专属待办", "仅Alpha有此旧行", "slack://T/C_ALPHA/5", t0_ms + 22_000)],
               channel: bind_a
             )

    for read_opts <- [
          [
            channel: bind_a,
            entry_ids: [id_a2, id_b1, legacy_id, explicit_proj_id, id_a_comp, id_a_only]
          ],
          [channel: bind_a, limit: 50],
          [channel: bind_a, query: "发布窗口"]
        ] do
      assert {:ok, rows} = TriageProductRuntime.list_active_context(proj, read_opts)
      ids = Enum.map(rows, & &1.entry_id)
      assert legacy_id in ids
      refute id_a2 in ids
      refute id_b1 in ids
    end

    assert {:ok, [only_a_fallback]} =
             TriageProductRuntime.list_active_context(proj,
               channel: bind_a,
               query: "频道专属待办"
             )

    assert only_a_fallback.entry_id == id_a_only

    assert {:ok, []} =
             TriageProductRuntime.list_active_context(proj,
               channel: bind_b,
               query: "频道专属待办"
             )

    # Active project row takes precedence over same-subject channel row (no duplicate conflict)
    assert {:ok, comp_rows} =
             TriageProductRuntime.list_active_context(proj, channel: bind_a, query: "合规策略")

    comp_ids = Enum.map(comp_rows, & &1.entry_id)
    assert comp_ids == [explicit_proj_id]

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

    # Channel B raw row untouched; project row takes precedence on "发布窗口"
    raw_b = raw_entry(proj, id_b1)
    assert raw_b.state == "active"

    assert {:ok, rows_b} =
             TriageProductRuntime.list_active_context(proj, channel: bind_b, query: "发布窗口")

    assert Enum.map(rows_b, & &1.entry_id) == [legacy_id]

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

  defp wait_for_pg_blocker(waiter_pid, blocker_pid, remaining \\ 2_000) when remaining > 0 do
    sql =
      "SELECT 1 FROM pg_locks l WHERE l.pid = $1 AND NOT l.granted AND l.locktype = 'transactionid' AND $2 = ANY(pg_blocking_pids($1)) LIMIT 1"

    case Repo.query!(sql, [waiter_pid, blocker_pid]).rows do
      [[1]] -> :blocked
      [] -> wait_for_pg_blocker(waiter_pid, blocker_pid, remaining - 1)
    end
  end

  test "pause and resume reject stale generation and paused-window evidence" do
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

    # Concurrent 2-connection barrier: in-flight gen=1 write blocks on uncommitted revoke and fails closed.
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
      assert :blocked == wait_for_pg_blocker(write_pg_pid, revoke_pg_pid)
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
    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [%{"entry_id" => fresh_id, "disposition" => "created"}]
            }} =
             TriageProductRuntime.record_group_triage_context(
               proj,
               "agent-1",
               "b-fresh-ev",
               [candidate("竞态主题", "恢复后新证据", "slack://T/C_RACE/4", t2_ms + 1_000)],
               channel: snap_gen2
             )

    # Permanent retirement resolves active rows and blocks late upsert (including empty-row ghost tombstone).
    t3 = ~U[2026-01-03 03:00:00.000000Z]
    assert :ok = SlackGroupTriage.retire_source(tenant, "slack", conn, group_id: "grp-1", now: t3)
    assert raw_entry(proj, fresh_id).state == "resolved"

    assert {:error, :source_retired} =
             SlackGroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: conn,
                 group_id: "grp-1",
                 router_agent_id: "r-1",
                 enabled: true
               },
               now: t3
             )

    ghost = uid("con-ghost")

    assert :ok =
             SlackGroupTriage.retire_source(tenant, "slack", ghost, group_id: "grp-g", now: t3)

    assert {:error, :source_retired} =
             SlackGroupTriage.upsert_source(
               %{
                 tenant_id: tenant,
                 provider: "slack",
                 connect_id: ghost,
                 group_id: "grp-g",
                 router_agent_id: "r-g",
                 enabled: true
               },
               now: t3
             )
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
end
