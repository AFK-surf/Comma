defmodule SalixIM.ChannelIsolationRevocationIMTest do
  use SystemsClock.Case, async: false

  alias SalixIM.{GroupTriage, ProviderConnects}
  alias SalixIM.GroupTriage.Knowledge
  alias SalixIM.Ports.GroupTriageScope

  alias SalixStore.{
    CasRecord,
    CutoverMarkers,
    Ids,
    Keys,
    Repo,
    SlackGroupTriage,
    TriageProductRuntime
  }

  defmodule FakeScopeOk do
    def resolve_scope(_t, _g, _r), do: {:ok, %{project_id: "proj-scope-ok", agent_id: "agt-1"}}
    def resolve_project_id(_t, _g), do: {:ok, "proj-scope-ok"}
  end

  defmodule FakeScopeNoExport do
    def resolve_scope(_t, _g, _r), do: :none
  end

  defmodule FaultyS3Store do
    @moduledoc false
    alias SalixStore.S3.Fake

    def set_put_hook(fun) when is_function(fun, 3) do
      :persistent_term.put({__MODULE__, :put_hook}, fun)
    end

    def clear_put_hook do
      :persistent_term.erase({__MODULE__, :put_hook})
    end

    def set_get_hook(fun) when is_function(fun, 2) do
      :persistent_term.put({__MODULE__, :get_hook}, fun)
    end

    def clear_get_hook do
      :persistent_term.erase({__MODULE__, :get_hook})
    end

    def get(key, opts \\ []) do
      case :persistent_term.get({__MODULE__, :get_hook}, nil) do
        fun when is_function(fun, 2) -> fun.(key, opts)
        nil -> Fake.get(key, opts)
      end
    end

    def head(key), do: Fake.head(key)
    def delete(key, opts \\ []), do: Fake.delete(key, opts)
    def list(prefix, opts \\ []), do: Fake.list(prefix, opts)

    def put(key, body, opts \\ []) do
      case :persistent_term.get({__MODULE__, :put_hook}, nil) do
        fun when is_function(fun, 3) -> fun.(key, body, opts)
        nil -> Fake.put(key, body, opts)
      end
    end
  end

  defmodule CaptureEvaluator do
    @moduledoc false
    def evaluate(request, identity) do
      fun = :persistent_term.get({__MODULE__, :eval_fn})
      fun.(request, identity)
    end
  end

  setup do
    prev_s3 = SystemsRuntime.fetch_env(:salix_store, :s3_backend)
    prev_scope = SystemsRuntime.fetch_env(:salix_im, :group_triage_scope)
    prev_eval = SystemsRuntime.fetch_env(:salix_im, :group_triage_evaluator)

    # Batch claims select the earliest due row across all tenants.
    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM lark_suite_triage_batches;
      DELETE FROM lark_suite_triage_chats;
      DELETE FROM lark_suite_triage_sources;
      DELETE FROM slack_group_triage_batches;
      DELETE FROM slack_group_triage_chats;
      DELETE FROM slack_group_triage_sources;
    END $$;
    """)

    :ok =
      CutoverMarkers.record("channel_context_table_v1", %{
        "phase" => "complete",
        "failed" => 0,
        "backfill_complete" => true,
        "families_completed" => ["lark_suite", "slack"]
      })

    FaultyS3Store.clear_put_hook()
    FaultyS3Store.clear_get_hook()
    SystemsRuntime.put_env(:salix_store, :s3_backend, FaultyS3Store)
    :ok = SalixStore.S3.Fake.reset()

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    router_id = "agt_router_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    project_id = "ch-im-proj-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _group} =
      CasRecord.create(Keys.ctl_group(group_id), %{
        "group_id" => group_id,
        "tenant_id" => tenant_id,
        "name" => "核心研发",
        "router_agent_id" => router_id,
        "router_conversation_id" => "cnv1_router_#{group_id}"
      })

    on_exit(fn ->
      FaultyS3Store.clear_put_hook()
      FaultyS3Store.clear_get_hook()
      :persistent_term.erase({CaptureEvaluator, :eval_fn})

      case prev_s3 do
        {:ok, v} -> SystemsRuntime.put_env(:salix_store, :s3_backend, v)
        :error -> SystemsRuntime.delete_env(:salix_store, :s3_backend)
      end

      case prev_scope do
        {:ok, v} -> SystemsRuntime.put_env(:salix_im, :group_triage_scope, v)
        :error -> SystemsRuntime.delete_env(:salix_im, :group_triage_scope)
      end

      case prev_eval do
        {:ok, v} -> SystemsRuntime.put_env(:salix_im, :group_triage_evaluator, v)
        :error -> SystemsRuntime.delete_env(:salix_im, :group_triage_evaluator)
      end

      Repo.query!(
        "DELETE FROM salix_cutover_markers WHERE name IN ('channel_context_protocol_v1', 'channel_context_table_v1')",
        []
      )

      Repo.query!("DELETE FROM triage_channel_context_entries WHERE project_id = $1", [project_id])

      Repo.query!("DELETE FROM triage_context_entries WHERE project_id = $1", [project_id])
      Repo.query!("DELETE FROM slack_group_triage_batches WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM slack_group_triage_chats WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM slack_group_triage_sources WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM lark_suite_triage_batches WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM lark_suite_triage_chats WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM lark_suite_triage_sources WHERE tenant_id = $1", [tenant_id])
    end)

    {:ok, tenant_id: tenant_id, group_id: group_id, router_id: router_id, project_id: project_id}
  end

  defp put_slack_connect(ctx, connect_id) do
    rec = %{
      "provider" => "slack",
      "tenant_id" => ctx.tenant_id,
      "group_id" => ctx.group_id,
      "connect_id" => connect_id,
      "bot_user_id" => "U_BOT_#{connect_id}",
      "bot_token" => "xoxb-test",
      "workspace_id" => "T_WS_1",
      "status" => "connected",
      "created_at" => 1,
      "updated_at" => 1
    }

    {:ok, _} = CasRecord.create(Keys.ctl_im_connect(ctx.group_id, connect_id), rec)
    rec
  end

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

  test "S3 disable (PG fail) -> S3 re-enable (pending) -> PG retry unlock + Astra replay & lost-receipt tests",
       ctx do
    conn_id = "con_s3_cas_1"
    put_slack_connect(ctx, conn_id)
    t0 = ~U[2026-02-01 00:00:00.000000Z]
    t0_ms = DateTime.to_unix(t0, :millisecond)

    assert {:ok, _} =
             SlackGroupTriage.upsert_source(
               %{
                 tenant_id: ctx.tenant_id,
                 provider: "slack",
                 connect_id: conn_id,
                 group_id: ctx.group_id,
                 router_agent_id: ctx.router_id,
                 enabled: true,
                 knowledge_project_id: ctx.project_id
               },
               now: t0
             )

    assert {:ok, ch} =
             SlackGroupTriage.add_or_enable_chat(
               %{
                 tenant_id: ctx.tenant_id,
                 provider: "slack",
                 connect_id: conn_id,
                 group_id: ctx.group_id,
                 chat_id: "C_CAS",
                 chat_name: "cas",
                 knowledge_project_id: ctx.project_id
               },
               now: t0
             )

    assert ch.authority_generation == 1

    snap1 = %{
      tenant_id: ctx.tenant_id,
      provider: "slack",
      connect_id: conn_id,
      chat_id: "C_CAS",
      channel_key: "slack:C_CAS",
      authority_generation: 1
    }

    assert {:ok, %{"entries" => [%{"entry_id" => old_entry_id, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               ctx.project_id,
               "agent-1",
               "b-pre-disable",
               [candidate("接口协议", "旧协议v1", "slack://T/C_CAS/1", t0_ms + 1_000)],
               channel: snap1
             )

    # 1. S3 disable with injected PG outage -> S3 has disabled_at != nil & knowledge_resync_pending=true, epoch=1
    assert {:error, :pg_outage} =
             ProviderConnects.disable_im_connect(
               ctx.tenant_id,
               ctx.group_id,
               conn_id,
               resync_fn: fn _, _, _, _ -> {:error, :pg_outage} end
             )

    # 2. S3 re-enable while PG is still failing -> disabled_at=nil, knowledge_resync_pending=true, epoch=2
    assert {:error, :pg_outage} =
             ProviderConnects.enable_im_connect(
               ctx.tenant_id,
               ctx.group_id,
               conn_id,
               resync_fn: fn _, _, _, _ -> {:error, :pg_outage} end
             )

    {:ok, pending_rec} = CasRecord.get(Keys.ctl_im_connect(ctx.group_id, conn_id))
    assert pending_rec["disabled_at"] == nil
    assert pending_rec["knowledge_resync_pending"] == true
    assert pending_rec["knowledge_resync_epoch"] == 2

    # While pending=true, Knowledge.read_for_batch and GroupTriage.persist_context fail closed!
    batch_pending = %{
      id: "sgb_pending",
      tenant_id: ctx.tenant_id,
      group_id: ctx.group_id,
      provider: "slack",
      connect_id: conn_id,
      router_agent_id: ctx.router_id,
      chat_id: "C_CAS",
      messages_json: [%{"message_id" => "m1", "text" => "接口协议"}]
    }

    assert [] ==
             Knowledge.read_for_batch(
               {:ok, %{project_id: ctx.project_id, agent_id: "agent-1"}},
               batch_pending,
               channel: snap1,
               connect_resync_pending: true
             )

    # 3. Real lost S3 unlock CAS receipt via FaultyS3Store (no fake skip_unlock!):
    # PG commits epoch=2, then S3 unlock PUT times out leaving S3 pending=true.
    t1 = ~U[2026-02-01 01:00:00.000000Z]
    t1_ms = DateTime.to_unix(t1, :millisecond)

    FaultyS3Store.set_put_hook(fn key, body, opts ->
      if String.contains?(body, "\"knowledge_resync_pending\":false") do
        FaultyS3Store.clear_put_hook()
        {:error, :timeout}
      else
        SalixStore.S3.Fake.put(key, body, opts)
      end
    end)

    assert {:error, :timeout} =
             ProviderConnects.enable_im_connect(
               ctx.tenant_id,
               ctx.group_id,
               conn_id,
               now: t1
             )

    {:ok, still_pending} = CasRecord.get(Keys.ctl_im_connect(ctx.group_id, conn_id))
    assert still_pending["knowledge_resync_pending"] == true
    assert still_pending["knowledge_resync_epoch"] == 2

    # Public list_context returns [] for channel rows; dedicated table row is resolved
    assert {:ok, []} = TriageProductRuntime.list_context(ctx.project_id, entry_id: old_entry_id)

    %{rows: [[old_state, old_payload, old_resolved_at]]} =
      Repo.query!(
        "SELECT state, payload, resolved_at FROM triage_channel_context_entries WHERE project_id = $1 AND entry_id = $2",
        [ctx.project_id, old_entry_id]
      )

    assert old_state == "resolved"
    assert old_resolved_at != nil
    assert old_payload["resolved_reason"] == "source_authority_stale"

    assert {:ok, %{chat: ch_after_pg}} =
             SlackGroupTriage.active_source_for_chat(ctx.tenant_id, "slack", conn_id, "C_CAS")

    assert ch_after_pg.authority_generation == 2
    assert ch_after_pg.min_evidence_at_ms == t1_ms

    # Retry public enable_im_connect while still pending=true -> resumes same epoch=2,
    # PG sees epoch == last_resync_epoch (:already_applied, ZERO PG side effects), and unlocks S3!
    t2 = ~U[2026-02-01 02:00:00.000000Z]

    assert :ok =
             ProviderConnects.enable_im_connect(
               ctx.tenant_id,
               ctx.group_id,
               conn_id,
               now: t2
             )

    {:ok, unlocked_rec} = CasRecord.get(Keys.ctl_im_connect(ctx.group_id, conn_id))
    assert unlocked_rec["knowledge_resync_pending"] == false
    assert unlocked_rec["knowledge_resync_epoch"] == 2

    # Assert ZERO PG side effects on == epoch retry (generation still 2, watermark still t1_ms)
    assert {:ok, %{chat: ch_unlocked}} =
             SlackGroupTriage.active_source_for_chat(ctx.tenant_id, "slack", conn_id, "C_CAS")

    assert ch_unlocked.authority_generation == 2
    assert ch_unlocked.min_evidence_at_ms == t1_ms

    # 3b. P2-1: True "S3 PUT committed to storage, then lost receipt timeout" test:
    # Disable + re-enable where the unlock PUT succeeds in S3.Fake BEFORE returning {:error, :timeout}.
    # Calling public enable_im_connect again MUST be a no-op (no epoch bump, no PG side effects, no new fact revoked).
    assert {:ok, _} =
             CasRecord.update(Keys.ctl_im_connect(ctx.group_id, conn_id), fn rec ->
               Map.put(rec, "knowledge_resync_pending", true)
             end)

    FaultyS3Store.set_put_hook(fn key, body, opts ->
      if String.contains?(body, "\"knowledge_resync_pending\":false") do
        FaultyS3Store.clear_put_hook()
        {:ok, _} = SalixStore.S3.Fake.put(key, body, opts)
        {:error, :timeout}
      else
        SalixStore.S3.Fake.put(key, body, opts)
      end
    end)

    assert {:error, :timeout} =
             ProviderConnects.enable_im_connect(ctx.tenant_id, ctx.group_id, conn_id, now: t2)

    # S3 actually committed knowledge_resync_pending: false; retry enable_im_connect is a true no-op!
    assert :ok =
             ProviderConnects.enable_im_connect(ctx.tenant_id, ctx.group_id, conn_id, now: t2)

    {:ok, after_lost_receipt_rec} = CasRecord.get(Keys.ctl_im_connect(ctx.group_id, conn_id))
    assert after_lost_receipt_rec["knowledge_resync_pending"] == false
    assert after_lost_receipt_rec["knowledge_resync_epoch"] == 2

    # 4. Write a new channel fact under gen=2 (post-unlock fresh evidence)
    snap2 = %{snap1 | authority_generation: 2}

    assert {:ok, %{"entries" => [%{"entry_id" => new_entry_id, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               ctx.project_id,
               "agent-1",
               "b-post-unlock",
               [candidate("接口协议", "新协议v2", "slack://T/C_CAS/2", t1_ms + 5_000)],
               channel: snap2
             )

    # 4b. P1-1: Repeated public enable_im_connect on an already enabled & unlocked connect
    # MUST be a true no-op (does NOT bump epoch, does NOT revoke new fact, does NOT bump gen/watermark)!
    t3 = ~U[2026-02-01 03:00:00.000000Z]

    assert :ok =
             ProviderConnects.enable_im_connect(
               ctx.tenant_id,
               ctx.group_id,
               conn_id,
               now: t3
             )

    {:ok, after_noop_rec} = CasRecord.get(Keys.ctl_im_connect(ctx.group_id, conn_id))
    assert after_noop_rec["knowledge_resync_epoch"] == 2
    assert after_noop_rec["knowledge_resync_pending"] == false

    # 5. Astra acceptance test: replay older epoch (< last_resync_epoch) and same epoch (== last_resync_epoch)
    assert {:ok, :stale_epoch} =
             SlackGroupTriage.resync_connect_authority(ctx.tenant_id, "slack", conn_id, 1,
               now: t3
             )

    assert {:ok, :already_applied} =
             SlackGroupTriage.resync_connect_authority(ctx.tenant_id, "slack", conn_id, 2,
               now: t3
             )

    # Assert new fact, authority_generation, and min_evidence_at_ms are completely unchanged!
    assert {:ok, [still_active]} =
             TriageProductRuntime.list_active_context(ctx.project_id,
               channel: snap2,
               query: "接口协议"
             )

    assert still_active.entry_id == new_entry_id
    assert still_active.payload["value"] == "新协议v2"

    assert {:ok, %{chat: ch_unchanged}} =
             SlackGroupTriage.active_source_for_chat(ctx.tenant_id, "slack", conn_id, "C_CAS")

    assert ch_unchanged.authority_generation == 2
    assert ch_unchanged.min_evidence_at_ms == t1_ms

    # 6. Real 412 CAS conflict race inside unlock_connect_knowledge_resync:
    # While epoch=2 unlock is about to PUT, a concurrent disable bumps epoch to 3 & sets disabled_at.
    # CasRecord retries on 412, re-reads inside callback, sees epoch mismatch/disabled_at != nil, and refuses to unlock!
    connect_key = Keys.ctl_im_connect(ctx.group_id, conn_id)

    # First set pending=true at epoch=2 so unlock attempts a PUT
    assert {:ok, _} =
             CasRecord.update(connect_key, fn rec ->
               Map.put(rec, "knowledge_resync_pending", true)
             end)

    conflict_triggered = :atomics.new(1, signed: true)

    FaultyS3Store.set_put_hook(fn key, body, opts ->
      if key == connect_key and String.contains?(body, "\"knowledge_resync_pending\":false") and
           :atomics.compare_exchange(conflict_triggered, 1, 0, 1) == :ok do
        # Concurrent writer disables the connect and bumps epoch to 3 right before our PUT lands!
        {:ok, cur} = CasRecord.get(connect_key)

        raced =
          cur
          |> Map.put("disabled_at", 9_999)
          |> Map.put("knowledge_resync_epoch", 3)
          |> Map.put("knowledge_resync_pending", true)

        {:ok, _} = SalixStore.S3.Fake.put(connect_key, Jason.encode!(raced), [])
        {:error, :precondition_failed}
      else
        SalixStore.S3.Fake.put(key, body, opts)
      end
    end)

    assert :ok = ProviderConnects.unlock_connect_knowledge_resync(ctx.group_id, conn_id, 2)
    FaultyS3Store.clear_put_hook()
    assert :atomics.get(conflict_triggered, 1) == 1

    {:ok, still_disabled} = CasRecord.get(connect_key)
    assert still_disabled["disabled_at"] == 9_999
    assert still_disabled["knowledge_resync_epoch"] == 3
    assert still_disabled["knowledge_resync_pending"] == true

    # 7. Admin-paused source is NEVER re-enabled by connect enable!
    assert {:ok, _} =
             SlackGroupTriage.upsert_source(
               %{
                 tenant_id: ctx.tenant_id,
                 provider: "slack",
                 connect_id: conn_id,
                 group_id: ctx.group_id,
                 router_agent_id: ctx.router_id,
                 enabled: false
               },
               now: t3
             )

    assert :ok = ProviderConnects.enable_im_connect(ctx.tenant_id, ctx.group_id, conn_id, now: t3)

    assert :none =
             SlackGroupTriage.active_source_for_chat(ctx.tenant_id, "slack", conn_id, "C_CAS")
  end

  test "GroupTriageScope.resolve_project_id/2 fails closed on unloadable or missing-export modules" do
    SystemsRuntime.delete_env(:salix_im, :group_triage_scope)
    assert :none == GroupTriageScope.resolve_project_id("t1", "g1")

    SystemsRuntime.put_env(:salix_im, :group_triage_scope, NonExistentScopeModuleForTest12345)
    assert {:error, :unavailable} == GroupTriageScope.resolve_project_id("t1", "g1")

    SystemsRuntime.put_env(:salix_im, :group_triage_scope, FakeScopeNoExport)
    assert {:error, :unavailable} == GroupTriageScope.resolve_project_id("t1", "g1")

    SystemsRuntime.put_env(:salix_im, :group_triage_scope, FakeScopeOk)
    assert {:ok, "proj-scope-ok"} == GroupTriageScope.resolve_project_id("t1", "g1")
  end

  test "Lark/Feishu missing-timestamp (sent_at_synthetic: true) is rejected on channel write path",
       ctx do
    t0 = ~U[2026-02-02 00:00:00.000000Z]
    t0_ms = DateTime.to_unix(t0, :millisecond)

    assert {:ok, _} =
             SalixStore.GroupTriage.upsert_source(
               %{
                 tenant_id: ctx.tenant_id,
                 provider: "feishu",
                 connect_id: "con_fs_1",
                 group_id: ctx.group_id,
                 router_agent_id: ctx.router_id,
                 enabled: true,
                 knowledge_project_id: ctx.project_id
               },
               now: t0
             )

    assert {:ok, ch} =
             SalixStore.GroupTriage.add_or_enable_chat(
               %{
                 tenant_id: ctx.tenant_id,
                 provider: "feishu",
                 connect_id: "con_fs_1",
                 group_id: ctx.group_id,
                 chat_id: "oc_syn",
                 chat_name: "syn",
                 knowledge_project_id: ctx.project_id
               },
               now: t0
             )

    batch = %{
      id: "ltb_syn_1",
      provider: "feishu",
      connect_id: "con_fs_1",
      chat_id: "oc_syn",
      messages_json: [
        %{
          "message_id" => "om_1",
          "sender_id" => "ou_1",
          "text" => "上线时间改为周五",
          "sent_at_ms" => t0_ms + 10_000,
          "sent_at_verified" => true,
          "sent_at_synthetic" => true
        }
      ]
    }

    decision = %{
      "context_candidates" => [
        %{
          "kind" => "decision",
          "subject" => "上线时间",
          "value" => "周五",
          "confidence" => "explicit",
          "source_message_ids" => ["om_1"]
        }
      ]
    }

    [validated] = Knowledge.validate_candidates(decision, batch)
    assert hd(validated["source_attribution"])["sent_at_synthetic"] == true
    refute Map.has_key?(hd(validated["source_attribution"]), "ts_verified")

    channel = %{
      tenant_id: ctx.tenant_id,
      provider: "feishu",
      connect_id: "con_fs_1",
      chat_id: "oc_syn",
      channel_key: "feishu:oc_syn",
      authority_generation: ch.authority_generation
    }

    assert {:ok, %{"active_count" => 0, "entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               ctx.project_id,
               "agent-1",
               batch.id,
               [validated],
               channel: channel
             )
  end

  test "P0-1 unconditional write gate: channel_context_table_v1 strict check and legacy channel_context_protocol_v1 never unlocks",
       ctx do
    Repo.query!(
      "DELETE FROM salix_cutover_markers WHERE name IN ('channel_context_protocol_v1', 'channel_context_table_v1')",
      []
    )

    # 1. PG marker absent -> unconditionally fail-closed (false)
    refute TriageProductRuntime.channel_context_writes_enabled?()
    refute Knowledge.channel_context_writes_enabled?()

    # 2. Locking old channel_context_protocol_v1 alone NEVER enables writes!
    assert {:ok, 1} =
             CutoverMarkers.lock_monotonic_floor("channel_context_protocol_v1", 1, %{
               "backfill_complete" => true
             })

    refute TriageProductRuntime.channel_context_writes_enabled?()
    refute Knowledge.channel_context_writes_enabled?()

    # 4a. Incomplete / paused / requires_rescan / wrong families markers -> fail-closed!
    for bad_ev <- [
          %{
            "phase" => "running",
            "failed" => 0,
            "backfill_complete" => false,
            "families_completed" => ["lark_suite"]
          },
          %{
            "phase" => "complete",
            "failed" => 1,
            "backfill_complete" => true,
            "families_completed" => ["lark_suite", "slack"]
          },
          %{
            "phase" => "complete",
            "failed" => 0,
            "backfill_complete" => true,
            "families_completed" => ["lark_suite"]
          },
          %{
            "phase" => "complete",
            "failed" => 0,
            "backfill_complete" => true,
            "families_completed" => ["lark_suite", "slack"],
            "manual_pause" => true
          },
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
            "requires_rescan" => true
          },
          %{
            "phase" => "complete",
            "failed" => 0,
            "backfill_complete" => true,
            "families_completed" => ["lark_suite", "slack"],
            "requires_rescan" => nil
          }
        ] do
      assert :ok = CutoverMarkers.record("channel_context_table_v1", bad_ev)
      refute TriageProductRuntime.channel_context_writes_enabled?()
      refute Knowledge.channel_context_writes_enabled?()
    end

    # 5. Strict complete marker -> true; pause_writes disables and resume_writes restores cleanly
    assert :ok =
             CutoverMarkers.record("channel_context_table_v1", %{
               "phase" => "complete",
               "failed" => 0,
               "backfill_complete" => true,
               "families_completed" => ["lark_suite", "slack"]
             })

    assert TriageProductRuntime.channel_context_writes_enabled?()
    assert Knowledge.channel_context_writes_enabled?()

    assert {:ok, :paused} = SalixStore.ChannelContextBackfill.pause_writes()
    refute TriageProductRuntime.channel_context_writes_enabled?()
    refute Knowledge.channel_context_writes_enabled?()

    assert {:ok, :complete} = SalixStore.ChannelContextBackfill.resume_writes()
    assert TriageProductRuntime.channel_context_writes_enabled?()
    assert Knowledge.channel_context_writes_enabled?()

    _ = ctx
  end

  test "full production GroupTriage.process_batch -> persist_context IM path: paused 0-write, active channel isolation, external block, mid-flight S3 disable, and missing/mismatched channel rejection",
       ctx do
    conn_id = "con_e2e_1"
    put_slack_connect(ctx, conn_id)
    t0 = ~U[2026-02-03 00:00:00.000000Z]
    t0_ms = DateTime.to_unix(t0, :millisecond)

    assert {:ok, _} =
             SlackGroupTriage.upsert_source(
               %{
                 tenant_id: ctx.tenant_id,
                 provider: "slack",
                 connect_id: conn_id,
                 group_id: ctx.group_id,
                 router_agent_id: ctx.router_id,
                 enabled: true,
                 knowledge_project_id: ctx.project_id
               },
               now: t0
             )

    assert {:ok, _ch_a} =
             SlackGroupTriage.add_or_enable_chat(
               %{
                 tenant_id: ctx.tenant_id,
                 provider: "slack",
                 connect_id: conn_id,
                 group_id: ctx.group_id,
                 chat_id: "C_E2E_A",
                 chat_name: "e2e-a",
                 knowledge_project_id: ctx.project_id
               },
               now: t0
             )

    assert {:ok, _ch_b} =
             SlackGroupTriage.add_or_enable_chat(
               %{
                 tenant_id: ctx.tenant_id,
                 provider: "slack",
                 connect_id: conn_id,
                 group_id: ctx.group_id,
                 chat_id: "C_E2E_B",
                 chat_name: "e2e-b",
                 knowledge_project_id: ctx.project_id
               },
               now: t0
             )

    scope = {:ok, %{project_id: ctx.project_id, agent_id: "agent-1"}}
    SystemsRuntime.put_env(:salix_im, :group_triage_evaluator, CaptureEvaluator)

    msg_ts_sec = div(t0_ms + 10_000, 1000)
    msg_id_a = "#{msg_ts_sec}.000100"

    batch_a = %{
      id: "sgb_e2e_a",
      tenant_id: ctx.tenant_id,
      group_id: ctx.group_id,
      provider: "slack",
      connect_id: conn_id,
      router_agent_id: ctx.router_id,
      chat_id: "C_E2E_A",
      chat_name: "e2e-a",
      thread_key: msg_id_a,
      thread_root_id: msg_id_a,
      target_message_id: msg_id_a,
      target_message_text: "部署策略 仅内部灰度",
      message_ids: [msg_id_a],
      messages_json: [
        %{
          "message_id" => msg_id_a,
          "sender_id" => "U_INT_1",
          "text" => "部署策略 仅内部灰度",
          "sent_at_ms" => t0_ms + 10_000,
          "sent_at_verified" => true
        }
      ],
      state: "claimed",
      lease_holder: "w1",
      task_conversation_id: nil,
      task_title: nil,
      reply_text: nil,
      reason_code: nil
    }

    batch_b = %{batch_a | id: "sgb_e2e_b", chat_id: "C_E2E_B", chat_name: "e2e-b"}

    internal_provider_call = fn _prov, _ten, _conn, method, params ->
      case method do
        "conversations.info" ->
          {:ok,
           %{
             "id" => params["channel"] || "C_E2E_A",
             "is_channel" => true,
             "is_ext_shared" => false,
             "is_shared" => false,
             "is_org_shared" => false
           }}

        "conversations.members" ->
          {:ok, ["U_INT_1"]}

        "users.info" ->
          {:ok,
           %{
             "id" => "U_INT_1",
             "team_id" => "T_WS_1",
             "is_restricted" => false,
             "is_ultra_restricted" => false
           }}

        "conversations.history" ->
          {:ok,
           [
             %{
               "ts" => msg_id_a,
               "user" => "U_INT_1",
               "text" => "部署策略 仅内部灰度"
             }
           ]}

        "conversations.replies" ->
          {:ok,
           [
             %{
               "ts" => msg_id_a,
               "user" => "U_INT_1",
               "text" => "部署策略 仅内部灰度"
             }
           ]}

        "chat.postMessage" ->
          {:ok, %{"ts" => "#{msg_ts_sec + 1}.000100"}}

        _other ->
          {:ok, %{}}
      end
    end

    parent = self()

    eval_with_candidate = fn req, _id ->
      send(parent, {:eval_knowledge, req["team_knowledge"] || []})

      {:ok,
       %{
         "kind" => "silence",
         "reason_code" => "no_useful_addition",
         "context_candidates" => [
           %{
             "kind" => "decision",
             "subject" => "部署策略",
             "value" => "仅内部灰度",
             "confidence" => "explicit",
             "source_message_ids" => [msg_id_a]
           }
         ]
       }}
    end

    :persistent_term.put({CaptureEvaluator, :eval_fn}, eval_with_candidate)

    base_opts = [
      voice: :triage,
      knowledge_scope: scope,
      provider_call: internal_provider_call,
      intake_gate: fn _, _ -> :pass end
    ]

    # 1. Marker paused: full process_batch -> persist_context writes 0 channel AND 0 project rows!
    assert {:ok, :paused} = SalixStore.ChannelContextBackfill.pause_writes()
    outcome_s1 = GroupTriage.process_batch(batch_a, base_opts)
    assert outcome_s1.state == "applied"
    assert :ok = GroupTriage.persist_context(batch_a, outcome_s1, base_opts)
    assert_received {:eval_knowledge, []}

    %{rows: [[total_stage1]]} =
      Repo.query!(
        "SELECT (SELECT count(*)::bigint FROM triage_context_entries WHERE project_id = $1) + (SELECT count(*)::bigint FROM triage_channel_context_entries WHERE project_id = $1)",
        [ctx.project_id]
      )

    assert total_stage1 == 0

    # 2. Complete channel_context_table_v1 marker: full process_batch captures channel snapshot,
    # attaches context_write, persist_context writes channel row into triage_channel_context_entries!
    assert :ok =
             CutoverMarkers.record("channel_context_table_v1", %{
               "phase" => "complete",
               "failed" => 0,
               "backfill_complete" => true,
               "families_completed" => ["lark_suite", "slack"]
             })

    outcome_s2 = GroupTriage.process_batch(batch_a, base_opts)
    assert outcome_s2.state == "applied"
    assert is_map(outcome_s2[:context_write][:channel])
    assert outcome_s2[:context_write][:channel].channel_key == "slack:C_E2E_A"
    assert outcome_s2[:context_write][:channel].connect_resync_epoch == 0
    assert :ok = GroupTriage.persist_context(batch_a, outcome_s2, base_opts)
    assert_received {:eval_knowledge, _}

    # 3. Same-channel full process_batch receives the channel fact in evaluator's team_knowledge!
    _ = GroupTriage.process_batch(batch_a, base_opts)
    assert_received {:eval_knowledge, seen_a}
    assert Enum.any?(seen_a, &(&1["subject"] == "部署策略" and &1["value"] == "仅内部灰度"))

    # 4. Cross-channel B full process_batch sees [] (strict channel isolation!)
    _ = GroupTriage.process_batch(batch_b, base_opts)
    assert_received {:eval_knowledge, []}

    # 5. External chat full process_batch sees [] and attaches NO context_write
    ext_provider_call = fn prov, ten, conn, method, params ->
      case method do
        "conversations.info" ->
          {:ok, %{"id" => "C_E2E_A", "is_channel" => true, "is_ext_shared" => true}}

        _ ->
          internal_provider_call.(prov, ten, conn, method, params)
      end
    end

    outcome_ext =
      GroupTriage.process_batch(
        batch_a,
        Keyword.put(base_opts, :provider_call, ext_provider_call)
      )

    assert_received {:eval_knowledge, []}
    assert outcome_ext[:context_write] == nil

    # 6. persist_context strictly rejects missing or mismatched channel snapshot (never falls back to project write!)
    bad_cand = [candidate("非法回退", "不应入库", "slack://T/C_E2E_A/99", t0_ms + 20_000)]

    assert :ok =
             GroupTriage.persist_context(
               batch_a,
               %{context_write: %{scope: scope, candidates: bad_cand}},
               base_opts
             )

    assert :ok =
             GroupTriage.persist_context(
               batch_a,
               %{
                 context_write: %{
                   scope: scope,
                   channel: %{
                     outcome_s2.context_write.channel
                     | chat_id: "C_E2E_B",
                       channel_key: "slack:C_E2E_B"
                   },
                   candidates: bad_cand
                 }
               },
               base_opts
             )

    %{rows: [[bad_count]]} =
      Repo.query!(
        "SELECT (SELECT count(*)::bigint FROM triage_context_entries WHERE project_id = $1 AND payload->>'subject' = '非法回退') + (SELECT count(*)::bigint FROM triage_channel_context_entries WHERE project_id = $1 AND payload->>'subject' = '非法回退')",
        [ctx.project_id]
      )

    assert bad_count == 0

    # 6b. P1-4: Legacy connect with NO knowledge_resync_epoch (nil -> 0): full disable + re-enable
    # (epoch nil -> 1 -> 2) DURING context_reader MUST be caught by verify_post_read_connect (no nil wildcard)!
    full_cycle_reader = fn proj_id, read_opts ->
      res = TriageProductRuntime.list_active_context(proj_id, read_opts)

      assert :ok =
               ProviderConnects.disable_im_connect(ctx.tenant_id, ctx.group_id, conn_id,
                 now: ~U[2026-02-03 01:00:00.000000Z]
               )

      assert :ok =
               ProviderConnects.enable_im_connect(ctx.tenant_id, ctx.group_id, conn_id,
                 now: ~U[2026-02-03 02:00:00.000000Z]
               )

      res
    end

    outcome_nil_epoch_cycle =
      GroupTriage.process_batch(
        batch_a,
        Keyword.put(base_opts, :context_reader, full_cycle_reader)
      )

    assert_received {:eval_knowledge, []}
    assert outcome_nil_epoch_cycle[:context_write] == nil

    # 7. Mid-flight S3 disable + PG resync failure DURING Knowledge.read_for_batch
    # blocks BOTH read (post-read verify_post_read_connect drops team_knowledge) AND write (pre_commit_live_check)!
    mid_flight_reader = fn proj_id, read_opts ->
      res = TriageProductRuntime.list_active_context(proj_id, read_opts)

      assert {:error, :pg_down} =
               ProviderConnects.disable_im_connect(
                 ctx.tenant_id,
                 ctx.group_id,
                 conn_id,
                 resync_fn: fn _, _, _, _ -> {:error, :pg_down} end
               )

      res
    end

    outcome_mid_flight =
      GroupTriage.process_batch(
        batch_a,
        Keyword.put(base_opts, :context_reader, mid_flight_reader)
      )

    assert_received {:eval_knowledge, []}
    assert outcome_mid_flight[:context_write] == nil

    # Subsequent batch on already-disabled connect is rejected before evaluation
    outcome_disabled = GroupTriage.process_batch(batch_a, base_opts)
    assert outcome_disabled.state == "failed"
    assert outcome_disabled[:context_write] == nil
    refute_received {:eval_knowledge, _}

    # Write side: even with pre-captured outcome_s2 snapshot, persist_context refuses to write!
    mid_cand = [candidate("中途禁用写入", "必须拦截", "slack://T/C_E2E_A/100", t0_ms + 30_000)]

    assert :ok =
             GroupTriage.persist_context(
               batch_a,
               %{
                 context_write: %{
                   scope: scope,
                   channel: outcome_s2.context_write.channel,
                   candidates: mid_cand
                 }
               },
               base_opts
             )

    %{rows: [[mid_count]]} =
      Repo.query!(
        "SELECT (SELECT count(*)::bigint FROM triage_context_entries WHERE project_id = $1 AND payload->>'subject' = '中途禁用写入') + (SELECT count(*)::bigint FROM triage_channel_context_entries WHERE project_id = $1 AND payload->>'subject' = '中途禁用写入')",
        [ctx.project_id]
      )

    assert mid_count == 0
  end

  describe "pending connect auto-convergence" do
    defp setup_mixed_version_env(ctx, conn_id, chat_id, t0) do
      put_slack_connect(ctx, conn_id)

      assert {:ok, _} =
               SlackGroupTriage.upsert_source(
                 %{
                   tenant_id: ctx.tenant_id,
                   provider: "slack",
                   connect_id: conn_id,
                   group_id: ctx.group_id,
                   router_agent_id: ctx.router_id,
                   enabled: true,
                   knowledge_project_id: ctx.project_id
                 },
                 now: t0
               )

      assert {:ok, ch} =
               SlackGroupTriage.add_or_enable_chat(
                 %{
                   tenant_id: ctx.tenant_id,
                   provider: "slack",
                   connect_id: conn_id,
                   group_id: ctx.group_id,
                   chat_id: chat_id,
                   chat_name: chat_id,
                   knowledge_project_id: ctx.project_id
                 },
                 now: t0
               )

      t0_ms = DateTime.to_unix(t0, :millisecond)
      msg_ts_sec = div(t0_ms + 10_000, 1000)
      msg_id = "#{msg_ts_sec}.000100"

      internal_provider_call = fn _prov, _ten, _conn, method, params ->
        case method do
          "conversations.info" ->
            {:ok,
             %{
               "id" => params["channel"] || chat_id,
               "is_channel" => true,
               "is_ext_shared" => false,
               "is_shared" => false,
               "is_org_shared" => false
             }}

          "conversations.members" ->
            {:ok, ["U_INT_1"]}

          "users.info" ->
            {:ok,
             %{
               "id" => "U_INT_1",
               "team_id" => "T_WS_1",
               "is_restricted" => false,
               "is_ultra_restricted" => false
             }}

          "conversations.history" ->
            {:ok, [%{"ts" => msg_id, "user" => "U_INT_1", "text" => "发布流程 必须灰度"}]}

          "conversations.replies" ->
            {:ok, [%{"ts" => msg_id, "user" => "U_INT_1", "text" => "发布流程 必须灰度"}]}

          _other ->
            {:ok, %{}}
        end
      end

      parent = self()
      SystemsRuntime.put_env(:salix_im, :group_triage_evaluator, CaptureEvaluator)

      :persistent_term.put({CaptureEvaluator, :eval_fn}, fn req, _id ->
        send(parent, {:eval_knowledge, req["team_knowledge"] || []})

        {:ok,
         %{
           "kind" => "silence",
           "reason_code" => "no_useful_addition",
           "context_candidates" => [
             %{
               "kind" => "decision",
               "subject" => "新频道事实",
               "value" => "不应写入Stage1",
               "confidence" => "explicit",
               "source_message_ids" => [msg_id]
             }
           ]
         }}
      end)

      scope = {:ok, %{project_id: ctx.project_id, agent_id: "agent-1"}}

      base_opts = [
        voice: :triage,
        knowledge_scope: scope,
        provider_call: internal_provider_call,
        intake_gate: fn _, _ -> :pass end
      ]

      {ch, msg_id, t0_ms, scope, base_opts}
    end

    defp insert_claimed_slack_batch!(ctx, conn_id, chat_id, msg_id, t0_ms) do
      claim_at = SystemsClock.utc_now() |> DateTime.to_naive()
      append_at = NaiveDateTime.add(claim_at, -15, :second)

      {:ok, :appended, batch_id} =
        SlackGroupTriage.append_ambient_message(
          %{
            tenant_id: ctx.tenant_id,
            provider: "slack",
            connect_id: conn_id,
            group_id: ctx.group_id,
            router_agent_id: ctx.router_id,
            chat_id: chat_id,
            chat_name: chat_id,
            thread_key: msg_id
          },
          %{
            message_id: msg_id,
            sender_id: "U_INT_1",
            text: "发布流程 必须灰度",
            sent_at_ms: t0_ms + 10_000,
            sent_at_verified: true
          },
          now: append_at
        )

      {:ok, [claimed]} =
        SlackGroupTriage.claim_due_batches(
          "worker-mix",
          1,
          now: claim_at
        )

      assert claimed.id == batch_id
      claimed
    end

    test "Case A: N disable -> N-1 enable -> N auto-converges pending=false without staling batch",
         ctx do
      conn_id = "con_mix_a"
      t0 = ~U[2026-02-10 00:00:00.000000Z]

      {_ch, msg_id, t0_ms, _scope, base_opts} =
        setup_mixed_version_env(ctx, conn_id, "C_MIX_A", t0)

      # Seed historical project-scoped fact
      assert {:ok, _} =
               TriageProductRuntime.record_group_triage_context(
                 ctx.project_id,
                 "agent-1",
                 "b-legacy-proj",
                 [candidate("发布流程", "先灰度10%", "slack://T/C_MIX_A/0", t0_ms + 1_000)]
               )

      # 1. Node N disables connect -> PG last_resync_epoch=1, S3 disabled_at!=nil, epoch=1, pending=true
      assert :ok =
               ProviderConnects.disable_im_connect(ctx.tenant_id, ctx.group_id, conn_id,
                 now: ~U[2026-02-10 01:00:00.000000Z]
               )

      # 2. Baseline N-1 enables connect -> ONLY deletes disabled_at, leaving pending=true & epoch=1!
      connect_key = Keys.ctl_im_connect(ctx.group_id, conn_id)

      assert {:ok, n1_rec} =
               CasRecord.update(connect_key, fn rec ->
                 Map.delete(rec, "disabled_at")
               end)

      assert is_nil(n1_rec["disabled_at"])
      assert n1_rec["knowledge_resync_pending"] == true
      assert n1_rec["knowledge_resync_epoch"] == 1

      # 3. Node N runs GroupTriage.process_batch while marker is paused WITHOUT calling enable_im_connect
      assert {:ok, :paused} = SalixStore.ChannelContextBackfill.pause_writes()

      claimed = insert_claimed_slack_batch!(ctx, conn_id, "C_MIX_A", msg_id, t0_ms)

      outcome = GroupTriage.process_batch(claimed, base_opts)
      assert outcome.state == "applied"
      assert :ok = GroupTriage.persist_context(claimed, outcome, base_opts)

      # Evaluator immediately received historical project fact!
      assert_received {:eval_knowledge, seen}
      assert Enum.any?(seen, &(&1["subject"] == "发布流程" and &1["value"] == "先灰度10%"))

      # S3 converged to pending=false with epoch STILL 1 (no extra epoch bump!)
      {:ok, converged} = CasRecord.get(connect_key)
      assert converged["knowledge_resync_pending"] == false
      assert converged["knowledge_resync_epoch"] == 1

      # Paused marker wrote 0 channel rows
      %{rows: [[ch_cnt]]} =
        Repo.query!(
          "SELECT count(*)::bigint FROM triage_channel_context_entries WHERE project_id = $1",
          [ctx.project_id]
        )

      assert ch_cnt == 0

      # Current batch was NOT staled in PG
      %{rows: [[batch_state]]} =
        Repo.query!("SELECT state FROM slack_group_triage_batches WHERE id = $1", [claimed.id])

      assert batch_state == "claimed"
    end

    test "Case B: PG outage stays fail-closed then recovery revokes old rows and spares current batch",
         ctx do
      conn_id = "con_mix_b"
      t0 = ~U[2026-02-11 00:00:00.000000Z]

      {ch, msg_id, t0_ms, _scope, base_opts} =
        setup_mixed_version_env(ctx, conn_id, "C_MIX_B", t0)

      # Write an active channel fact under gen=1 before disable
      snap1 = %{
        tenant_id: ctx.tenant_id,
        provider: "slack",
        connect_id: conn_id,
        chat_id: "C_MIX_B",
        channel_key: "slack:C_MIX_B",
        authority_generation: ch.authority_generation
      }

      assert {:ok, %{"entries" => [%{"entry_id" => old_ch_entry_id}]}} =
               TriageProductRuntime.record_group_triage_context(
                 ctx.project_id,
                 "agent-1",
                 "b-pre-dis-b",
                 [candidate("发布流程", "旧频道值", "slack://T/C_MIX_B/0", t0_ms + 1_000)],
                 channel: snap1
               )

      # 1. Node N disables connect while PG is down -> last_resync_epoch stays 0, S3 epoch=1, pending=true
      assert {:error, :pg_down} =
               ProviderConnects.disable_im_connect(ctx.tenant_id, ctx.group_id, conn_id,
                 resync_fn: fn _, _, _, _ -> {:error, :pg_down} end
               )

      # 2. Baseline N-1 deletes disabled_at (leaving pending=true, epoch=1)
      connect_key = Keys.ctl_im_connect(ctx.group_id, conn_id)

      assert {:ok, _} =
               CasRecord.update(connect_key, fn rec ->
                 Map.delete(rec, "disabled_at")
               end)

      # Create current claimed batch + another unsettled collecting batch
      claimed = insert_claimed_slack_batch!(ctx, conn_id, "C_MIX_B", msg_id, t0_ms)

      {:ok, :appended, other_batch_id} =
        SlackGroupTriage.append_ambient_message(
          %{
            tenant_id: ctx.tenant_id,
            provider: "slack",
            connect_id: conn_id,
            group_id: ctx.group_id,
            router_agent_id: ctx.router_id,
            chat_id: "C_MIX_B",
            chat_name: "C_MIX_B",
            thread_key: "other_thread"
          },
          %{
            message_id: "other_m1",
            sender_id: "U_INT_1",
            text: "hello",
            sent_at_ms: t0_ms + 20_000
          },
          now: ~N[2026-02-11 01:05:00.000000]
        )

      # 3. While PG resync still fails, process_batch stays strictly fail-closed (pending=true, knowledge=[])
      _ =
        GroupTriage.process_batch(
          claimed,
          Keyword.put(base_opts, :resync_fn, fn _, _, _, _ -> {:error, :pg_still_down} end)
        )

      assert_received {:eval_knowledge, []}
      {:ok, still_pending} = CasRecord.get(connect_key)
      assert still_pending["knowledge_resync_pending"] == true

      # 4. PG recovers -> process_batch auto-converges: last_resync_epoch=1, old channel row revoked,
      # other_batch staled, current claimed batch NOT staled, and S3 pending=false!
      outcome_ok = GroupTriage.process_batch(claimed, base_opts)
      assert outcome_ok.state == "applied"
      assert_received {:eval_knowledge, []}

      {:ok, converged} = CasRecord.get(connect_key)
      assert converged["knowledge_resync_pending"] == false
      assert converged["knowledge_resync_epoch"] == 1

      assert {:ok, []} =
               TriageProductRuntime.list_context(ctx.project_id, entry_id: old_ch_entry_id)

      %{rows: [[revoked_state, revoked_payload, revoked_at]]} =
        Repo.query!(
          "SELECT state, payload, resolved_at FROM triage_channel_context_entries WHERE project_id = $1 AND entry_id = $2",
          [ctx.project_id, old_ch_entry_id]
        )

      assert revoked_state == "resolved"
      assert revoked_at != nil
      assert revoked_payload["resolved_reason"] == "source_authority_stale"

      %{rows: [[cur_state]]} =
        Repo.query!("SELECT state FROM slack_group_triage_batches WHERE id = $1", [claimed.id])

      assert cur_state == "claimed"

      %{rows: [[other_state]]} =
        Repo.query!("SELECT state FROM slack_group_triage_batches WHERE id = $1", [other_batch_id])

      assert other_state == "stale"

      %{rows: [[last_epoch]]} =
        Repo.query!(
          "SELECT last_resync_epoch FROM slack_group_triage_sources WHERE tenant_id = $1 AND connect_id = $2",
          [ctx.tenant_id, conn_id]
        )

      assert last_epoch == 1
    end

    test "Case C: concurrent re-disable to epoch=2 blocks stale epoch=1 auto-convergence unlock",
         ctx do
      conn_id = "con_mix_c"
      t0 = ~U[2026-02-12 00:00:00.000000Z]

      {_ch, msg_id, t0_ms, _scope, base_opts} =
        setup_mixed_version_env(ctx, conn_id, "C_MIX_C", t0)

      assert :ok =
               ProviderConnects.disable_im_connect(ctx.tenant_id, ctx.group_id, conn_id,
                 now: ~U[2026-02-12 01:00:00.000000Z]
               )

      connect_key = Keys.ctl_im_connect(ctx.group_id, conn_id)

      assert {:ok, _} =
               CasRecord.update(connect_key, fn rec ->
                 Map.delete(rec, "disabled_at")
               end)

      claimed = insert_claimed_slack_batch!(ctx, conn_id, "C_MIX_C", msg_id, t0_ms)

      # Inject a concurrent disable_im_connect (epoch 1 -> 2, disabled_at != nil, pending=true)
      # right inside the epoch=1 auto-convergence resync step before S3 unlock!
      raced = :atomics.new(1, signed: true)

      racing_resync_fn = fn t_id, prov, c_id, ep ->
        res = SalixIM.GroupTriage.store(prov).resync_connect_authority(t_id, prov, c_id, ep)

        if ep == 1 and :atomics.compare_exchange(raced, 1, 0, 1) == :ok do
          assert :ok =
                   ProviderConnects.disable_im_connect(ctx.tenant_id, ctx.group_id, conn_id,
                     now: ~U[2026-02-12 02:05:00.000000Z]
                   )
        end

        res
      end

      outcome_c =
        GroupTriage.process_batch(claimed, Keyword.put(base_opts, :resync_fn, racing_resync_fn))

      assert outcome_c.state == "stale"
      assert outcome_c.reason_code == "source_disabled"
      refute_received {:eval_knowledge, _}
      assert :atomics.get(raced, 1) == 1

      # S3 MUST remain disabled with epoch=2 and pending=true (old epoch=1 NEVER unlocked it!)
      {:ok, final_rec} = CasRecord.get(connect_key)
      assert final_rec["disabled_at"] != nil
      assert final_rec["knowledge_resync_epoch"] == 2
      assert final_rec["knowledge_resync_pending"] == true
    end

    test "Case D: epoch=2 disable before epoch=1 completer -> refuses exemption, 0 eval/reactions; active control fires eyes",
         ctx do
      conn_id = "con_mix_d"
      t0 = ~U[2026-02-13 00:00:00.000000Z]

      {_ch, msg_id, t0_ms, _scope, base_opts} =
        setup_mixed_version_env(ctx, conn_id, "C_MIX_D", t0)

      # Evaluator returns an "eyes" reaction (valid under standard Slack emoji catalog)
      eval_calls = :atomics.new(1, signed: true)

      :persistent_term.put({CaptureEvaluator, :eval_fn}, fn _req, _id ->
        :atomics.add(eval_calls, 1, 1)
        {:ok, %{"kind" => "reaction", "emoji_type" => "eyes"}}
      end)

      reaction_calls = :atomics.new(1, signed: true)
      orig_provider_call = Keyword.fetch!(base_opts, :provider_call)

      counting_provider_call = fn prov, ten, conn, method, params ->
        if method == "reactions.add" do
          :atomics.add(reaction_calls, 1, 1)
          {:ok, %{}}
        else
          orig_provider_call.(prov, ten, conn, method, params)
        end
      end

      # 0. Positive active control: same "eyes" evaluator on an active connect fires reactions.add == 1
      control_batch = insert_claimed_slack_batch!(ctx, conn_id, "C_MIX_D", msg_id, t0_ms)

      control_outcome =
        GroupTriage.process_batch(
          control_batch,
          Keyword.put(base_opts, :provider_call, counting_provider_call)
        )

      assert control_outcome.state == "applied"
      assert control_outcome.decision_kind == "reaction"
      assert :atomics.get(eval_calls, 1) == 1
      assert :atomics.get(reaction_calls, 1) == 1

      # Reset counters for the race test
      :atomics.put(eval_calls, 1, 0)
      :atomics.put(reaction_calls, 1, 0)

      # 1. N disable (epoch=1, pending=true) -> N-1 deletes disabled_at
      assert :ok =
               ProviderConnects.disable_im_connect(ctx.tenant_id, ctx.group_id, conn_id,
                 now: ~U[2026-02-13 01:00:00.000000Z]
               )

      connect_key = Keys.ctl_im_connect(ctx.group_id, conn_id)

      assert {:ok, _} =
               CasRecord.update(connect_key, fn rec ->
                 Map.delete(rec, "disabled_at")
               end)

      msg_id_2 = "#{div(t0_ms + 20_000, 1000)}.000200"
      claimed = insert_claimed_slack_batch!(ctx, conn_id, "C_MIX_D", msg_id_2, t0_ms + 10_000)
      parent = self()

      # 2. Before epoch=1 completer runs, second disable_im_connect commits S3 CAS
      # (disabled_at != nil, epoch=2, pending=true) and pauses BEFORE its PG resync_fn.
      # Send all intermediate observations to parent so assertions run OUTSIDE process_batch!
      racing_completer = fn t_id, g_id, c_id, resync_opts ->
        disable_task =
          Task.async(fn ->
            ProviderConnects.disable_im_connect(t_id, g_id, c_id,
              now: ~U[2026-02-13 02:00:00.000000Z],
              resync_fn: fn rt, rp, rc, rep ->
                send(parent, {:second_disable_s3_committed, rep})
                receive do: (:release_second_disable_pg -> :ok)
                SalixIM.GroupTriage.store(rp).resync_connect_authority(rt, rp, rc, rep)
              end
            )
          end)

        try do
          second_ep = receive(do: ({:second_disable_s3_committed, rep} -> rep))

          completer_res =
            ProviderConnects.complete_connect_knowledge_resync(t_id, g_id, c_id, resync_opts)

          %{rows: [[pre_release_epoch]]} =
            Repo.query!(
              "SELECT last_resync_epoch FROM slack_group_triage_sources WHERE tenant_id = $1 AND connect_id = $2",
              [t_id, c_id]
            )

          %{rows: [[pre_release_batch_state]]} =
            Repo.query!("SELECT state FROM slack_group_triage_batches WHERE id = $1", [claimed.id])

          send(disable_task.pid, :release_second_disable_pg)
          disable_res = Task.await(disable_task, :infinity)

          send(
            parent,
            {:case_d_probe,
             %{
               second_ep: second_ep,
               completer_res: completer_res,
               pre_release_epoch: pre_release_epoch,
               pre_release_batch_state: pre_release_batch_state,
               disable_res: disable_res
             }}
          )

          completer_res
        after
          send(disable_task.pid, :release_second_disable_pg)
        end
      end

      opts_d =
        base_opts
        |> Keyword.put(:provider_call, counting_provider_call)
        |> Keyword.put(:resync_completer, racing_completer)

      outcome_d = GroupTriage.process_batch(claimed, opts_d)

      # All intermediate assertions run OUTSIDE GroupTriage.process_batch (cannot be rescued!)
      assert_received {:case_d_probe, probe}
      assert probe.second_ep == 2
      assert probe.completer_res == {:error, :connect_changed}
      assert probe.pre_release_epoch == 1
      assert probe.pre_release_batch_state == "claimed"
      assert probe.disable_res == :ok

      # Assert all 5 hard post-conditions:
      %{rows: [[batch_state]]} =
        Repo.query!("SELECT state FROM slack_group_triage_batches WHERE id = $1", [claimed.id])

      assert batch_state == "stale"

      assert :refused ==
               SlackGroupTriage.confirm_send_authority(claimed, check_superseded: false)

      assert :atomics.get(eval_calls, 1) == 0
      assert :atomics.get(reaction_calls, 1) == 0
      assert outcome_d.state == "stale"
      assert outcome_d.reason_code == "source_disabled"

      {:ok, final_rec} = CasRecord.get(connect_key)
      assert final_rec["disabled_at"] != nil
      assert final_rec["knowledge_resync_epoch"] == 2
      assert final_rec["knowledge_resync_pending"] == true
    end

    test "Case E: connect deleted during resync -> :connect_changed, PG untouched, stale with 0 eval/reactions",
         ctx do
      conn_id = "con_mix_e"
      t0 = ~U[2026-02-14 00:00:00.000000Z]

      {_ch, msg_id, t0_ms, _scope, base_opts} =
        setup_mixed_version_env(ctx, conn_id, "C_MIX_E", t0)

      eval_calls = :atomics.new(1, signed: true)
      reaction_calls = :atomics.new(1, signed: true)

      :persistent_term.put({CaptureEvaluator, :eval_fn}, fn _req, _id ->
        :atomics.add(eval_calls, 1, 1)
        {:ok, %{"kind" => "reaction", "emoji_type" => "eyes"}}
      end)

      orig_provider_call = Keyword.fetch!(base_opts, :provider_call)

      counting_provider_call = fn prov, ten, conn, method, params ->
        if method == "reactions.add" do
          :atomics.add(reaction_calls, 1, 1)
          {:ok, %{}}
        else
          orig_provider_call.(prov, ten, conn, method, params)
        end
      end

      assert {:error, :pg_down} =
               ProviderConnects.disable_im_connect(ctx.tenant_id, ctx.group_id, conn_id,
                 resync_fn: fn _, _, _, _ -> {:error, :pg_down} end
               )

      connect_key = Keys.ctl_im_connect(ctx.group_id, conn_id)

      assert {:ok, _} =
               CasRecord.update(connect_key, fn rec ->
                 Map.delete(rec, "disabled_at")
               end)

      claimed = insert_claimed_slack_batch!(ctx, conn_id, "C_MIX_E", msg_id, t0_ms)
      parent = self()

      delete_racing_completer = fn t_id, g_id, c_id, resync_opts ->
        {:ok, _} =
          CasRecord.update(connect_key, fn rec ->
            Map.put(rec, "deleted_at", 9_999)
          end)

        completer_res =
          ProviderConnects.complete_connect_knowledge_resync(t_id, g_id, c_id, resync_opts)

        %{rows: [[pg_epoch, pg_retired]]} =
          Repo.query!(
            "SELECT last_resync_epoch, retired_at FROM slack_group_triage_sources WHERE tenant_id = $1 AND connect_id = $2",
            [t_id, c_id]
          )

        send(
          parent,
          {:case_e_probe,
           %{completer_res: completer_res, pg_epoch: pg_epoch, pg_retired: pg_retired}}
        )

        completer_res
      end

      opts_e =
        base_opts
        |> Keyword.put(:provider_call, counting_provider_call)
        |> Keyword.put(:resync_completer, delete_racing_completer)

      outcome_e = GroupTriage.process_batch(claimed, opts_e)

      assert_received {:case_e_probe, probe}
      assert probe.completer_res == {:error, :connect_changed}
      assert probe.pg_epoch == 0
      assert probe.pg_retired == nil

      assert outcome_e.state == "stale"
      assert outcome_e.reason_code == "source_disabled"
      assert :atomics.get(eval_calls, 1) == 0
      assert :atomics.get(reaction_calls, 1) == 0
    end

    test "Case F: S3 unreadable during/after resync -> never reuses stale rec, returns stale with 0 eval/reactions",
         ctx do
      conn_id = "con_mix_f"
      t0 = ~U[2026-02-15 00:00:00.000000Z]

      {_ch, msg_id, t0_ms, _scope, base_opts} =
        setup_mixed_version_env(ctx, conn_id, "C_MIX_F", t0)

      eval_calls = :atomics.new(1, signed: true)
      reaction_calls = :atomics.new(1, signed: true)

      :persistent_term.put({CaptureEvaluator, :eval_fn}, fn _req, _id ->
        :atomics.add(eval_calls, 1, 1)
        {:ok, %{"kind" => "reaction", "emoji_type" => "eyes"}}
      end)

      orig_provider_call = Keyword.fetch!(base_opts, :provider_call)

      counting_provider_call = fn prov, ten, conn, method, params ->
        if method == "reactions.add" do
          :atomics.add(reaction_calls, 1, 1)
          {:ok, %{}}
        else
          orig_provider_call.(prov, ten, conn, method, params)
        end
      end

      assert :ok =
               ProviderConnects.disable_im_connect(ctx.tenant_id, ctx.group_id, conn_id,
                 now: ~U[2026-02-15 01:00:00.000000Z]
               )

      connect_key = Keys.ctl_im_connect(ctx.group_id, conn_id)

      assert {:ok, _} =
               CasRecord.update(connect_key, fn rec ->
                 Map.delete(rec, "disabled_at")
               end)

      claimed = insert_claimed_slack_batch!(ctx, conn_id, "C_MIX_F", msg_id, t0_ms)

      s3_down_completer = fn t_id, g_id, c_id, resync_opts ->
        FaultyS3Store.set_get_hook(fn key, opts ->
          if key == connect_key do
            {:error, :s3_down}
          else
            SalixStore.S3.Fake.get(key, opts)
          end
        end)

        ProviderConnects.complete_connect_knowledge_resync(t_id, g_id, c_id, resync_opts)
      end

      opts_f =
        base_opts
        |> Keyword.put(:provider_call, counting_provider_call)
        |> Keyword.put(:resync_completer, s3_down_completer)

      outcome_f = GroupTriage.process_batch(claimed, opts_f)
      FaultyS3Store.clear_get_hook()

      assert outcome_f.state == "stale"
      assert outcome_f.reason_code == "source_disabled"
      assert :atomics.get(eval_calls, 1) == 0
      assert :atomics.get(reaction_calls, 1) == 0
    end
  end
end
