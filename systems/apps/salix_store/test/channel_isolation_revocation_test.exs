defmodule SalixStore.ChannelIsolationRevocationTest do
  use SystemsClock.Case, async: false

  alias SalixStore.{
    Crypto,
    Repo,
    SlackGroupTriage,
    TriageProductRuntime
  }

  setup do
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

  defp insert_legacy_channel_entry!(project_id, bind, subject, value, source_ref, ts_ms) do
    entry_id = uid("legacy-ch")
    {lp, sp} = if bind.provider == "slack", do: {nil, "slack"}, else: {bind.provider, nil}

    payload = %{
      "knowledge_scope" => "channel",
      "channel_key" => bind.channel_key,
      "connect_id" => bind.connect_id,
      "authority_generation" => bind.authority_generation,
      "subject" => subject,
      "value" => value,
      "source_refs" => [source_ref],
      "source_attribution" => [
        %{
          "source_ref" => source_ref,
          "actor_id" => "#{bind.provider}:U1",
          "message_ts" => ts_ms,
          "ts_verified" => true
        }
      ]
    }

    Repo.query!(
      """
      INSERT INTO triage_channel_context_entries
        (entry_id, tenant_id, project_id, agent_id, provider, lark_provider, slack_provider,
         connect_id, chat_id, authority_generation, kind, subject_key, value_key, evidence_key, state, payload)
      VALUES ($1,$2,$3,'agent-1',$4,$5,$6,$7,$8,$9,'decision',$10,$11,$12,'active',$13)
      """,
      [
        entry_id,
        bind.tenant_id,
        project_id,
        bind.provider,
        lp,
        sp,
        bind.connect_id,
        bind.chat_id,
        bind.authority_generation,
        Crypto.hex(["legacy-subj", bind.channel_key, subject]),
        Crypto.hex(["legacy-val", entry_id, value]),
        Crypto.hex(["legacy-ev", entry_id, source_ref]),
        payload
      ]
    )

    entry_id
  end

  defp raw_entry(project_id, entry_id) do
    %{rows: [[state, payload, resolved_at]]} =
      Repo.query!(
        "SELECT state, payload, resolved_at FROM triage_channel_context_entries WHERE project_id = $1 AND entry_id = $2",
        [project_id, entry_id]
      )

    %{state: state, payload: payload, resolved_at: resolved_at}
  end

  test "same-project two channels: read fallback, project precedence, cross-channel isolation, unilateral revoke, and 3 read paths" do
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

    # Legacy channel rows in Channel A and Channel B for the same (kind, subject) "发布窗口"
    id_a2 =
      insert_legacy_channel_entry!(
        proj,
        bind_a,
        "发布窗口",
        "Alpha改为周三发版",
        "slack://T/C_ALPHA/4",
        t0_ms + 20_000
      )

    id_b1 =
      insert_legacy_channel_entry!(
        proj,
        bind_b,
        "发布窗口",
        "Beta周四发版",
        "slack://T/C_BETA/1",
        t0_ms + 10_000
      )

    # Channel A also has a legacy row with the same subject as explicit_proj_id
    id_a_comp =
      insert_legacy_channel_entry!(
        proj,
        bind_a,
        "合规策略",
        "Alpha补充策略",
        "slack://T/C_ALPHA/2",
        t0_ms + 12_000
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
    id_a_only =
      insert_legacy_channel_entry!(
        proj,
        bind_a,
        "频道专属待办",
        "仅Alpha有此旧行",
        "slack://T/C_ALPHA/5",
        t0_ms + 22_000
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

  test "pause, resume, and retirement advance authority_generation, resolve legacy rows, and block late upsert" do
    tenant = uid("ch-iso-ten")
    proj = uid("ch-iso-proj")
    conn = uid("con")
    t0 = ~U[2026-01-03 00:00:00.000000Z]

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

    assert ch1.authority_generation == 1
    t1 = ~U[2026-01-03 01:00:00.000000Z]

    assert {:ok, _} =
             SlackGroupTriage.set_chat_enabled(tenant, "slack", conn, "C_RACE", false, now: t1)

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

    snap_gen2 = binding(tenant, "slack", conn, "C_RACE", 2)

    fresh_id =
      insert_legacy_channel_entry!(
        proj,
        snap_gen2,
        "竞态主题",
        "恢复后遗留行",
        "slack://T/C_RACE/4",
        t2_ms + 1_000
      )

    snap_gen1 = binding(tenant, "slack", conn, "C_RACE", 1)
    assert {:ok, []} = TriageProductRuntime.list_active_context(proj, channel: snap_gen1)

    assert {:ok, [%{entry_id: ^fresh_id}]} =
             TriageProductRuntime.list_active_context(proj, channel: snap_gen2)

    # Permanent retirement resolves active legacy rows and blocks late upsert (including empty-row ghost tombstone).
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
    id2 = uid("e-succ")
    id1 = uid("e-pred")
    sk = Crypto.hex(["neg-subj", "S1"])

    assert {:ok, _} =
             Repo.query(
               """
               INSERT INTO triage_channel_context_entries
                 (entry_id, tenant_id, project_id, agent_id, provider, lark_provider, slack_provider,
                  connect_id, chat_id, authority_generation, kind, subject_key, value_key, evidence_key, state, payload)
               VALUES ($1,$2,$3,'a1','slack',NULL,'slack',$4,'C_NEG',$5,'decision',$6,$7,$8,'active',$9)
               """,
               [
                 id2,
                 tenant,
                 proj,
                 conn,
                 ch.authority_generation,
                 sk,
                 Crypto.hex(["neg-v2"]),
                 Crypto.hex(["neg-e2"]),
                 Map.put(valid_payload, "value", "V2")
               ]
             )

    assert {:ok, _} =
             Repo.query(
               """
               INSERT INTO triage_channel_context_entries
                 (entry_id, tenant_id, project_id, agent_id, provider, lark_provider, slack_provider,
                  connect_id, chat_id, authority_generation, kind, subject_key, value_key, evidence_key, state, payload, superseded_by)
               VALUES ($1,$2,$3,'a1','slack',NULL,'slack',$4,'C_NEG',$5,'decision',$6,$7,$8,'superseded',$9,$10)
               """,
               [
                 id1,
                 tenant,
                 proj,
                 conn,
                 ch.authority_generation,
                 sk,
                 Crypto.hex(["neg-v1"]),
                 Crypto.hex(["neg-e1"]),
                 Map.put(valid_payload, "value", "V1"),
                 id2
               ]
             )

    assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation}}} =
             Repo.query("DELETE FROM triage_channel_context_entries WHERE entry_id = $1", [id2])
  end
end
