defmodule SalixIM.GroupTriageSyntheticTimestampTest do
  use SystemsClock.Case, async: false

  alias SalixIM.GroupTriage.{Knowledge, LarkSuite, Telegram}
  alias SalixStore.{GroupTriage, Repo, TriageProductRuntime}

  setup do
    Repo.query!(
      "WITH _b AS (DELETE FROM lark_suite_triage_batches), _c AS (DELETE FROM lark_suite_triage_chats) DELETE FROM lark_suite_triage_sources"
    )

    project_id = "prj_synth_ts_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    on_exit(fn ->
      Repo.query!("DELETE FROM triage_context_entries WHERE project_id = $1", [project_id])
    end)

    {:ok, project_id: project_id}
  end

  test "LarkSuite and Telegram messages emit message_ts only when sent_at_verified is true, keeping missing/unverified N-1 timestamps fail-closed",
       %{project_id: project_id} do
    tenant_id = "tnt_synth_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    group_id = "grp_synth_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    router_id = "agt_synth_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    # Seed an active fact with a real platform timestamp.
    assert {:ok, %{"active_count" => 1, "entries" => [%{"disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               project_id,
               router_id,
               "seed_real_ts",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "上线窗口",
                   "value" => "每周二晚八点",
                   "confidence" => "explicit",
                   "source_refs" => ["feishu://con_fs/oc_1/om_real"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "feishu://con_fs/oc_1/om_real",
                       "actor_id" => "feishu:ou_real",
                       "message_ts" => "2025-12-01T10:00:00.000Z",
                       "ts_verified" => true
                     }
                   ]
                 }
               ]
             )

    # 1. LarkSuite (Feishu) adapter with missing/invalid create_time
    assert {:ok, _} =
             GroupTriage.upsert_source(%{
               tenant_id: tenant_id,
               provider: "feishu",
               connect_id: "con_fs",
               group_id: group_id,
               router_agent_id: router_id,
               enabled: true,
               updated_by: "usr_admin"
             })

    assert {:ok, _} =
             GroupTriage.add_or_enable_chat(%{
               tenant_id: tenant_id,
               provider: "feishu",
               connect_id: "con_fs",
               group_id: group_id,
               chat_id: "oc_1",
               chat_name: "研发群"
             })

    feishu_connect = %{
      "provider" => "feishu",
      "tenant_id" => tenant_id,
      "connect_id" => "con_fs",
      "bot_open_id" => "ou_bot_fs",
      "owner_only" => false
    }

    assert :ok =
             LarkSuite.observe_ambient(
               "feishu",
               feishu_connect,
               %{
                 "chat_type" => "group",
                 "chat_id" => "oc_1",
                 "message_id" => "om_missing_ts",
                 "message_type" => "text",
                 "content" => Jason.encode!(%{"text" => "改为周五上线"}),
                 "create_time" => "not-a-timestamp"
               },
               %{"sender_type" => "user", "sender_id" => %{"open_id" => "ou_u1"}}
             )

    {:ok, [feishu_batch]} =
      GroupTriage.claim_due_batches("w_fs", 8,
        now: DateTime.add(SystemsClock.utc_now(), 30, :second)
      )

    assert [fs_msg = %{"message_id" => "om_missing_ts"}] = feishu_batch.messages_json
    refute Map.has_key?(fs_msg, "sent_at_verified")

    [feishu_cand] =
      Knowledge.validate_candidates(
        %{
          "context_candidates" => [
            %{
              "kind" => "decision",
              "subject" => "上线窗口",
              "value" => "改为周五上线",
              "confidence" => "explicit",
              "source_message_ids" => ["om_missing_ts"]
            }
          ]
        },
        feishu_batch
      )

    assert [%{"source_ref" => "feishu://con_fs/oc_1/om_missing_ts"} = fs_attr] =
             feishu_cand["source_attribution"]

    refute Map.has_key?(fs_attr, "message_ts")

    assert {:ok, %{"active_count" => 0, "entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               project_id,
               router_id,
               feishu_batch.id,
               [feishu_cand]
             )

    # 2. Telegram adapter with missing/invalid date
    assert {:ok, _} =
             GroupTriage.upsert_source(%{
               tenant_id: tenant_id,
               provider: "telegram",
               connect_id: "con_tg",
               group_id: group_id,
               router_agent_id: router_id,
               enabled: true,
               updated_by: "usr_admin"
             })

    assert {:ok, _} =
             GroupTriage.add_or_enable_chat(%{
               tenant_id: tenant_id,
               provider: "telegram",
               connect_id: "con_tg",
               group_id: group_id,
               chat_id: "-10099",
               chat_name: "TG 研发群"
             })

    tg_connect = %{
      "provider" => "telegram",
      "tenant_id" => tenant_id,
      "connect_id" => "con_tg",
      "bot_user_id" => "9001",
      "owner_only" => false
    }

    assert :ok =
             Telegram.observe_telegram(tg_connect, %{
               "message_id" => 777,
               "chat" => %{"id" => -10099, "type" => "supergroup"},
               "from" => %{"id" => 42, "is_bot" => false, "first_name" => "Alice"},
               "text" => "改为周六上线",
               "date" => 0
             })

    {:ok, [tg_batch]} =
      GroupTriage.claim_due_batches("w_tg", 8,
        now: DateTime.add(SystemsClock.utc_now(), 60, :second)
      )

    assert [tg_msg = %{"message_id" => "777"}] = tg_batch.messages_json
    refute Map.has_key?(tg_msg, "sent_at_verified")

    [tg_cand] =
      Knowledge.validate_candidates(
        %{
          "context_candidates" => [
            %{
              "kind" => "decision",
              "subject" => "上线窗口",
              "value" => "改为周六上线",
              "confidence" => "explicit",
              "source_message_ids" => ["777"]
            }
          ]
        },
        tg_batch
      )

    assert [%{"source_ref" => "telegram://con_tg/-10099/777"} = tg_attr] =
             tg_cand["source_attribution"]

    refute Map.has_key?(tg_attr, "message_ts")

    assert {:ok, %{"active_count" => 0, "entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               project_id,
               router_id,
               tg_batch.id,
               [tg_cand]
             )

    # Original real-timestamp value remains active and untouched.
    assert {:ok, [active]} =
             TriageProductRuntime.list_active_context(project_id, query: "上线窗口")

    assert active.payload["value"] == "每周二晚八点"

    # 3. Cross-version N-1 -> N handoff: a legacy N-1 Feishu batch carries sent_at_ms
    # without sent_at_verified; N's Knowledge omits message_ts -> stale_ignored.
    n_minus_1_batch = %{
      id: "ltb_n_minus_1",
      provider: "feishu",
      connect_id: "con_fs",
      chat_id: "oc_1",
      messages_json: [
        %{
          "message_id" => "om_legacy_n1",
          "sender_id" => "ou_legacy",
          "sender_name" => "Legacy",
          "text" => "N-1 兜底时间",
          "sent_at_ms" => 1_790_000_000_000
        }
      ]
    }

    [legacy_cand] =
      Knowledge.validate_candidates(
        %{
          "context_candidates" => [
            %{
              "kind" => "decision",
              "subject" => "上线窗口",
              "value" => "N-1 误覆盖值",
              "confidence" => "explicit",
              "source_message_ids" => ["om_legacy_n1"]
            }
          ]
        },
        n_minus_1_batch
      )

    assert [%{"source_ref" => "feishu://con_fs/oc_1/om_legacy_n1"} = legacy_attr] =
             legacy_cand["source_attribution"]

    refute Map.has_key?(legacy_attr, "message_ts")

    assert {:ok, %{"active_count" => 0, "entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               project_id,
               router_id,
               "n_minus_1_handoff",
               [legacy_cand]
             )

    # 4. Valid platform create_time sets sent_at_verified: true and survives complete_batch round-trip.
    assert :ok =
             LarkSuite.observe_ambient(
               "feishu",
               feishu_connect,
               %{
                 "chat_type" => "group",
                 "chat_id" => "oc_1",
                 "message_id" => "om_verified_ts",
                 "message_type" => "text",
                 "content" => Jason.encode!(%{"text" => "确认周三晚八点上线"}),
                 "create_time" => "1764700000000"
               },
               %{"sender_type" => "user", "sender_id" => %{"open_id" => "ou_u2"}}
             )

    {:ok, [verified_batch]} =
      GroupTriage.claim_due_batches("w_verified", 8,
        now: DateTime.add(SystemsClock.utc_now(), 90, :second)
      )

    assert [%{"message_id" => "om_verified_ts", "sent_at_verified" => true}] =
             verified_batch.messages_json

    assert :ok =
             GroupTriage.complete_batch(
               verified_batch.id,
               "w_verified",
               %{
                 state: "applied",
                 decision_kind: "stay_silent",
                 messages_json: verified_batch.messages_json
               },
               now: DateTime.add(SystemsClock.utc_now(), 91, :second)
             )

    %{rows: [[stored_messages]]} =
      Repo.query!("SELECT messages_json FROM lark_suite_triage_batches WHERE id = $1", [
        verified_batch.id
      ])

    assert [%{"message_id" => "om_verified_ts", "sent_at_verified" => true}] = stored_messages
  end
end
