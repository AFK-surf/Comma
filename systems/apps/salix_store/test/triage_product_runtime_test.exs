defmodule SalixStore.TriageProductRuntimeTest do
  use ExUnit.Case, async: false

  alias SalixStore.{Crypto, Repo, TriageProductRuntime}

  setup do
    Repo.query!("TRUNCATE triage_context_entries")
    :ok
  end

  test "a long mixed-language query keeps its CJK terms and needs two matching terms" do
    insert_active_context!("office-door", "上海办公室厕所密码", "门锁密码本周已更新")
    insert_active_context!("digest", "Weekly digest", "Posted in slack")
    insert_active_context!("rollout", "Agent rollout", "Bot rollout finished")

    # 45 ASCII words and 39 CJK bigrams. Whichever script the collation sorts
    # first, a plain slice of the first 32 sorted terms loses the other one.
    task =
      "Agent bot backlog branch build cache channel check ci cleanup commit config " <>
        "context deploy diff docs draft fix flaky follow gate github issue job label " <>
        "lint log merge migrate monitor owner patch pipeline pr queue release repo " <>
        "review runner slack staging station summary sync thread " <>
        "查上海办公室厕所最新密码 请把发布流程整理成文档并同步给全体同事周五之前完成评审工作"

    assert {:ok, entries} = TriageProductRuntime.list_active_context("project-1", query: task)
    assert entries |> Enum.map(& &1.entry_id) |> Enum.sort() == ["office-door", "rollout"]

    # A query with one term still matches an entry with that one term.
    assert {:ok, [%{entry_id: "digest"}]} =
             TriageProductRuntime.list_active_context("project-1", query: "slack")
  end

  test "group triage auto-activates explicit new entries, supersedes on newer correction, blocks late stale arrivals, preserves provenance and updated_at on reinforcement/replay, and filters SQL reads before LIMIT" do
    # 1. Seed a project-scoped decision via group triage and a person-scoped row in the table.
    initial_decision = %{
      "kind" => "decision",
      "subject" => "发布日期",
      "value" => "每周一上午发布",
      "confidence" => "explicit",
      "source_refs" => ["slack://T1/C1/1/2"],
      "source_attribution" => [
        %{"source_ref" => "slack://T1/C1/1/2", "actor_id" => "U_LEAD", "message_ts" => "20"}
      ]
    }

    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [
                %{"entry_id" => initial_id, "state" => "active", "disposition" => "created"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_initial",
               [initial_decision]
             )

    insert_active_context!(
      "person-decision",
      "发布日期",
      "我个人倾向周五",
      kind: "decision",
      knowledge_scope: "person"
    )

    # 2a. An older/same-timestamp conflicting candidate is ignored as stale_ignored
    # and never overwrites the active entry.
    late_stale_conflict = %{
      "kind" => "decision",
      "subject" => "发布日期",
      "value" => "每周三发布",
      "confidence" => "explicit",
      "source_refs" => ["telegram://con_tg/-1001/10"],
      "source_attribution" => [
        %{
          "source_ref" => "telegram://con_tg/-1001/10",
          "actor_id" => "telegram:u10",
          "message_ts" => "10",
          "ts_verified" => true
        }
      ]
    }

    assert {:ok,
            %{
              "active_count" => 0,
              "entries" => [
                %{
                  "entry_id" => ^initial_id,
                  "state" => "ignored",
                  "disposition" => "stale_ignored"
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_late_stale",
               [late_stale_conflict]
             )

    # 2b. A newer explicit candidate for the same topic atomically supersedes the active entry.
    tg_correction = %{
      "kind" => "decision",
      "subject" => "发布日期",
      "value" => "每周五下午发布",
      "confidence" => "explicit",
      "source_refs" => ["telegram://con_tg/-1001/42"],
      "source_attribution" => [
        %{
          "source_ref" => "telegram://con_tg/-1001/42",
          "actor_id" => "telegram:u42",
          "message_ts" => "42",
          "ts_verified" => true
        }
      ]
    }

    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [
                %{
                  "entry_id" => superseded_new_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^initial_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_correction",
               [tg_correction]
             )

    %{rows: active_project_rows} =
      Repo.query!("""
      SELECT entry_id, payload->>'value'
      FROM triage_context_entries
      WHERE project_id = 'project-1' AND kind = 'decision'
        AND state = 'active' AND payload->>'knowledge_scope' = 'project'
      """)

    assert [[^superseded_new_id, "每周五下午发布"]] = active_project_rows

    assert %{rows: [["superseded", ^superseded_new_id]]} =
             Repo.query!(
               "SELECT state, superseded_by FROM triage_context_entries WHERE entry_id = $1",
               [initial_id]
             )

    # 2c. Replaying the already-superseded initial 5-tuple never revives it.
    assert {:ok,
            %{
              "active_count" => 0,
              "entries" => [
                %{
                  "entry_id" => ^initial_id,
                  "state" => "ignored",
                  "disposition" => "stale_ignored"
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_replay_old",
               [initial_decision]
             )

    # 2d. Exact replay and matching reinforcement preserve updated_at and provenance.
    %{rows: [[before_us]]} =
      Repo.query!(
        "SELECT (extract(epoch FROM updated_at) * 1000000)::bigint FROM triage_context_entries WHERE entry_id = $1",
        [superseded_new_id]
      )

    assert {:ok,
            %{"entries" => [%{"entry_id" => ^superseded_new_id, "disposition" => "duplicate"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_exact_replay",
               [tg_correction]
             )

    feishu_match = %{
      "kind" => "decision",
      "subject" => "发布日期",
      "value" => "每周五下午发布",
      "confidence" => "explicit",
      "source_refs" => ["feishu://con_fs/oc_rd/om_1"],
      "source_attribution" => [
        %{
          "source_ref" => "feishu://con_fs/oc_rd/om_1",
          "actor_id" => "feishu:ou_1",
          "message_ts" => "2026-12-02T10:00:01Z",
          "ts_verified" => true
        }
      ]
    }

    assert {:ok,
            %{"entries" => [%{"entry_id" => ^superseded_new_id, "disposition" => "reinforced"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_reinforce_1",
               [feishu_match]
             )

    %{rows: [[after_us]]} =
      Repo.query!(
        "SELECT (extract(epoch FROM updated_at) * 1000000)::bigint FROM triage_context_entries WHERE entry_id = $1",
        [superseded_new_id]
      )

    assert after_us == before_us

    # 4. A brand-new explicit group-triage fact activates automatically,
    # while an inferred new fact is not written.
    brand_new = %{
      "kind" => "project_fact",
      "subject" => "中转站充值渠道",
      "value" => "统一走工单",
      "confidence" => "explicit",
      "source_refs" => ["telegram://con_tg/-1001/43"]
    }

    inferred_new = %{
      "kind" => "project_fact",
      "subject" => "灰度放量节奏",
      "value" => "可能下周三全量",
      "confidence" => "inferred",
      "source_refs" => ["telegram://con_tg/-1001/44"]
    }

    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [
                %{"state" => "active", "disposition" => "created"},
                %{"state" => "ignored", "disposition" => "not_retained"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_new",
               [brand_new, inferred_new]
             )

    # 5. SQL-level kinds + knowledge_scopes filter runs BEFORE LIMIT so active
    # follow_ups cannot starve project decisions and person scope is excluded.
    for i <- 1..9 do
      insert_active_context!(
        "fu-#{i}",
        "发布日期跟进 #{i}",
        "检查发布日期进度 #{i}",
        kind: "follow_up",
        knowledge_scope: "project"
      )
    end

    assert {:ok, [only_project]} =
             TriageProductRuntime.list_active_context("project-1",
               query: "发布日期",
               limit: 8,
               kinds: ["project_fact", "decision"],
               knowledge_scopes: ["project"]
             )

    assert only_project.kind == "decision"
    assert only_project.payload["knowledge_scope"] == "project"
    assert only_project.payload["value"] == "每周五下午发布"
    assert hd(only_project.payload["source_refs"]) == "telegram://con_tg/-1001/42"

    assert Enum.any?(
             only_project.payload["source_attribution"] || [],
             &(&1["source_ref"] == "telegram://con_tg/-1001/42")
           )

    # list_context/2 returns bounded entries with optional filters.
    assert {:ok, listed} = TriageProductRuntime.list_context("project-1", kind: "project_fact")
    assert Enum.any?(listed, &(&1.payload["subject"] == "中转站充值渠道"))

    # Follow-ups and sourceless candidates are rejected.
    assert {:error, :invalid} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_4", [
               Map.put(brand_new, "kind", "follow_up")
             ])

    assert {:error, :invalid} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_5", [
               Map.put(brand_new, "source_refs", [])
             ])
  end

  test "IDF and 2x subject weighting rank rare exact subject matches above frequent generic terms across project and channel union queries" do
    for i <- 1..5 do
      insert_active_context!(
        "generic-#{i}",
        "周报更新 #{i}",
        "本周多个 pr 落地更新并同步进度 #{i}"
      )
    end

    insert_active_context!(
      "target-auth",
      "默认 station 引擎切换为 Pion 与授权流程",
      "默认 station 引擎切换为 Pion，涉及授权变更"
    )

    query = "pr 落地 更新 授权 默认 station 引擎切换为 Pion"

    assert {:ok, [first | _]} =
             TriageProductRuntime.list_active_context("project-1", query: query, limit: 3)

    assert first.entry_id == "target-auth"

    # Also cover matching_union_ctes and combined_matching_context_query (with channel grant).
    tenant_id = "ten_idf_test"
    connect_id = "con_idf_test"
    chat_id = "oc_idf_test"
    now = ~U[2026-12-15 00:00:00.000000Z]

    on_exit(fn ->
      Repo.query!("DELETE FROM triage_channel_context_entries WHERE project_id = 'project-1'")
      Repo.query!("DELETE FROM lark_suite_triage_chats WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM lark_suite_triage_sources WHERE tenant_id = $1", [tenant_id])
    end)

    {:ok, _} =
      SalixStore.GroupTriage.upsert_source(
        %{
          tenant_id: tenant_id,
          provider: "feishu",
          connect_id: connect_id,
          group_id: "grp_idf_test",
          router_agent_id: "agt_idf_test",
          enabled: true,
          knowledge_project_id: "project-1"
        },
        now: now
      )

    {:ok, chat} =
      SalixStore.GroupTriage.add_or_enable_chat(
        %{
          tenant_id: tenant_id,
          provider: "feishu",
          connect_id: connect_id,
          group_id: "grp_idf_test",
          chat_id: chat_id,
          chat_name: "idf-test",
          knowledge_project_id: "project-1"
        },
        now: now
      )

    ch = %{
      tenant_id: tenant_id,
      provider: "feishu",
      connect_id: connect_id,
      chat_id: chat_id,
      channel_key: "feishu:#{chat_id}",
      authority_generation: chat.authority_generation
    }

    assert {:ok, [union_first | _]} =
             TriageProductRuntime.list_active_context("project-1",
               query: query,
               limit: 3,
               channel: ch
             )

    assert union_first.entry_id == "target-auth"

    insert_active_context!("pinned-1", "置顶条目", "固定内容")

    assert {:ok, [pinned, combined_first | _]} =
             TriageProductRuntime.list_active_context("project-1",
               query: query,
               limit: 3,
               entry_ids: ["pinned-1"],
               channel: ch
             )

    assert pinned.entry_id == "pinned-1"
    assert combined_first.entry_id == "target-auth"
  end

  test "a long CJK query with more than 24 non-ASCII bigrams retains tail keywords up to 48 bigrams" do
    insert_active_context!(
      "tail-expense",
      "差旅报销流程",
      "员工差旅结束后统一在财务系统提交报销流程审批"
    )

    # 31 distinct prefix CJK characters (>24 bigrams) before the tail keyword "报销流程".
    long_cjk =
      "今天上午讨论研发架构优化部署监控告警排查复盘总结规划排期事项然后问一下报销流程"

    assert {:ok, [%{entry_id: "tail-expense"}]} =
             TriageProductRuntime.list_active_context("project-1", query: long_cjk)
  end

  test "exact token subject boost does not mis-score substring matches like ai in mail, and active project rows take precedence over legacy channel rows" do
    for i <- 1..4 do
      insert_active_context!("mail-noise-#{i}", "mail #{i}", "mail sync #{i}")
    end

    # Without exact search_terms token match, strpos("mail gateway", "ai") > 0 would
    # wrongly double-boost "mail-sub" on both "ai" and "mail", outranking "ai-sub".
    insert_active_context!("mail-sub", "mail gateway", "ai helper")
    insert_active_context!("ai-sub", "ai helper", "mail gateway")

    assert {:ok, [first, second | _]} =
             TriageProductRuntime.list_active_context("project-1", query: "ai mail", limit: 3)

    assert first.entry_id == "ai-sub"
    assert second.entry_id == "mail-sub"

    # Mixed storage SSOT: legacy channel row in Channel A + active project row for same subject
    # -> all read paths (with channel A, without channel, and pinned) return ONLY the project row.
    tenant_id = "ten_ssot_test"
    connect_id = "con_ssot_test"
    chat_a = "oc_ssot_a"
    now = ~U[2026-12-15 00:00:00.000000Z]
    now_ms = DateTime.to_unix(now, :millisecond)

    on_exit(fn ->
      Repo.query!("DELETE FROM triage_channel_context_entries WHERE project_id = 'project-1'")
      Repo.query!("DELETE FROM lark_suite_triage_chats WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM lark_suite_triage_sources WHERE tenant_id = $1", [tenant_id])
    end)

    :ok =
      SalixStore.CutoverMarkers.record("channel_context_table_v1", %{
        "phase" => "complete",
        "failed" => 0,
        "backfill_complete" => true,
        "families_completed" => ["lark_suite", "slack"]
      })

    {:ok, _} =
      SalixStore.GroupTriage.upsert_source(
        %{
          tenant_id: tenant_id,
          provider: "feishu",
          connect_id: connect_id,
          group_id: "grp_ssot_test",
          router_agent_id: "agt_ssot_test",
          enabled: true,
          knowledge_project_id: "project-1"
        },
        now: now
      )

    {:ok, chat} =
      SalixStore.GroupTriage.add_or_enable_chat(
        %{
          tenant_id: tenant_id,
          provider: "feishu",
          connect_id: connect_id,
          group_id: "grp_ssot_test",
          chat_id: chat_a,
          chat_name: "ssot-a",
          knowledge_project_id: "project-1"
        },
        now: now
      )

    ch_a = %{
      tenant_id: tenant_id,
      provider: "feishu",
      connect_id: connect_id,
      chat_id: chat_a,
      channel_key: "feishu:#{chat_a}",
      authority_generation: chat.authority_generation
    }

    cand = fn value, ref, ts ->
      %{
        "kind" => "decision",
        "subject" => "统一发布窗口",
        "value" => value,
        "confidence" => "explicit",
        "source_refs" => [ref],
        "source_attribution" => [
          %{
            "source_ref" => ref,
            "actor_id" => "feishu:ou_1",
            "message_ts" => ts,
            "ts_verified" => true
          }
        ]
      }
    end

    assert {:ok, %{"entries" => [%{"entry_id" => legacy_ch_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "b-ssot-ch",
               [cand.("旧频道A窗口", "feishu://con/oc_ssot_a/1", now_ms + 1_000)],
               channel: ch_a
             )

    assert {:ok, %{"entries" => [%{"entry_id" => unified_proj_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "b-ssot-proj",
               [cand.("新全局统一窗口", "feishu://con/oc_ssot_b/2", now_ms + 2_000)]
             )

    for opts <- [
          [channel: ch_a, query: "统一发布窗口"],
          [query: "统一发布窗口"],
          [channel: ch_a, entry_ids: [legacy_ch_id, unified_proj_id], query: "统一发布窗口"]
        ] do
      assert {:ok, [only]} = TriageProductRuntime.list_active_context("project-1", opts)
      assert only.entry_id == unified_proj_id
      assert only.payload["value"] == "新全局统一窗口"
    end

    # Also verify active_union_ctes (no query, no entry_ids) has zero duplicate subject conflict.
    assert {:ok, active_rows} =
             TriageProductRuntime.list_active_context("project-1", channel: ch_a, limit: 50)

    assert [%{entry_id: ^unified_proj_id}] =
             Enum.filter(active_rows, &(&1.payload["subject"] == "统一发布窗口"))
  end

  test "supersedes_entry_id unlocks legacy unwatermarked active rows only on exact id match and never overrides verified watermarks" do
    legacy_candidate = %{
      "kind" => "project_fact",
      "subject" => "部署窗口",
      "value" => "每周二晚",
      "confidence" => "explicit",
      "source_refs" => ["feishu://c1/oc_1/om_legacy"]
    }

    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => legacy_id, "state" => "active", "disposition" => "created"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_legacy",
               [legacy_candidate]
             )

    correction_base = %{
      "kind" => "project_fact",
      "subject" => "部署窗口",
      "value" => "每周四晚",
      "confidence" => "explicit",
      "source_refs" => ["feishu://c1/oc_1/om_new"],
      "source_attribution" => [
        %{
          "source_ref" => "feishu://c1/oc_1/om_new",
          "actor_id" => "router:agt1",
          "message_ts" => "2026-12-10T10:00:00.000Z",
          "ts_verified" => true
        }
      ]
    }

    # Without supersedes_entry_id or with a wrong id -> stale_ignored.
    for candidate <- [
          correction_base,
          Map.put(correction_base, "supersedes_entry_id", "wrong-entry-id")
        ] do
      assert {:ok,
              %{
                "active_count" => 0,
                "entries" => [
                  %{
                    "entry_id" => ^legacy_id,
                    "state" => "ignored",
                    "disposition" => "stale_ignored"
                  }
                ]
              }} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "gtb_legacy_miss",
                 [candidate]
               )
    end

    # Exact supersedes_entry_id + verified incoming timestamp -> supersedes legacy row,
    # and supersedes_entry_id is NEVER persisted into payload.
    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [
                %{
                  "entry_id" => verified_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^legacy_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_legacy_fix",
               [Map.put(correction_base, "supersedes_entry_id", legacy_id)]
             )

    assert {:ok, [active]} =
             TriageProductRuntime.list_active_context("project-1", entry_ids: [verified_id])

    assert active.payload["value"] == "每周四晚"
    refute Map.has_key?(active.payload, "supersedes_entry_id")

    # Once active row has a verified watermark, even passing exact supersedes_entry_id
    # still enforces strict in_ms > act_ms (same-ms and older are stale_ignored).
    for ts <- ["2026-12-10T10:00:00.000Z", "2026-12-09T10:00:00.000Z"] do
      stale_override = %{
        "kind" => "project_fact",
        "subject" => "部署窗口",
        "value" => "每周五晚",
        "confidence" => "explicit",
        "supersedes_entry_id" => verified_id,
        "source_refs" => ["feishu://c1/oc_1/om_stale_#{ts}"],
        "source_attribution" => [
          %{
            "source_ref" => "feishu://c1/oc_1/om_stale_#{ts}",
            "actor_id" => "router:agt1",
            "message_ts" => ts,
            "ts_verified" => true
          }
        ]
      }

      assert {:ok,
              %{
                "active_count" => 0,
                "entries" => [
                  %{
                    "entry_id" => ^verified_id,
                    "state" => "ignored",
                    "disposition" => "stale_ignored"
                  }
                ]
              }} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "gtb_stale_override",
                 [stale_override]
               )
    end

    # Passing supersedes_entry_id with a channel opt is rejected as :invalid.
    channel = %{
      tenant_id: "ten1_1",
      provider: "slack",
      connect_id: "imc1_1",
      chat_id: "C1",
      channel_key: "slack:C1",
      authority_generation: 1
    }

    assert {:error, :invalid} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_ch_invalid",
               [Map.put(correction_base, "supersedes_entry_id", verified_id)],
               channel: channel
             )
  end

  defp insert_active_context!(entry_id, subject, value, opts \\ []) do
    kind = Keyword.get(opts, :kind, "project_fact")
    knowledge_scope = Keyword.get(opts, :knowledge_scope, "project")

    next_check_at =
      if kind == "follow_up" do
        ~U[2026-12-15 00:00:00Z]
      else
        nil
      end

    Repo.query!(
      """
      INSERT INTO triage_context_entries
        (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
         state, payload, next_check_at, inserted_at, updated_at)
      VALUES ($1, 'project-1', 'agent-1', $2, $3, $4, $5, 'active', $6, $7, now(), now())
      """,
      [
        entry_id,
        kind,
        Crypto.hex("#{entry_id}-subject"),
        Crypto.hex("#{entry_id}-value"),
        Crypto.hex("#{entry_id}-evidence"),
        %{
          "subject" => subject,
          "value" => value,
          "confidence" => "explicit",
          "knowledge_scope" => knowledge_scope,
          "source_refs" => []
        },
        next_check_at
      ]
    )
  end
end
