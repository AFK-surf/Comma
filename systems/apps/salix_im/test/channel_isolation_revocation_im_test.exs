defmodule SalixIM.ChannelIsolationRevocationIMTest do
  use SystemsClock.Case, async: false

  alias SalixIM.{GroupTriage, ProviderConnects}
  alias SalixIM.GroupTriage.Knowledge

  alias SalixStore.{
    CasRecord,
    Crypto,
    Ids,
    Keys,
    Repo,
    SlackGroupTriage,
    TriageProductRuntime
  }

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

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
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
      :persistent_term.erase({CaptureEvaluator, :eval_fn})

      for {app, key, prev} <- [
            {:salix_store, :s3_backend, prev_s3},
            {:salix_im, :group_triage_scope, prev_scope},
            {:salix_im, :group_triage_evaluator, prev_eval}
          ] do
        case prev do
          {:ok, v} -> SystemsRuntime.put_env(app, key, v)
          :error -> SystemsRuntime.delete_env(app, key)
        end
      end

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

  defp insert_legacy_channel_entry!(project_id, snap, subject, value, source_ref, ts_ms) do
    entry_id = "legacy-im-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    payload = %{
      "knowledge_scope" => "channel",
      "channel_key" => snap.channel_key,
      "connect_id" => snap.connect_id,
      "authority_generation" => snap.authority_generation,
      "subject" => subject,
      "value" => value,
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

    Repo.query!(
      """
      INSERT INTO triage_channel_context_entries
        (entry_id, tenant_id, project_id, agent_id, provider, lark_provider, slack_provider,
         connect_id, chat_id, authority_generation, kind, subject_key, value_key, evidence_key, state, payload)
      VALUES ($1,$2,$3,'agent-1','slack',NULL,'slack',$4,$5,$6,'decision',$7,$8,$9,'active',$10)
      """,
      [
        entry_id,
        snap.tenant_id,
        project_id,
        snap.connect_id,
        snap.chat_id,
        snap.authority_generation,
        Crypto.hex(["im-subj", entry_id, subject]),
        Crypto.hex(["im-val", entry_id, value]),
        Crypto.hex(["im-ev", entry_id, source_ref]),
        payload
      ]
    )

    entry_id
  end

  test "PG outage during connect disable/enable stays fail-closed until retry unlocks", ctx do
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

    old_entry_id =
      insert_legacy_channel_entry!(
        ctx.project_id,
        snap1,
        "接口协议",
        "旧协议v1",
        "slack://T/C_CAS/1",
        t0_ms + 1_000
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

    # While pending=true, Knowledge.read_for_batch fails closed (persist_context is covered below).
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

    t1 = ~U[2026-02-01 01:00:00.000000Z]
    t1_ms = DateTime.to_unix(t1, :millisecond)

    assert :ok =
             ProviderConnects.enable_im_connect(ctx.tenant_id, ctx.group_id, conn_id, now: t1)

    {:ok, unlocked_rec} = CasRecord.get(Keys.ctl_im_connect(ctx.group_id, conn_id))
    assert unlocked_rec["knowledge_resync_pending"] == false
    assert unlocked_rec["knowledge_resync_epoch"] == 2

    %{rows: [[old_state]]} =
      Repo.query!(
        "SELECT state FROM triage_channel_context_entries WHERE project_id = $1 AND entry_id = $2",
        [ctx.project_id, old_entry_id]
      )

    assert old_state == "resolved"

    assert {:ok, %{chat: ch_unlocked}} =
             SlackGroupTriage.active_source_for_chat(ctx.tenant_id, "slack", conn_id, "C_CAS")

    assert ch_unlocked.authority_generation == 2
    assert ch_unlocked.min_evidence_at_ms == t1_ms

    # Replaying an older or same epoch does not revoke a newer fact.
    snap2 = %{snap1 | authority_generation: 2}

    new_entry_id =
      insert_legacy_channel_entry!(
        ctx.project_id,
        snap2,
        "接口协议",
        "新协议v2",
        "slack://T/C_CAS/2",
        t1_ms + 5_000
      )

    t3 = ~U[2026-02-01 03:00:00.000000Z]

    assert {:ok, :stale_epoch} =
             SlackGroupTriage.resync_connect_authority(ctx.tenant_id, "slack", conn_id, 1,
               now: t3
             )

    assert {:ok, :already_applied} =
             SlackGroupTriage.resync_connect_authority(ctx.tenant_id, "slack", conn_id, 2,
               now: t3
             )

    assert {:ok, [%{entry_id: ^new_entry_id}]} =
             TriageProductRuntime.list_active_context(ctx.project_id,
               channel: snap2,
               query: "接口协议"
             )
  end

  test "GroupTriage.process_batch -> persist_context: unified workspace writes, cross-channel read & supersede, an external chat reads and writes none, and paused/disabled guards",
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
          "sender_type" => "user",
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

    msg_ts_sec_b = div(t0_ms + 20_000, 1000)
    msg_id_b = "#{msg_ts_sec_b}.000200"

    batch_b = %{
      batch_a
      | id: "sgb_e2e_b",
        chat_id: "C_E2E_B",
        chat_name: "e2e-b",
        thread_key: msg_id_b,
        thread_root_id: msg_id_b,
        target_message_id: msg_id_b,
        target_message_text: "部署策略 全量灰度",
        message_ids: [msg_id_b],
        messages_json: [
          %{
            "message_id" => msg_id_b,
            "sender_id" => "U_INT_2",
            "sender_type" => "user",
            "text" => "部署策略 全量灰度",
            "sent_at_ms" => t0_ms + 20_000,
            "sent_at_verified" => true
          }
        ]
    }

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

    # 1. process_batch -> persist_context writes unified project knowledge into
    # triage_context_entries (0 rows in legacy channel table).
    outcome_s1 = GroupTriage.process_batch(batch_a, base_opts)
    assert outcome_s1.state == "applied"
    assert outcome_s1[:context_write][:connect_resync_epoch] == 0
    assert :ok = GroupTriage.persist_context(batch_a, outcome_s1, base_opts)
    assert_received {:eval_knowledge, []}

    %{rows: [[proj_count, ch_count]]} =
      Repo.query!(
        "SELECT (SELECT count(*)::bigint FROM triage_context_entries WHERE project_id = $1), (SELECT count(*)::bigint FROM triage_channel_context_entries WHERE project_id = $1)",
        [ctx.project_id]
      )

    assert proj_count == 1
    assert ch_count == 0

    # 2. Cross-channel B immediately reads Channel A's workspace knowledge and supersedes it with a newer timestamp.
    eval_b_update = fn req, _id ->
      send(parent, {:eval_knowledge, req["team_knowledge"] || []})

      {:ok,
       %{
         "kind" => "silence",
         "reason_code" => "no_useful_addition",
         "context_candidates" => [
           %{
             "kind" => "decision",
             "subject" => "部署策略",
             "value" => "全量灰度",
             "confidence" => "explicit",
             "source_message_ids" => [msg_id_b]
           }
         ]
       }}
    end

    :persistent_term.put({CaptureEvaluator, :eval_fn}, eval_b_update)
    outcome_b = GroupTriage.process_batch(batch_b, base_opts)
    assert_received {:eval_knowledge, seen_b}
    assert Enum.any?(seen_b, &(&1["subject"] == "部署策略" and &1["value"] == "仅内部灰度"))
    assert :ok = GroupTriage.persist_context(batch_b, outcome_b, base_opts)

    # Channel A now reads the superseded value from Channel B.
    :persistent_term.put({CaptureEvaluator, :eval_fn}, eval_with_candidate)
    _ = GroupTriage.process_batch(batch_a, base_opts)
    assert_received {:eval_knowledge, seen_a}
    assert Enum.any?(seen_a, &(&1["subject"] == "部署策略" and &1["value"] == "全量灰度"))

    # 3. An external chat is evaluated without workspace knowledge, and its candidates are not kept.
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

    assert_received {:eval_knowledge, seen_ext}
    assert outcome_ext.state == "applied"
    assert seen_ext == []
    assert outcome_ext[:context_write] == nil

    # 4. Paused voice, missing connect_resync_epoch, and mismatched epoch strictly write 0 rows.
    defmodule PausedVoice do
      @moduledoc false
      def triage_voice(_group_id), do: {:ok, :paused}
    end

    bad_cand = [candidate("非法回退", "不应入库", "slack://T/C_E2E_A/99", t0_ms + 30_000)]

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
                   connect_resync_epoch: 0,
                   candidates: bad_cand
                 }
               },
               Keyword.put(base_opts, :voice_port, PausedVoice)
             )

    assert :ok =
             GroupTriage.persist_context(
               batch_a,
               %{
                 context_write: %{
                   scope: scope,
                   connect_resync_epoch: 99,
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

    # 5. Mid-flight S3 disable + PG resync failure drops read knowledge and blocks stale epoch write.
    mid_flight_reader = fn proj_id, read_opts ->
      res = TriageProductRuntime.list_active_context(proj_id, read_opts)

      disable_res =
        ProviderConnects.disable_im_connect(ctx.tenant_id, ctx.group_id, conn_id,
          resync_fn: fn _, _, _, _ -> {:error, :pg_down} end
        )

      send(parent, {:mid_read, res, disable_res})
      res
    end

    outcome_mid =
      GroupTriage.process_batch(
        batch_a,
        Keyword.put(base_opts, :context_reader, mid_flight_reader)
      )

    assert_received {:mid_read, {:ok, [_ | _]}, {:error, :pg_down}}
    assert_received {:eval_knowledge, []}
    assert outcome_mid[:context_write] == nil

    mid_cand = [candidate("中途禁用写入", "必须拦截", "slack://T/C_E2E_A/100", t0_ms + 40_000)]

    assert :ok =
             GroupTriage.persist_context(
               batch_a,
               %{
                 context_write: %{
                   scope: scope,
                   connect_resync_epoch: 0,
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
end
