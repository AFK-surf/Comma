defmodule BridgeForTeams.ChannelContextBackfillTest do
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.ChannelContextBackfill, as: Drainer
  alias BridgeForTeams.Schema.{Organization, Project}

  alias SalixStore.{
    ChannelContextBackfill,
    GroupTriage,
    Repo,
    SlackGroupTriage,
    TriageProductRuntime
  }

  @marker "channel_context_table_v1"

  setup do
    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@marker])

    on_exit(fn ->
      Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@marker])

      Repo.query!(
        "DELETE FROM triage_channel_context_entries WHERE tenant_id LIKE 'ccbf-%' OR project_id LIKE 'ccbf-%'"
      )

      Repo.query!("DELETE FROM lark_suite_triage_chats WHERE tenant_id LIKE 'ccbf-%'")
      Repo.query!("DELETE FROM lark_suite_triage_sources WHERE tenant_id LIKE 'ccbf-%'")
      Repo.query!("DELETE FROM slack_group_triage_chats WHERE tenant_id LIKE 'ccbf-%'")
      Repo.query!("DELETE FROM slack_group_triage_sources WHERE tenant_id LIKE 'ccbf-%'")
    end)

    :ok
  end

  test "state machine boundaries: missing pause, idempotent pause, paused->skipped->skipped->re-add, and running resume idempotency" do
    # 1. pause_writes on missing row inserts paused (never 0-row no-op)
    assert {:ok, :paused} = ChannelContextBackfill.pause_writes()
    ev = read_marker!()
    assert ev["phase"] == "paused"
    assert ev["manual_pause"] === true
    assert ev["prev_complete"] === false
    assert ev["requires_rescan"] === true

    # 2. Consecutive pause_writes(require_rescan: false) from valid complete preserves prev_complete: true
    put_marker!(%{
      "phase" => "complete",
      "failed" => 0,
      "backfill_complete" => true,
      "families_completed" => ["lark_suite", "slack"]
    })

    assert {:ok, :paused} = ChannelContextBackfill.pause_writes(require_rescan: false)
    ev1 = read_marker!()
    assert ev1["prev_complete"] === true
    assert ev1["requires_rescan"] === false

    assert {:ok, :paused} = ChannelContextBackfill.pause_writes(require_rescan: false)
    ev2 = read_marker!()
    assert ev2["prev_complete"] === true
    assert ev2["requires_rescan"] === false

    # Safe resume restores complete directly
    assert {:ok, :complete} = ChannelContextBackfill.resume_writes()
    assert TriageProductRuntime.channel_context_writes_enabled?()

    # 3. paused -> skipped -> re-add preserves manual_pause: true & requires_rescan: true
    assert {:ok, :paused} = ChannelContextBackfill.pause_writes(require_rescan: true)
    assert {:ok, :skipped_not_deployed} = ChannelContextBackfill.mark_skipped_not_deployed()
    assert {:ok, :skipped_not_deployed} = ChannelContextBackfill.mark_skipped_not_deployed()
    sk_ev = read_marker!()
    assert sk_ev["phase"] == "skipped_not_deployed"
    assert sk_ev["manual_pause"] === true
    assert sk_ev["requires_rescan"] === true

    # Re-add post-rollout open_after_rollout MUST NOT auto-unpause manual_pause!
    assert {:ok, :paused} = ChannelContextBackfill.open_after_rollout()
    assert read_marker!()["phase"] == "skipped_not_deployed"

    # 5. resume_writes starts fresh running with explicit failed: 0, processed: 0;
    #    calling resume_writes() again while running is idempotent (keeps cutover_at_ms & cursor)
    assert {:ok, :running} = ChannelContextBackfill.resume_writes()
    run1 = read_marker!()
    assert run1["phase"] == "running"
    assert run1["family"] == "lark_suite"
    assert run1["failed"] === 0
    assert run1["processed"] === 0
    assert run1["backfill_complete"] === false
    assert run1["manual_pause"] === false
    assert run1["requires_rescan"] === false
    assert is_integer(run1["cutover_at_ms"]) and run1["cutover_at_ms"] > 0

    custom_cursor = %{
      "tenant_id" => "ccbf-t1",
      "provider" => "feishu",
      "chat_id" => "oc_1",
      "connect_id" => "con_1"
    }

    put_marker!(Map.put(run1, "cursor", custom_cursor))
    assert {:ok, :running} = ChannelContextBackfill.resume_writes()
    run2 = read_marker!()
    assert run2["cutover_at_ms"] == run1["cutover_at_ms"]
    assert run2["cursor"] == custom_cursor

    # 6. :unavailable leaves cursor untouched; completing only the first family keeps writes disabled.
    seed_chat!(GroupTriage, "feishu", "ccbf-t2", "ccbf-g2", "con_2", "oc_2", nil)

    assert {:error, :unavailable} =
             ChannelContextBackfill.run_page(fn _, _ -> {:error, :unavailable} end, page_size: 1)

    assert read_marker!()["cursor"] == custom_cursor

    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@marker])
    assert {:ok, :opened} = ChannelContextBackfill.open_after_rollout()
    assert {:ok, %{done: false}} = ChannelContextBackfill.run_page(fn _, _ -> :none end)
    assert read_marker!()["families_completed"] == ["lark_suite"]
    refute TriageProductRuntime.channel_context_writes_enabled?()
  end

  test "end-to-end BFT removal + skipped/failed handoff + direct re-add blocks writes until fresh two-family scan completes" do
    tag = SystemsRuntime.Proc.unique_integer([:positive])
    tenant = "ccbf-e2e-#{tag}"
    group = "ccbf-grp-#{tag}"
    {org, project} = insert_bft_org_project!(tenant, group, tag)
    _ = org

    seed_chat!(GroupTriage, "feishu", tenant, group, "con_l_#{tag}", "oc_#{tag}", nil)
    seed_chat!(SlackGroupTriage, "slack", tenant, group, "con_s_#{tag}", "C_#{tag}", nil)

    # Start from complete
    put_marker!(%{
      "phase" => "complete",
      "failed" => 0,
      "backfill_complete" => true,
      "families_completed" => ["lark_suite", "slack"]
    })

    # Pre-removal mandatory pause_writes(require_rescan: true)
    assert {:ok, :paused} = ChannelContextBackfill.pause_writes(require_rescan: true)
    # Handoff open_task_feed is skipped/failed (no mark_skipped_not_deployed called),
    # and next release directly re-adds BFT: open_after_rollout keeps it paused!
    assert {:ok, :paused} = ChannelContextBackfill.open_after_rollout()
    refute TriageProductRuntime.channel_context_writes_enabled?()

    # First channel write BEFORE new two-family scan completes MUST fail closed!
    bind = %{
      tenant_id: tenant,
      provider: "slack",
      connect_id: "con_s_#{tag}",
      chat_id: "C_#{tag}",
      channel_key: "slack:C_#{tag}",
      authority_generation: 1
    }

    assert {:error, :channel_writes_disabled} =
             TriageProductRuntime.record_group_triage_context(
               project.id,
               "agt-1",
               "b-before-scan",
               [explicit_candidate("主题", "值", "slack://T/C/1", 1_767_225_600_000)],
               channel: bind
             )

    # Start co-located drainer and call BridgeForTeams.ChannelContextBackfill.resume_writes
    {:ok, pid} =
      start_supervised(
        {Drainer,
         name: :"drainer_e2e_#{tag}",
         page_size: 1,
         page_ms: 10,
         closed_ms: 500,
         complete_recheck_ms: 500}
      )

    # resume_writes starts fresh running (NEVER restores old complete!)
    assert {:ok, :running} = Drainer.resume_writes(server: pid)
    drain_until_complete!(pid)

    assert TriageProductRuntime.channel_context_writes_enabled?()

    # Both families reconciled with project.id and authority_generation >= 1
    %{rows: [[lark_proj, lark_gen]]} =
      Repo.query!(
        "SELECT knowledge_project_id, authority_generation FROM lark_suite_triage_chats WHERE tenant_id = $1 AND chat_id = $2",
        [tenant, "oc_#{tag}"]
      )

    %{rows: [[slack_proj, slack_gen, slack_min_ms]]} =
      Repo.query!(
        "SELECT knowledge_project_id, authority_generation, min_evidence_at_ms FROM slack_group_triage_chats WHERE tenant_id = $1 AND chat_id = $2",
        [tenant, "C_#{tag}"]
      )

    assert lark_proj == project.id and lark_gen >= 1
    assert slack_proj == project.id and slack_gen >= 1

    # Now channel write succeeds!
    assert {:ok, %{"active_count" => 1}} =
             TriageProductRuntime.record_group_triage_context(
               project.id,
               "agt-1",
               "b-after-scan",
               [explicit_candidate("主题", "值", "slack://T/C/2", slack_min_ms + 1_000)],
               channel: %{bind | authority_generation: slack_gen}
             )
  end

  defp drain_until_complete!(pid, attempts \\ 60) when attempts > 0 do
    _ = :sys.get_state(pid)

    if TriageProductRuntime.channel_context_writes_enabled?() do
      :ok
    else
      SystemsClock.sleep(15)
      drain_until_complete!(pid, attempts - 1)
    end
  end

  defp read_marker! do
    %{rows: [[ev]]} =
      Repo.query!("SELECT evidence FROM salix_cutover_markers WHERE name = $1", [@marker])

    ev
  end

  defp put_marker!(ev) do
    Repo.query!(
      """
      INSERT INTO salix_cutover_markers (name, completed_at, evidence)
      VALUES ($1, now(), $2)
      ON CONFLICT (name) DO UPDATE SET completed_at = now(), evidence = EXCLUDED.evidence
      """,
      [@marker, ev]
    )
  end

  defp insert_bft_org_project!(tenant_id, group_id, tag) do
    org =
      BridgeForTeams.Repo.insert!(%Organization{
        name: "CCBF Org #{tag}",
        slug: "ccbf-org-#{tag}",
        salix_tenant_id: tenant_id,
        billing_account_id:
          "00000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(tag), 12, "0")}",
        status: "active"
      })

    project =
      BridgeForTeams.Repo.insert!(%Project{
        org_id: org.id,
        name: "CCBF Project #{tag}",
        slug: "ccbf-proj-#{tag}",
        salix_group_id: group_id,
        status: "active",
        kind: "standard"
      })

    {org, project}
  end

  defp seed_chat!(mod, provider, tenant_id, group_id, connect_id, chat_id, project_id) do
    {:ok, _} =
      mod.upsert_source(%{
        tenant_id: tenant_id,
        provider: provider,
        connect_id: connect_id,
        group_id: group_id,
        router_agent_id: "agt-#{connect_id}",
        enabled: true
      })

    {:ok, _} =
      mod.add_or_enable_chat(%{
        tenant_id: tenant_id,
        provider: provider,
        connect_id: connect_id,
        chat_id: chat_id,
        group_id: group_id,
        chat_name: chat_id,
        knowledge_project_id: project_id
      })
  end

  defp explicit_candidate(subject, value, source_ref, ts_ms) do
    %{
      "kind" => "project_fact",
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
end
