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

    legacy_ch_id = "legacy-ch-ssot-1"

    Repo.query!(
      """
      INSERT INTO triage_channel_context_entries
        (entry_id, tenant_id, project_id, agent_id, provider, lark_provider, slack_provider,
         connect_id, chat_id, authority_generation, kind, subject_key, value_key, evidence_key, state, payload)
      VALUES ($1,$2,$3,'agent-1','feishu','feishu',NULL,$4,$5,$6,'decision',$7,$8,$9,'active',$10)
      """,
      [
        legacy_ch_id,
        tenant_id,
        "project-1",
        connect_id,
        chat_a,
        chat.authority_generation,
        SalixStore.Crypto.hex(["ssot-subj", legacy_ch_id]),
        SalixStore.Crypto.hex(["ssot-val", legacy_ch_id]),
        SalixStore.Crypto.hex(["ssot-ev", legacy_ch_id]),
        %{
          "knowledge_scope" => "channel",
          "channel_key" => ch_a.channel_key,
          "connect_id" => connect_id,
          "authority_generation" => chat.authority_generation,
          "subject" => "统一发布窗口",
          "value" => "旧频道A窗口"
        }
      ]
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

    # Dedicated channel writes are retired: passing channel: (with or without
    # supersedes_entry_id) is rejected as :invalid.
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
               "gtb_ch_plain_invalid",
               [correction_base],
               channel: channel
             )

    assert {:error, :invalid} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_ch_invalid",
               [Map.put(correction_base, "supersedes_entry_id", verified_id)],
               channel: channel
             )
  end

  test "matching recall applies kind-aware recency decay, decision boost, and evidence_at_ms floor across unbound and channel-bound queries" do
    now = SystemsClock.utc_now()
    old_90d = DateTime.add(now, -90 * 86_400, :second)
    mid_30d = DateTime.add(now, -30 * 86_400, :second)
    fresh_1h = DateTime.add(now, -3_600, :second)

    # 1. Fresh project_fact beats 90d-old project_fact with more matching terms (unbound + channel-bound).
    insert_active_context!(
      "old-pr-fact",
      "pr release deploy status",
      "pr release deploy status check",
      updated_at: old_90d
    )

    insert_active_context!("fresh-pr-fact", "pr release", "latest update", updated_at: fresh_1h)

    assert {:ok, [first, second | _]} =
             TriageProductRuntime.list_active_context("project-1",
               query: "pr release deploy status",
               limit: 5
             )

    assert first.entry_id == "fresh-pr-fact"
    assert second.entry_id == "old-pr-fact"

    # Channel-bound union path must apply the exact same formula.
    tenant_id = "ten_decay_test"
    connect_id = "con_decay_test"
    chat_id = "oc_decay_test"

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
          group_id: "grp_decay_test",
          router_agent_id: "agt_decay_test",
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
          group_id: "grp_decay_test",
          chat_id: chat_id,
          chat_name: "decay-test",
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

    assert {:ok, [ch_first, ch_second | _]} =
             TriageProductRuntime.list_active_context("project-1",
               query: "pr release deploy status",
               limit: 5,
               channel: ch
             )

    assert [ch_first.entry_id, ch_second.entry_id] == ["fresh-pr-fact", "old-pr-fact"]

    # Real legacy triage_channel_context_entries row also competes under the same decay formula.
    Repo.query!(
      """
      INSERT INTO triage_channel_context_entries
        (entry_id, tenant_id, project_id, agent_id, provider, lark_provider, slack_provider,
         connect_id, chat_id, authority_generation, kind, subject_key, value_key, evidence_key,
         state, payload, inserted_at, updated_at)
      VALUES ($1, $2, 'project-1', 'agent-1', 'feishu', 'feishu', NULL,
              $3, $4, $5, 'decision', $6, $7, $8, 'active', $9, $10, $10)
      """,
      [
        "ch-fresh-dec",
        tenant_id,
        connect_id,
        chat_id,
        chat.authority_generation,
        Crypto.hex("ch-fresh-dec-sub"),
        Crypto.hex("ch-fresh-dec-val"),
        Crypto.hex("ch-fresh-dec-ev"),
        %{
          "knowledge_scope" => "channel",
          "channel_key" => "feishu:#{chat_id}",
          "connect_id" => connect_id,
          "authority_generation" => chat.authority_generation,
          "subject" => "pr release",
          "value" => "channel decision override",
          "source_refs" => ["feishu://#{connect_id}/#{chat_id}/m1"]
        },
        fresh_1h
      ]
    )

    assert {:ok, [ch_win, ch_second_after | _]} =
             TriageProductRuntime.list_active_context("project-1",
               query: "pr release deploy status",
               limit: 5,
               channel: ch
             )

    assert [ch_win.entry_id, ch_second_after.entry_id] == ["ch-fresh-dec", "fresh-pr-fact"]

    # 2. 30d decision beats same-age follow_up, which beats same-age project_fact and 90d project_fact.
    insert_active_context!("dec-30d", "canary policy", "canary rollout policy",
      kind: "decision",
      updated_at: mid_30d
    )

    insert_active_context!("aaa-fu-30d", "canary policy", "canary rollout policy",
      kind: "follow_up",
      updated_at: mid_30d
    )

    insert_active_context!("zzz-fact-30d", "canary policy", "canary rollout policy",
      kind: "project_fact",
      updated_at: mid_30d
    )

    insert_active_context!("fact-90d", "canary policy", "canary rollout policy",
      kind: "project_fact",
      updated_at: old_90d
    )

    assert {:ok, [d1, d2, d3, d4]} =
             TriageProductRuntime.list_active_context("project-1",
               query: "canary rollout policy",
               limit: 5
             )

    assert [d1.entry_id, d2.entry_id, d3.entry_id, d4.entry_id] == [
             "dec-30d",
             "aaa-fu-30d",
             "zzz-fact-30d",
             "fact-90d"
           ]

    # 3. Backfilled entry with higher entry_id ("zzz-...") and fresh updated_at but 90d-old evidence_at_ms
    #    decays by LEAST(updated_at, evidence_at), so "aaa-genuine-fresh" wins (not by entry_id DESC tiebreak).
    insert_active_context!("zzz-backfilled-old", "quota limit", "quota limit alert",
      updated_at: fresh_1h,
      evidence_at_ms: DateTime.to_unix(old_90d, :millisecond)
    )

    insert_active_context!("aaa-genuine-fresh", "quota limit", "quota limit alert",
      updated_at: fresh_1h,
      evidence_at_ms: DateTime.to_unix(fresh_1h, :millisecond)
    )

    assert {:ok, [q1, q2]} =
             TriageProductRuntime.list_active_context("project-1",
               query: "quota limit alert",
               limit: 5
             )

    assert [q1.entry_id, q2.entry_id] == ["aaa-genuine-fresh", "zzz-backfilled-old"]
  end

  test "resolve_project_context/4 resolves active project entries, is idempotent, fences stale replays, and enforces project scope" do
    t1 = "2026-12-10T10:00:00.000Z"
    t2 = "2026-12-11T10:00:00.000Z"

    make_cand = fn subject, value, ref, ts ->
      %{
        "kind" => "project_fact",
        "subject" => subject,
        "value" => value,
        "confidence" => "explicit",
        "source_refs" => [ref],
        "source_attribution" => [
          %{
            "source_ref" => ref,
            "actor_id" => "feishu:u1",
            "message_ts" => ts,
            "ts_verified" => true
          }
        ]
      }
    end

    {:ok, %{"entries" => [%{"entry_id" => entry_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_res_1", [
        make_cand.("PR #42", "Waiting for CI", "feishu://c1/oc_1/m1", t1)
      ])

    # Cross-project and non-project scope return :not_found; invalid params return :invalid.
    assert {:error, :not_found} =
             TriageProductRuntime.resolve_project_context("other-proj", "agent-1", entry_id)

    insert_active_context!("person-row", "Private note", "Only person", knowledge_scope: "person")

    assert {:error, :not_found} =
             TriageProductRuntime.resolve_project_context("project-1", "agent-1", "person-row")

    assert {:error, :invalid} =
             TriageProductRuntime.resolve_project_context("project-1", "agent-1", entry_id,
               reason: "bogus"
             )

    assert {:error, :invalid} =
             TriageProductRuntime.resolve_project_context("project-1", "agent-1", entry_id,
               note: String.duplicate("x", 501)
             )

    # Resolve active entry -> resolved, excluded from list_active_context, metadata persisted.
    assert {:ok,
            %{
              "entry_id" => ^entry_id,
              "state" => "resolved",
              "disposition" => "resolved",
              "resolved_reason" => "obsolete"
            }} =
             TriageProductRuntime.resolve_project_context("project-1", "agent-2", entry_id,
               reason: "obsolete",
               note: "Merged into main"
             )

    assert {:ok, []} =
             TriageProductRuntime.list_active_context("project-1",
               entry_ids: [entry_id],
               knowledge_scopes: ["project"]
             )

    assert {:ok, [row]} = TriageProductRuntime.list_context("project-1", entry_id: entry_id)
    assert row.state == :resolved
    assert row.resolved_at != nil
    assert row.payload["resolved_reason"] == "obsolete"
    assert row.payload["resolved_by_agent_id"] == "agent-2"
    assert row.payload["resolution_note"] == "Merged into main"

    # Repeat resolve -> idempotent already_resolved.
    assert {:ok,
            %{
              "entry_id" => ^entry_id,
              "state" => "resolved",
              "disposition" => "already_resolved"
            }} = TriageProductRuntime.resolve_project_context("project-1", "agent-2", entry_id)

    # Old/equal watermark replay after resolve -> stale_ignored; strictly newer opens a new active row.
    assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_res_old",
               [
                 make_cand.("PR #42", "Still waiting", "feishu://c1/oc_1/m1_old", t1)
               ]
             )

    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => reopened_id, "state" => "active", "disposition" => "created"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_res_new",
               [
                 make_cand.("PR #42", "Reopened for hotfix", "feishu://c1/oc_1/m2", t2)
               ]
             )

    # Resolving a superseded entry returns already_superseded with superseded_by.
    t3 = "2026-12-12T10:00:00.000Z"

    {:ok, %{"entries" => [%{"entry_id" => newer_id, "disposition" => "superseded"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_res_sup", [
        make_cand.("PR #42", "Hotfix landed", "feishu://c1/oc_1/m3", t3)
      ])

    assert {:ok,
            %{
              "entry_id" => ^reopened_id,
              "state" => "superseded",
              "disposition" => "already_superseded",
              "superseded_by" => ^newer_id
            }} = TriageProductRuntime.resolve_project_context("project-1", "agent-1", reopened_id)

    # P1 #1 regression: unverified same-value reinforce must NOT erase verified watermark after resolve.
    {:ok, %{"entries" => [%{"entry_id" => unv_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_unv_1", [
        make_cand.("Incident #7", "Mitigated", "feishu://c1/oc_1/inc_t2", t2)
      ])

    {:ok, %{"entries" => [%{"entry_id" => ^unv_id, "disposition" => "reinforced"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_unv_2", [
        %{
          "kind" => "project_fact",
          "subject" => "Incident #7",
          "value" => "Mitigated",
          "confidence" => "explicit",
          "source_refs" => ["feishu://c1/oc_1/inc_unverified"],
          "source_attribution" => [
            %{"source_ref" => "feishu://c1/oc_1/inc_unverified", "actor_id" => "feishu:u2"}
          ]
        }
      ])

    # P1 regression: explicit supersedes_entry_id on a partially-verified active row must still
    # enforce its known verified watermark (T1 < T2 and T2 == T2 -> stale_ignored, row stays active).
    for ts <- [t1, t2] do
      assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "gtb_unv_sup_stale_#{ts}",
                 [
                   %{
                     "kind" => "follow_up",
                     "subject" => "Incident #7",
                     "value" => "Stale follow_up overwrite",
                     "confidence" => "explicit",
                     "next_check_at" => "2026-12-18T10:00:00Z",
                     "supersedes_entry_id" => unv_id,
                     "source_refs" => ["feishu://c1/oc_1/inc_sup_#{ts}"],
                     "source_attribution" => [
                       %{
                         "source_ref" => "feishu://c1/oc_1/inc_sup_#{ts}",
                         "actor_id" => "feishu:u3",
                         "message_ts" => ts,
                         "ts_verified" => true
                       }
                     ]
                   }
                 ]
               )
    end

    assert {:ok, [%{entry_id: ^unv_id, state: :active}]} =
             TriageProductRuntime.list_context("project-1", entry_id: unv_id)

    # Strictly newer T3 > T2 succeeds on a separate partially-verified active row.
    {:ok, %{"entries" => [%{"entry_id" => unv_ok_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_unv_ok_1", [
        make_cand.("Incident #8", "Mitigated", "feishu://c1/oc_1/inc8_t2", t2)
      ])

    {:ok, %{"entries" => [%{"entry_id" => ^unv_ok_id, "disposition" => "reinforced"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_unv_ok_2", [
        %{
          "kind" => "project_fact",
          "subject" => "Incident #8",
          "value" => "Mitigated",
          "confidence" => "explicit",
          "source_refs" => ["feishu://c1/oc_1/inc8_unv"],
          "source_attribution" => [
            %{"source_ref" => "feishu://c1/oc_1/inc8_unv", "actor_id" => "feishu:u2"}
          ]
        }
      ])

    assert {:ok,
            %{
              "entries" => [
                %{
                  "disposition" => "superseded",
                  "state" => "active",
                  "superseded_entry_id" => ^unv_ok_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_unv_ok_3",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Incident #8",
                   "value" => "Verify postmortem",
                   "confidence" => "explicit",
                   "next_check_at" => "2026-12-18T10:00:00Z",
                   "supersedes_entry_id" => unv_ok_id,
                   "source_refs" => ["feishu://c1/oc_1/inc8_t3"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "feishu://c1/oc_1/inc8_t3",
                       "actor_id" => "feishu:u3",
                       "message_ts" => t3,
                       "ts_verified" => true
                     }
                   ]
                 }
               ]
             )

    # follow_up_expired is rejected for project_fact / decision and leaves row active.
    assert {:error, :invalid} =
             TriageProductRuntime.resolve_project_context("project-1", "agent-1", unv_id,
               reason: "follow_up_expired"
             )

    assert {:ok, [%{entry_id: ^unv_id, state: :active}]} =
             TriageProductRuntime.list_context("project-1", entry_id: unv_id)

    assert {:ok, %{"disposition" => "resolved"}} =
             TriageProductRuntime.resolve_project_context("project-1", "agent-1", unv_id)

    for ts <- [t1, t2] do
      assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "gtb_unv_replay_#{ts}",
                 [make_cand.("Incident #7", "Old status", "feishu://c1/oc_1/inc_old_#{ts}", ts)]
               )
    end

    # P1 #2 regression: two resolves at the exact same frozen SystemsClock timestamp where the older
    # watermark row has a lexicographically larger entry_id must still fence t1 < t <= t2.
    t_mid = "2026-12-10T18:00:00.000Z"

    {:ok, %{"entries" => [%{"entry_id" => first_res_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_same_ts_1", [
        make_cand.("Deploy freeze", "Phase A", "feishu://c1/oc_1/df_1", t1)
      ])

    assert {:ok, %{"disposition" => "resolved"}} =
             TriageProductRuntime.resolve_project_context("project-1", "agent-1", first_res_id)

    # Pick a value/ref whose deterministic entry_id is strictly smaller than first_res_id
    # so `ORDER BY updated_at DESC, entry_id DESC LIMIT 1` would have picked the older t1 row.
    {second_cand, second_res_id} =
      Enum.find_value(1..100, fn n ->
        cand = make_cand.("Deploy freeze", "Phase B #{n}", "feishu://c1/oc_1/df_2_#{n}", t2)

        {:ok, %{"entries" => [%{"entry_id" => id}]}} =
          TriageProductRuntime.record_group_triage_context(
            "project-1",
            "agent-1",
            "gtb_same_ts_2_#{n}",
            [cand]
          )

        assert {:ok, %{"disposition" => "resolved"}} =
                 TriageProductRuntime.resolve_project_context("project-1", "agent-1", id)

        if first_res_id > id do
          {cand, id}
        else
          Repo.query!("DELETE FROM triage_context_entries WHERE entry_id = $1", [id])
          nil
        end
      end)

    assert is_map(second_cand)
    same_ts = ~U[2026-12-11 12:00:00.000000Z]

    Repo.query!(
      "UPDATE triage_context_entries SET updated_at = $1 WHERE entry_id = ANY($2)",
      [same_ts, [first_res_id, second_res_id]]
    )

    %{rows: [[u1], [u2]]} =
      Repo.query!(
        "SELECT updated_at FROM triage_context_entries WHERE entry_id = ANY($1) ORDER BY entry_id",
        [[first_res_id, second_res_id]]
      )

    assert DateTime.compare(u1, u2) == :eq
    assert first_res_id > second_res_id

    for ts <- [t_mid, t2] do
      assert {:ok,
              %{
                "entries" => [
                  %{"entry_id" => ^second_res_id, "disposition" => "stale_ignored"}
                ]
              }} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "gtb_same_ts_replay_#{ts}",
                 [make_cand.("Deploy freeze", "Stale", "feishu://c1/oc_1/df_stale_#{ts}", ts)]
               )
    end

    # Cross-subject supersede retires the old slot with the successor's verified watermark.
    {:ok, %{"entries" => [%{"entry_id" => old_slot_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_xsub_1", [
        make_cand.("Old slot topic", "Initial", "feishu://c1/oc_1/xs_1", t1)
      ])

    {:ok, %{"entries" => [%{"entry_id" => moved_id, "disposition" => "superseded"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_xsub_2", [
        make_cand.("New slot topic", "Moved", "feishu://c1/oc_1/xs_2", t2)
        |> Map.put("supersedes_entry_id", old_slot_id)
      ])

    assert {:ok, %{"entries" => [%{"entry_id" => ^moved_id, "disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_xsub_stale",
               [make_cand.("Old slot topic", "Stale revive", "feishu://c1/oc_1/xs_mid", t_mid)]
             )

    # Full retired scan regression: >20 retired rows on slot A plus a cross-subject successor B
    # whose cached evidence_at_ms stays at t2 while source_attribution holds verified t100.
    base_dt = ~U[2026-11-01 00:00:00.000Z]
    day_iso = fn d -> DateTime.add(base_dt, d * 86_400, :second) |> DateTime.to_iso8601() end
    t2_dt = DateTime.add(base_dt, 2 * 86_400, :second)
    t23_iso = day_iso.(23)
    t100_iso = day_iso.(40)

    {:ok, %{"entries" => [%{"entry_id" => a1_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_p21_a1", [
        make_cand.("Slot A boundary", "Initial A", "feishu://c1/oc_1/p21_a1", day_iso.(1))
      ])

    {:ok, %{"entries" => [%{"entry_id" => b_id, "disposition" => "superseded"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_p21_b", [
        make_cand.("Slot B boundary", "Moved to B", "feishu://c1/oc_1/p21_b", day_iso.(2))
        |> Map.put("supersedes_entry_id", a1_id)
      ])

    for i <- 3..22 do
      {:ok, %{"entries" => [%{"entry_id" => a_i_id, "disposition" => "created"}]}} =
        TriageProductRuntime.record_group_triage_context(
          "project-1",
          "agent-1",
          "gtb_p21_a_#{i}",
          [make_cand.("Slot A boundary", "Val #{i}", "feishu://c1/oc_1/p21_a_#{i}", day_iso.(i))]
        )

      assert {:ok, %{"disposition" => "resolved"}} =
               TriageProductRuntime.resolve_project_context("project-1", "agent-1", a_i_id)
    end

    {:ok, %{"entries" => [%{"entry_id" => ^b_id, "disposition" => "reinforced"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_p21_breinf", [
        %{
          "kind" => "project_fact",
          "subject" => "Slot B boundary",
          "value" => "Moved to B",
          "confidence" => "explicit",
          "source_refs" => ["feishu://c1/oc_1/p21_b_v100", "feishu://c1/oc_1/p21_b_unv"],
          "source_attribution" => [
            %{
              "source_ref" => "feishu://c1/oc_1/p21_b_v100",
              "actor_id" => "feishu:u1",
              "message_ts" => t100_iso,
              "ts_verified" => true
            },
            %{
              "source_ref" => "feishu://c1/oc_1/p21_b_unv",
              "actor_id" => "feishu:u2"
            }
          ]
        }
      ])

    assert {:ok, [b_row]} = TriageProductRuntime.list_context("project-1", entry_id: b_id)
    assert b_row.payload["evidence_at_ms"] == DateTime.to_unix(t2_dt, :millisecond)

    assert Enum.any?(
             b_row.payload["source_attribution"],
             &(&1["message_ts"] == t100_iso and &1["ts_verified"] == true)
           )

    assert {:ok, %{"entries" => [%{"entry_id" => ^b_id, "disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_p21_late_direct",
               [
                 make_cand.(
                   "Slot A boundary",
                   "Late direct",
                   "feishu://c1/oc_1/p21_late1",
                   t23_iso
                 )
               ]
             )

    {:ok, %{"entries" => [%{"entry_id" => c_id, "disposition" => "created"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "gtb_p21_c", [
        make_cand.("Slot C boundary", "Active C", "feishu://c1/oc_1/p21_c", day_iso.(2))
      ])

    assert {:ok, %{"entries" => [%{"entry_id" => ^b_id, "disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_p21_late_xsub",
               [
                 make_cand.("Slot A boundary", "Late xsub", "feishu://c1/oc_1/p21_late2", t23_iso)
                 |> Map.put("supersedes_entry_id", c_id)
               ]
             )
  end

  test "deferral rejects active facts in this project without exposing them to another project" do
    insert_active_context!("fact", "Release", "In review")
    next = DateTime.add(SystemsClock.utc_now(), 3600, :second)

    assert {:error, :not_due} =
             TriageProductRuntime.defer_due_follow_up("project-1", "agent-1", "fact", next, nil)

    assert {:ok, %{"disposition" => "stale_ignored"}} =
             TriageProductRuntime.defer_due_follow_up("project-2", "agent-1", "fact", next, nil)
  end

  test "only one concurrent deferral can replace a due entry in its own project" do
    now = DateTime.truncate(SystemsClock.utc_now(), :second)
    next = DateTime.add(now, 3600, :second)

    due = %{
      "kind" => "follow_up",
      "subject" => "Vendor quote",
      "value" => "Waiting for a response",
      "confidence" => "explicit",
      "next_check_at" => now,
      "source_refs" => ["ref://quote"]
    }

    assert {:ok, %{"entries" => [%{"entry_id" => id}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "quote", [
               due
             ])

    for {project, target} <- [{"project-2", id}, {"project-1", "missing"}] do
      assert {:ok, %{"disposition" => "stale_ignored"}} =
               TriageProductRuntime.defer_due_follow_up(project, "agent-1", target, next, nil)
    end

    tasks =
      for seconds <- [0, 60] do
        Task.async(fn ->
          TriageProductRuntime.defer_due_follow_up(
            "project-1",
            "agent-1",
            id,
            DateTime.add(next, seconds, :second),
            nil
          )
        end)
      end

    results = Task.await_many(tasks, :infinity)

    assert Enum.sort(Enum.map(results, fn {:ok, row} -> row["disposition"] end)) ==
             ~w(deferred stale_ignored)

    assert {:ok, [%{state: :superseded}]} =
             TriageProductRuntime.list_context("project-1", entry_id: id)

    assert {:ok, [active]} = TriageProductRuntime.list_active_context("project-1")
    assert active.payload["evidence_ts_explicit"] == false
    refute Map.has_key?(active.payload, "evidence_at_ms")

    assert {:error, :not_due} =
             TriageProductRuntime.defer_due_follow_up(
               "project-1",
               "agent-1",
               active.entry_id,
               DateTime.add(next, 120, :second),
               nil
             )

    assert {:ok, _} =
             TriageProductRuntime.resolve_project_context("project-1", "agent-1", active.entry_id)

    assert {:ok, %{"disposition" => "stale_ignored"}} =
             TriageProductRuntime.defer_due_follow_up(
               "project-1",
               "agent-1",
               active.entry_id,
               next,
               nil
             )

    assert {:ok, []} = TriageProductRuntime.list_active_context("project-1")
  end

  test "follow_up lifecycle: validation, create, reinforce, reschedule supersede, cross-kind supersede, and due_before ordering" do
    t1 = "2026-12-10T10:00:00.000Z"
    t2 = "2026-12-11T10:00:00.000Z"
    t3 = "2026-12-12T10:00:00.000Z"
    t4 = "2026-12-13T10:00:00.000Z"
    check1 = ~U[2026-12-14 09:00:00Z]
    check2 = ~U[2026-12-16 09:00:00Z]
    check_early = ~U[2026-12-12 08:00:00Z]
    check_future = ~U[2026-12-25 09:00:00Z]

    make_fu = fn subject, value, ref, ts, next_check, extra ->
      Map.merge(
        %{
          "kind" => "follow_up",
          "subject" => subject,
          "value" => value,
          "confidence" => "explicit",
          "next_check_at" => next_check,
          "source_refs" => [ref],
          "source_attribution" => [
            %{
              "source_ref" => ref,
              "actor_id" => "feishu:u1",
              "message_ts" => ts,
              "ts_verified" => true
            }
          ]
        },
        extra
      )
    end

    # Invalid follow_up / non-follow_up field combinations rejected
    for bad <- [
          Map.delete(make_fu.("S", "V", "feishu://c1/oc/1", t1, check1, %{}), "next_check_at"),
          make_fu.("S", "V", "feishu://c1/oc/1", t1, "not-a-date", %{}),
          make_fu.("S", "V", "feishu://c1/oc/1", t1, check1, %{"follow_up_basis" => "bogus"}),
          %{
            "kind" => "project_fact",
            "subject" => "S",
            "value" => "V",
            "confidence" => "explicit",
            "next_check_at" => check1,
            "source_refs" => ["feishu://c1/oc/1"]
          },
          %{
            "kind" => "decision",
            "subject" => "S",
            "value" => "V",
            "confidence" => "explicit",
            "follow_up_basis" => "agent_owned",
            "source_refs" => ["feishu://c1/oc/1"]
          }
        ] do
      assert {:error, :invalid} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "fu_bad",
                 [
                   bad
                 ]
               )
    end

    # Create follow_up with default follow_up_basis ("agent_owned") and ISO8601 next_check_at
    assert {:ok, %{"entries" => [%{"entry_id" => fu1_id, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "fu_1", [
               make_fu.(
                 "Vendor quote",
                 "Waiting on vendor reply",
                 "feishu://c1/oc/f1",
                 t1,
                 "2026-12-14T09:00:00.500Z",
                 %{}
               )
             ])

    assert {:ok, [row1]} = TriageProductRuntime.list_context("project-1", entry_id: fu1_id)
    assert row1.kind == "follow_up"
    assert DateTime.compare(row1.next_check_at, check1) == :eq
    assert row1.payload["follow_up_basis"] == "agent_owned"

    # Same (subject, value, next_check_at) with new source -> idempotent reinforce
    assert {:ok, %{"entries" => [%{"entry_id" => ^fu1_id, "disposition" => "reinforced"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "fu_2", [
               make_fu.(
                 "Vendor quote",
                 "Waiting on vendor reply",
                 "feishu://c1/oc/f2",
                 t1,
                 DateTime.to_unix(check1, :millisecond),
                 %{}
               )
             ])

    # 1. Changing ONLY next_check_at (same follow_up_basis) -> atomic supersede
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => fu2_id,
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^fu1_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "fu_3", [
               make_fu.(
                 "Vendor quote",
                 "Waiting on vendor reply",
                 "feishu://c1/oc/f3",
                 t2,
                 check2,
                 %{}
               )
             ])

    assert fu2_id != fu1_id
    assert {:ok, [row2]} = TriageProductRuntime.list_context("project-1", entry_id: fu2_id)
    assert DateTime.compare(row2.next_check_at, check2) == :eq
    assert row2.payload["follow_up_basis"] == "agent_owned"

    # 2. Changing ONLY follow_up_basis (same next_check_at, newer evidence) -> atomic supersede
    t2_basis = "2026-12-11T12:00:00.000Z"

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => fu2b_id,
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^fu2_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "fu_3b", [
               make_fu.(
                 "Vendor quote",
                 "Waiting on vendor reply",
                 "feishu://c1/oc/f3b",
                 t2_basis,
                 check2,
                 %{"follow_up_basis" => "reminder_confirmed"}
               )
             ])

    assert fu2b_id != fu2_id
    assert {:ok, [row2b]} = TriageProductRuntime.list_context("project-1", entry_id: fu2b_id)
    assert DateTime.compare(row2b.next_check_at, check2) == :eq
    assert row2b.payload["follow_up_basis"] == "reminder_confirmed"

    # Cross-kind supersede: follow_up -> decision -> follow_up
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => dec_id,
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^fu2b_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "fu_4", [
               %{
                 "kind" => "decision",
                 "subject" => "Vendor quote",
                 "value" => "Approved vendor A",
                 "confidence" => "explicit",
                 "supersedes_entry_id" => fu2b_id,
                 "source_refs" => ["feishu://c1/oc/f4"],
                 "source_attribution" => [
                   %{
                     "source_ref" => "feishu://c1/oc/f4",
                     "actor_id" => "feishu:u1",
                     "message_ts" => t3,
                     "ts_verified" => true
                   }
                 ]
               }
             ])

    # follow_up_expired is rejected for decision and leaves row active
    assert {:error, :invalid} =
             TriageProductRuntime.resolve_project_context("project-1", "agent-1", dec_id,
               reason: "follow_up_expired"
             )

    assert {:ok, [%{entry_id: ^dec_id, state: :active}]} =
             TriageProductRuntime.list_context("project-1", entry_id: dec_id)

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => fu3_id,
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^dec_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "fu_5", [
               make_fu.(
                 "Vendor quote",
                 "Recheck invoice after signing",
                 "feishu://c1/oc/f5",
                 t4,
                 check2,
                 %{"supersedes_entry_id" => dec_id}
               )
             ])

    # Additional follow_ups for due_before filtering & next_check_at ASC ordering
    assert {:ok, %{"entries" => [%{"entry_id" => early_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "fu_early",
               [
                 make_fu.(
                   "Vendor onboarding",
                   "Check vendor invoice status",
                   "feishu://c1/oc/fe",
                   t1,
                   check_early,
                   %{}
                 )
               ]
             )

    assert {:ok, %{"entries" => [%{"entry_id" => _future_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "fu_future",
               [
                 make_fu.(
                   "Vendor renewal",
                   "Check vendor invoice renewal",
                   "feishu://c1/oc/ff",
                   t1,
                   check_future,
                   %{}
                 )
               ]
             )

    # Queryless due_before orders by next_check_at ASC, entry_id ASC and excludes future rows
    assert {:ok, due_rows} =
             TriageProductRuntime.list_active_context("project-1",
               kinds: ["follow_up"],
               knowledge_scopes: ["project"],
               due_before: check2
             )

    assert Enum.map(due_rows, & &1.entry_id) == [early_id, fu3_id]

    # Keyword query + due_before filters out future follow_ups
    assert {:ok, matched_due} =
             TriageProductRuntime.list_active_context("project-1",
               query: "vendor invoice",
               kinds: ["follow_up"],
               knowledge_scopes: ["project"],
               due_before: check2
             )

    assert MapSet.new(Enum.map(matched_due, & &1.entry_id)) == MapSet.new([early_id, fu3_id])

    # Invalid due_before type, due_before + non-empty entry_ids, or due_before + channel rejected
    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1", due_before: "2026-12-16")

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               due_before: check2,
               entry_ids: [early_id]
             )

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               due_before: check2,
               query: "vendor invoice",
               entry_ids: [early_id]
             )

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               due_before: check2,
               channel: %{
                 tenant_id: "t1",
                 provider: "feishu",
                 connect_id: "c1",
                 chat_id: "oc_1",
                 channel_key: "feishu:oc_1",
                 authority_generation: 1
               }
             )

    # due_after requires due_before and cannot be combined with query
    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1", due_after: check1)

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               due_before: check2,
               due_after: check1,
               query: "vendor invoice"
             )
  end

  test "list_active_context with due_after and due_before finds a 21st newly due follow_up behind 20 older overdue items" do
    now = ~U[2026-12-25 04:30:00Z]
    two_hours_ago = DateTime.add(now, -7_200, :second)
    msg_ts = DateTime.to_unix(now, :millisecond) - 3_600_000

    for idx <- 1..20 do
      old_check = DateTime.add(now, -(10 + idx) * 3_600, :second)
      ref = "feishu://c1/oc/backlog-#{idx}"

      assert {:ok, _} =
               TriageProductRuntime.record_group_triage_context(
                 "project-backlog",
                 "agent-1",
                 "ob-backlog-#{idx}",
                 [
                   %{
                     "kind" => "follow_up",
                     "subject" => "old-follow-up-#{idx}",
                     "value" => "Old overdue item #{idx}",
                     "confidence" => "explicit",
                     "next_check_at" => old_check,
                     "source_refs" => [ref],
                     "source_attribution" => [
                       %{
                         "source_ref" => ref,
                         "actor_id" => "feishu:u1",
                         "message_ts" => msg_ts,
                         "ts_verified" => true
                       }
                     ]
                   }
                 ]
               )
    end

    fresh_check = DateTime.add(now, -15 * 60, :second)
    fresh_ref = "feishu://c1/oc/backlog-21"

    assert {:ok, %{"entries" => [%{"entry_id" => fresh_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-backlog",
               "agent-1",
               "ob-backlog-21",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "fresh-follow-up-21",
                   "value" => "Newly due follow-up",
                   "confidence" => "explicit",
                   "next_check_at" => fresh_check,
                   "source_refs" => [fresh_ref],
                   "source_attribution" => [
                     %{
                       "source_ref" => fresh_ref,
                       "actor_id" => "feishu:u1",
                       "message_ts" => msg_ts,
                       "ts_verified" => true
                     }
                   ]
                 }
               ]
             )

    assert {:ok, [%{entry_id: ^fresh_id}]} =
             TriageProductRuntime.list_active_context("project-backlog",
               kinds: ["follow_up"],
               knowledge_scopes: ["project"],
               due_after: two_hours_ago,
               due_before: now,
               limit: 1
             )
  end

  test "merge_entry_ids atomically deduplicates 3 entries with lossless source union, optional new source, exact subset collision, validation, isolation, retired watermark, and >20 source cap" do
    mk = fn subject, value, ref, ts_ms ->
      %{
        "kind" => "decision",
        "subject" => subject,
        "value" => value,
        "confidence" => "explicit",
        "source_refs" => [ref],
        "source_attribution" => [
          %{
            "source_ref" => ref,
            "actor_id" => "router:a1",
            "message_ts" => ts_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
            "ts_verified" => true
          }
        ]
      }
    end

    t0 = 1_765_000_000_000

    assert {:ok,
            %{"entries" => [%{"entry_id" => id1}, %{"entry_id" => id2}, %{"entry_id" => id3}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "m-seed", [
               mk.("周报模板 A", "三段结构", "ref://1", t0 + 1_000),
               mk.("周报模板 B", "三段结构禁日志", "ref://2", t0 + 3_000),
               mk.("周报模板 C", "周五三段结构", "ref://3", t0 + 2_000)
             ])

    # 1. Pure dedup (source_refs: []) preserves all 3 sources and max watermark (t0 + 3_000)
    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [
                %{
                  "entry_id" => merged_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^id1,
                  "superseded_entry_ids" => [^id1, ^id2, ^id3]
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "m-dedup", [
               %{
                 "kind" => "decision",
                 "subject" => "客户周报规范",
                 "value" => "周五三段结构，禁贴原始日志",
                 "confidence" => "explicit",
                 "source_refs" => [],
                 "source_attribution" => [],
                 "merge_entry_ids" => [id1, id2, id3]
               }
             ])

    assert {:ok, [active_row]} = TriageProductRuntime.list_active_context("project-1")
    assert active_row.entry_id == merged_id
    assert active_row.payload["source_refs"] == ["ref://1", "ref://2", "ref://3"]
    assert length(active_row.payload["source_attribution"]) == 3
    assert active_row.payload["evidence_at_ms"] == t0 + 3_000

    # 2. Merge + 1 new Slack source preserves all 4 sources and advances watermark
    assert {:ok, %{"entries" => [%{"entry_id" => id4}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "m-seed4", [
               mk.("周报补充", "外发前需人工确认", "ref://4", t0 + 4_000)
             ])

    slack_ref = "slack://T1/C1/1765000010/1"

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => merged_id2,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_ids" => [^merged_id, ^id4]
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-dedup-plus-new",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "客户周报规范",
                   "value" => "周五三段结构，禁贴原始日志，外发前人工确认",
                   "confidence" => "explicit",
                   "source_refs" => [slack_ref],
                   "source_attribution" => [
                     %{
                       "source_ref" => slack_ref,
                       "actor_id" => "U1",
                       "message_ts" =>
                         (t0 + 10_000)
                         |> DateTime.from_unix!(:millisecond)
                         |> DateTime.to_iso8601(),
                       "ts_verified" => true
                     }
                   ],
                   "merge_entry_ids" => [merged_id, id4]
                 }
               ]
             )

    assert {:ok, [active_row2]} = TriageProductRuntime.list_active_context("project-1")
    assert active_row2.entry_id == merged_id2

    assert active_row2.payload["source_refs"] == [
             "ref://1",
             "ref://2",
             "ref://3",
             "ref://4",
             slack_ref
           ]

    assert active_row2.payload["evidence_at_ms"] == t0 + 10_000

    # 3. Exact subset collision: target A already holds all refs of A union B -> keep A, supersede B
    assert {:ok, %{"entries" => [%{"entry_id" => sub_b}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "m-sub-b", [
               mk.("周报旧副本", "旧副本", "ref://1", t0 + 1_000)
             ])

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^merged_id2,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^sub_b,
                  "superseded_entry_ids" => [^sub_b]
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "m-exact", [
               %{
                 "kind" => "decision",
                 "subject" => "客户周报规范",
                 "value" => "周五三段结构，禁贴原始日志，外发前人工确认",
                 "confidence" => "explicit",
                 "source_refs" => [],
                 "source_attribution" => [],
                 "merge_entry_ids" => [merged_id2, sub_b]
               }
             ])

    assert {:ok, [%{entry_id: ^merged_id2}]} =
             TriageProductRuntime.list_active_context("project-1")

    # 4. Validation: mutual exclusion, <2 IDs, duplicate IDs, empty source_refs without merge_entry_ids
    for invalid_cand <- [
          %{
            "kind" => "decision",
            "subject" => "X",
            "value" => "Y",
            "confidence" => "explicit",
            "source_refs" => [],
            "supersedes_entry_id" => merged_id2,
            "merge_entry_ids" => [merged_id2, id1]
          },
          %{
            "kind" => "decision",
            "subject" => "X",
            "value" => "Y",
            "confidence" => "explicit",
            "source_refs" => [],
            "merge_entry_ids" => [merged_id2]
          },
          %{
            "kind" => "decision",
            "subject" => "X",
            "value" => "Y",
            "confidence" => "explicit",
            "source_refs" => [],
            "merge_entry_ids" => [merged_id2, merged_id2]
          },
          %{
            "kind" => "decision",
            "subject" => "X",
            "value" => "Y",
            "confidence" => "explicit",
            "source_refs" => []
          }
        ] do
      assert {:error, :invalid} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "m-invalid",
                 [invalid_cand]
               )
    end

    # 5. Atomicity & isolation: missing/closed/cross-project/unlisted-slot-occupant -> stale_ignored with 0 mutation
    assert {:ok, %{"entries" => [%{"entry_id" => other_proj_id}]}} =
             TriageProductRuntime.record_group_triage_context("project-2", "agent-1", "m-p2", [
               mk.("其他项目", "其他项目规则", "ref://p2", t0 + 1_000)
             ])

    assert {:ok, %{"entries" => [%{"entry_id" => occ_a}, %{"entry_id" => occ_b}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "m-occ", [
               mk.("独立条目 A", "A", "ref://occ-a", t0 + 1_000),
               mk.("独立条目 B", "B", "ref://occ-b", t0 + 2_000)
             ])

    for bad_merge <- [
          # missing target
          [merged_id2, "nonexistent-id"],
          # already superseded target (id1)
          [merged_id2, id1],
          # cross-project target
          [merged_id2, other_proj_id]
        ] do
      assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored", "state" => "ignored"}]}} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "m-bad-atomic",
                 [
                   %{
                     "kind" => "decision",
                     "subject" => "客户周报规范",
                     "value" => "不应写入",
                     "confidence" => "explicit",
                     "source_refs" => [],
                     "source_attribution" => [],
                     "merge_entry_ids" => bad_merge
                   }
                 ]
               )
    end

    # Target slot occupied by merged_id2 which is NOT in merge_entry_ids [occ_a, occ_b]
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^merged_id2,
                  "disposition" => "stale_ignored",
                  "state" => "ignored"
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-unlisted-slot",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "客户周报规范",
                   "value" => "不应挤占已有槽位",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "merge_entry_ids" => [occ_a, occ_b]
                 }
               ]
             )

    # All 3 active entries in project-1 remain intact
    assert {:ok, intact} = TriageProductRuntime.list_active_context("project-1")
    assert Enum.sort(Enum.map(intact, & &1.entry_id)) == Enum.sort([merged_id2, occ_a, occ_b])

    # 6a. Retired-slot watermark protection: cannot merge older entries into a slot retired at higher ts
    assert {:ok, %{"entries" => [%{"entry_id" => high_id}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "m-high", [
               mk.("退役高水位槽", "高水位", "ref://high", t0 + 50_000)
             ])

    assert {:ok, %{"state" => "resolved"}} =
             TriageProductRuntime.resolve_project_context("project-1", "agent-1", high_id,
               reason: "obsolete"
             )

    assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored", "state" => "ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-retired-stale",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "退役高水位槽",
                   "value" => "旧水位尝试写回",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "merge_entry_ids" => [occ_a, occ_b]
                 }
               ]
             )

    # 6b. >20 sources truncation preserves max watermark even if the highest-ts ref is past index 20
    mk_multi = fn subj, prefix, start_i, count, ts_fn ->
      refs = for i <- start_i..(start_i + count - 1), do: "ref://#{prefix}-#{i}"

      attrs =
        for {ref, idx} <- Enum.with_index(refs) do
          %{
            "source_ref" => ref,
            "actor_id" => "router:a1",
            "message_ts" =>
              ts_fn.(idx) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
            "ts_verified" => true
          }
        end

      %{
        "kind" => "decision",
        "subject" => subj,
        "value" => "多出处规则",
        "confidence" => "explicit",
        "source_refs" => refs,
        "source_attribution" => attrs
      }
    end

    assert {:ok,
            %{"entries" => [%{"entry_id" => cap1}, %{"entry_id" => cap2}, %{"entry_id" => cap3}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-cap-seed",
               [
                 mk_multi.("多出处 1", "a", 1, 10, fn i -> t0 + 1_000 + i end),
                 mk_multi.("多出处 2", "b", 1, 10, fn i -> t0 + 2_000 + i end),
                 mk_multi.("多出处 3", "c", 1, 5, fn i -> t0 + 90_000 + i * 1_000 end)
               ]
             )

    assert {:error, :too_many_sources} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-cap-go",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "多出处汇总",
                   "value" => "超过 20 条出处必须拒绝",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "merge_entry_ids" => [cap1, cap2, cap3]
                 }
               ]
             )

    assert {:ok, cap_intact} = TriageProductRuntime.list_active_context("project-1")
    cap_ids = Enum.map(cap_intact, & &1.entry_id)
    assert cap1 in cap_ids and cap2 in cap_ids and cap3 in cap_ids

    # 7. Cross-kind merge promotion fails closed with {:error, :kind_mismatch} and zero mutation
    assert {:ok, %{"entries" => [%{"entry_id" => pf_id}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "m-pf", [
               %{
                 "kind" => "project_fact",
                 "subject" => "单仓事实",
                 "value" => "仅限模拟器",
                 "confidence" => "explicit",
                 "source_refs" => ["ref://pf-1"],
                 "source_attribution" => [
                   %{
                     "source_ref" => "ref://pf-1",
                     "actor_id" => "router:a1",
                     "message_ts" =>
                       (t0 + 1_000) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
                     "ts_verified" => true
                   }
                 ]
               }
             ])

    assert {:error, :kind_mismatch} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-kind-mismatch",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "试图提权",
                   "value" => "不应合并",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "merge_entry_ids" => [pf_id, occ_a]
                 }
               ]
             )

    assert {:ok, after_km} = TriageProductRuntime.list_active_context("project-1")
    km_ids = Enum.map(after_km, & &1.entry_id)
    assert pf_id in km_ids and occ_a in km_ids

    # 8. follow_up merge advancing next_check_at without strictly newer source fails closed
    mk_fu = fn subj, ref, ts_ms, check_iso ->
      %{
        "kind" => "follow_up",
        "subject" => subj,
        "value" => "等待反馈",
        "confidence" => "explicit",
        "next_check_at" => check_iso,
        "follow_up_basis" => "agent_owned",
        "source_refs" => [ref],
        "source_attribution" => [
          %{
            "source_ref" => ref,
            "actor_id" => "router:a1",
            "message_ts" => ts_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
            "ts_verified" => true
          }
        ]
      }
    end

    assert {:ok, %{"entries" => [%{"entry_id" => fu1}, %{"entry_id" => fu2}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-fu-seed",
               [
                 mk_fu.("跟进 A", "ref://fu-1", t0 + 1_000, "2026-12-28T10:00:00Z"),
                 mk_fu.("跟进 B", "ref://fu-2", t0 + 2_000, "2026-12-28T12:00:00Z")
               ]
             )

    # Pure postpone (14:00Z > 10:00Z) with no newer source is rejected
    assert {:error, :follow_up_reschedule_requires_newer_source} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-fu-postpone-bad",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "合并跟进",
                   "value" => "顺延到下午",
                   "confidence" => "explicit",
                   "next_check_at" => "2026-12-28T14:00:00Z",
                   "follow_up_basis" => "agent_owned",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "merge_entry_ids" => [fu1, fu2]
                 }
               ]
             )

    # P1-1a: Forging a newer timestamp on an existing ref ("ref://fu-1") to postpone is rejected
    assert {:error, :source_timestamp_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-fu-forge-ts",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "合并跟进",
                   "value" => "伪造旧出处新时间",
                   "confidence" => "explicit",
                   "next_check_at" => "2026-12-28T14:00:00Z",
                   "follow_up_basis" => "agent_owned",
                   "source_refs" => ["ref://fu-1"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "ref://fu-1",
                       "actor_id" => "router:a1",
                       "message_ts" =>
                         (t0 + 9_000)
                         |> DateTime.from_unix!(:millisecond)
                         |> DateTime.to_iso8601(),
                       "ts_verified" => true
                     }
                   ],
                   "merge_entry_ids" => [fu1, fu2]
                 }
               ]
             )

    # P1-1b: Re-submitting old ref (same ts) + an earlier brand-new ref still fails postpone check
    assert {:error, :follow_up_reschedule_requires_newer_source} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-fu-old-plus-early-new",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "合并跟进",
                   "value" => "旧出处加较早新出处",
                   "confidence" => "explicit",
                   "next_check_at" => "2026-12-28T14:00:00Z",
                   "follow_up_basis" => "agent_owned",
                   "source_refs" => ["ref://fu-1", "ref://fu-early"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "ref://fu-1",
                       "actor_id" => "router:a1",
                       "message_ts" =>
                         (t0 + 1_000)
                         |> DateTime.from_unix!(:millisecond)
                         |> DateTime.to_iso8601(),
                       "ts_verified" => true
                     },
                     %{
                       "source_ref" => "ref://fu-early",
                       "actor_id" => "router:a1",
                       "message_ts" =>
                         (t0 + 1_500)
                         |> DateTime.from_unix!(:millisecond)
                         |> DateTime.to_iso8601(),
                       "ts_verified" => true
                     }
                   ],
                   "merge_entry_ids" => [fu1, fu2]
                 }
               ]
             )

    # P1-1c: Strictly newer independent ref succeeds in postponing and preserves all old + new refs
    assert {:ok, %{"entries" => [%{"entry_id" => fu_postponed, "disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-fu-postpone-ok",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "合并跟进",
                   "value" => "收到新进展后顺延",
                   "confidence" => "explicit",
                   "next_check_at" => "2026-12-28T14:00:00Z",
                   "follow_up_basis" => "agent_owned",
                   "source_refs" => ["ref://fu-fresh"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "ref://fu-fresh",
                       "actor_id" => "router:a1",
                       "message_ts" =>
                         (t0 + 10_000)
                         |> DateTime.from_unix!(:millisecond)
                         |> DateTime.to_iso8601(),
                       "ts_verified" => true
                     }
                   ],
                   "merge_entry_ids" => [fu1, fu2]
                 }
               ]
             )

    assert {:ok, [fu_row | _]} =
             TriageProductRuntime.list_active_context("project-1", entry_ids: [fu_postponed])

    assert fu_row.payload["source_refs"] == ["ref://fu-1", "ref://fu-2", "ref://fu-fresh"]

    # P1-2: Original verified speaker actor_id is preserved over Router re-submission
    # in BOTH normal merge branch AND exact subset-collision branch
    sp_ts = (t0 + 20_000) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    sp2_ts = (t0 + 21_000) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

    assert {:ok, %{"entries" => [%{"entry_id" => sp1}, %{"entry_id" => sp2}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-sp-seed",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "发言人归属规则 A",
                   "value" => "值 A",
                   "confidence" => "explicit",
                   "source_refs" => ["slack://T1/C1/20000/1"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "slack://T1/C1/20000/1",
                       "actor_id" => "slack:U_REAL_SPEAKER_1",
                       "message_ts" => sp_ts,
                       "ts_verified" => true
                     }
                   ]
                 },
                 %{
                   "kind" => "decision",
                   "subject" => "发言人归属规则 B",
                   "value" => "值 B",
                   "confidence" => "explicit",
                   "source_refs" => ["slack://T1/C1/21000/2"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "slack://T1/C1/21000/2",
                       "actor_id" => "slack:U_REAL_SPEAKER_2",
                       "message_ts" => sp2_ts,
                       "ts_verified" => true
                     }
                   ]
                 }
               ]
             )

    # Normal merge re-submitting sp1's ref with router:bot actor_id must keep U_REAL_SPEAKER_1
    assert {:ok, %{"entries" => [%{"entry_id" => sp_merged, "disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-sp-normal",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "发言人归属汇总",
                   "value" => "合并值",
                   "confidence" => "explicit",
                   "source_refs" => ["slack://T1/C1/20000/1"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "slack://T1/C1/20000/1",
                       "actor_id" => "router:bot",
                       "message_ts" => sp_ts,
                       "ts_verified" => true
                     }
                   ],
                   "merge_entry_ids" => [sp1, sp2]
                 }
               ]
             )

    assert {:ok, [sp_row | _]} =
             TriageProductRuntime.list_active_context("project-1", entry_ids: [sp_merged])

    assert Enum.find(
             sp_row.payload["source_attribution"],
             &(&1["source_ref"] == "slack://T1/C1/20000/1")
           )[
             "actor_id"
           ] == "slack:U_REAL_SPEAKER_1"

    # Exact subset-collision merge re-submitting sp1's ref with router:bot must ALSO keep U_REAL_SPEAKER_1
    assert {:ok, %{"entries" => [%{"entry_id" => sp_dup}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-sp-dup",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "发言人归属副本",
                   "value" => "副本",
                   "confidence" => "explicit",
                   "source_refs" => ["slack://T1/C1/20000/1"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "slack://T1/C1/20000/1",
                       "actor_id" => "router:other",
                       "message_ts" => sp_ts,
                       "ts_verified" => true
                     }
                   ]
                 }
               ]
             )

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^sp_merged,
                  "subject" => "发言人归属汇总",
                  "disposition" => "superseded"
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-sp-exact",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "发言人归属汇总",
                   "value" => "合并值",
                   "confidence" => "explicit",
                   "source_refs" => ["slack://T1/C1/20000/1"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "slack://T1/C1/20000/1",
                       "actor_id" => "router:bot",
                       "message_ts" => sp_ts,
                       "ts_verified" => true
                     }
                   ],
                   "merge_entry_ids" => [sp_merged, sp_dup]
                 }
               ]
             )

    assert {:ok, [sp_exact_row | _]} =
             TriageProductRuntime.list_active_context("project-1", entry_ids: [sp_merged])

    assert Enum.find(
             sp_exact_row.payload["source_attribution"],
             &(&1["source_ref"] == "slack://T1/C1/20000/1")
           )["actor_id"] == "slack:U_REAL_SPEAKER_1"

    # R2-P1-1: Reverse order [router_proxy, real_speaker] (omitting sources) ALSO preserves real speaker
    # in BOTH normal merge branch AND exact subset-collision branch
    assert {:ok, %{"entries" => [%{"entry_id" => rev_proxy}, %{"entry_id" => rev_real}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-rev-seed",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "反序归属代理",
                   "value" => "合并内容",
                   "confidence" => "explicit",
                   "source_refs" => ["slack://T1/C1/30000/1"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "slack://T1/C1/30000/1",
                       "actor_id" => "router:other",
                       "message_ts" => sp_ts,
                       "ts_verified" => true
                     }
                   ]
                 },
                 %{
                   "kind" => "decision",
                   "subject" => "反序归属真人",
                   "value" => "合并内容",
                   "confidence" => "explicit",
                   "source_refs" => ["slack://T1/C1/30000/1", "slack://T1/C1/30001/2"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "slack://T1/C1/30000/1",
                       "actor_id" => "slack:U_REAL_REV",
                       "message_ts" => sp_ts,
                       "ts_verified" => true
                     },
                     %{
                       "source_ref" => "slack://T1/C1/30001/2",
                       "actor_id" => "slack:U_REAL_REV_2",
                       "message_ts" => sp2_ts,
                       "ts_verified" => true
                     }
                   ]
                 }
               ]
             )

    # Reverse-order exact subset-collision ([rev_proxy, rev_real] with source_refs: [])
    assert {:ok, %{"entries" => [%{"entry_id" => ^rev_real, "disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-rev-exact",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "反序归属真人",
                   "value" => "合并内容",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "merge_entry_ids" => [rev_proxy, rev_real]
                 }
               ]
             )

    assert {:ok, [rev_exact_row | _]} =
             TriageProductRuntime.list_active_context("project-1", entry_ids: [rev_real])

    rev_attr =
      Enum.find(
        rev_exact_row.payload["source_attribution"],
        &(&1["source_ref"] == "slack://T1/C1/30000/1")
      )

    assert rev_attr["actor_id"] == "slack:U_REAL_REV"
    assert rev_attr["message_ts"] == sp_ts

    # Reverse-order normal merge ([rev_proxy2, rev_real])
    assert {:ok, %{"entries" => [%{"entry_id" => rev_proxy2}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-rev-proxy2",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "反序普通代理",
                   "value" => "旧值",
                   "confidence" => "explicit",
                   "source_refs" => ["slack://T1/C1/30000/1"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "slack://T1/C1/30000/1",
                       "actor_id" => "router:proxy2",
                       "message_ts" => sp_ts,
                       "ts_verified" => true
                     }
                   ]
                 }
               ]
             )

    assert {:ok, %{"entries" => [%{"entry_id" => rev_norm_id, "disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-rev-normal",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "反序普通汇总",
                   "value" => "新合并内容",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "merge_entry_ids" => [rev_proxy2, rev_real]
                 }
               ]
             )

    assert {:ok, [rev_norm_row | _]} =
             TriageProductRuntime.list_active_context("project-1", entry_ids: [rev_norm_id])

    assert Enum.find(
             rev_norm_row.payload["source_attribution"],
             &(&1["source_ref"] == "slack://T1/C1/30000/1")
           )["actor_id"] == "slack:U_REAL_REV"

    # R2-P1-1 conflict: two distinct verified direct speakers on same ref -> :source_attribution_conflict
    assert {:ok, %{"entries" => [%{"entry_id" => ac_a}, %{"entry_id" => ac_b}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-ac-seed",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "归属冲突 A",
                   "value" => "A",
                   "confidence" => "explicit",
                   "source_refs" => ["slack://T1/C1/40000/1"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "slack://T1/C1/40000/1",
                       "actor_id" => "slack:U_A",
                       "message_ts" => sp_ts,
                       "ts_verified" => true
                     }
                   ]
                 },
                 %{
                   "kind" => "decision",
                   "subject" => "归属冲突 B",
                   "value" => "B",
                   "confidence" => "explicit",
                   "source_refs" => ["slack://T1/C1/40000/1"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "slack://T1/C1/40000/1",
                       "actor_id" => "slack:U_B",
                       "message_ts" => sp_ts,
                       "ts_verified" => true
                     }
                   ]
                 }
               ]
             )

    assert {:error, :source_attribution_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-ac-conflict",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "归属冲突合并",
                   "value" => "不应写入",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "merge_entry_ids" => [ac_a, ac_b]
                 }
               ]
             )

    assert {:ok, ac_intact} = TriageProductRuntime.list_active_context("project-1")
    ac_ids = Enum.map(ac_intact, & &1.entry_id)
    assert ac_a in ac_ids and ac_b in ac_ids

    # R2-P1-2: Two targets with conflicting verified timestamps on the same ref -> :source_timestamp_conflict
    # regardless of order ([ts_a, ts_b], [ts_b, ts_a]), with empty sources or with sources: [R@t1]
    assert {:ok, %{"entries" => [%{"entry_id" => ts_a}, %{"entry_id" => ts_b}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-ts-seed",
               [
                 mk.("时间冲突 A", "A", "ref://shared-ts", t0 + 1_000),
                 mk.("时间冲突 B", "B", "ref://shared-ts", t0 + 5_000)
               ]
             )

    for {ids, refs, attrs} <- [
          {[ts_a, ts_b], [], []},
          {[ts_b, ts_a], [], []},
          {[ts_a, ts_b], ["ref://shared-ts"],
           [
             %{
               "source_ref" => "ref://shared-ts",
               "actor_id" => "router:a1",
               "message_ts" =>
                 (t0 + 1_000) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
               "ts_verified" => true
             }
           ]}
        ] do
      assert {:error, :source_timestamp_conflict} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "m-ts-conflict",
                 [
                   %{
                     "kind" => "decision",
                     "subject" => "时间冲突合并",
                     "value" => "不应写入",
                     "confidence" => "explicit",
                     "source_refs" => refs,
                     "source_attribution" => attrs,
                     "merge_entry_ids" => ids
                   }
                 ]
               )
    end

    assert {:ok, ts_intact} = TriageProductRuntime.list_active_context("project-1")
    ts_ids = Enum.map(ts_intact, & &1.entry_id)
    assert ts_a in ts_ids and ts_b in ts_ids

    # Keep next_check_at <= earliest target without new source succeeds on fresh pair
    assert {:ok, %{"entries" => [%{"entry_id" => fu3}, %{"entry_id" => fu4}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-fu-seed-2",
               [
                 mk_fu.("跟进 C", "ref://fu-3", t0 + 1_000, "2026-12-28T10:00:00Z"),
                 mk_fu.("跟进 D", "ref://fu-4", t0 + 2_000, "2026-12-28T12:00:00Z")
               ]
             )

    assert {:ok, %{"entries" => [%{"entry_id" => fu_merged, "disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-fu-keep-ok",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "合并跟进 2",
                   "value" => "保留最早回看时间",
                   "confidence" => "explicit",
                   "next_check_at" => "2026-12-28T10:00:00Z",
                   "follow_up_basis" => "agent_owned",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "merge_entry_ids" => [fu3, fu4]
                 }
               ]
             )

    assert is_binary(fu_merged)

    # 9. Concurrent reverse-order merges serialize cleanly without deadlock
    assert {:ok, %{"entries" => [%{"entry_id" => c1}, %{"entry_id" => c2}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "m-conc-seed",
               [
                 mk.("并发规则 1", "规则内容", "ref://c-1", t0 + 1_000),
                 mk.("并发规则 2", "规则内容补充", "ref://c-2", t0 + 2_000)
               ]
             )

    t_a =
      Task.async(fn ->
        TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "m-conc-a", [
          %{
            "kind" => "decision",
            "subject" => "并发规则汇总",
            "value" => "汇总 A",
            "confidence" => "explicit",
            "source_refs" => [],
            "source_attribution" => [],
            "merge_entry_ids" => [c1, c2]
          }
        ])
      end)

    t_b =
      Task.async(fn ->
        TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "m-conc-b", [
          %{
            "kind" => "decision",
            "subject" => "并发规则汇总",
            "value" => "汇总 B",
            "confidence" => "explicit",
            "source_refs" => [],
            "source_attribution" => [],
            "merge_entry_ids" => [c2, c1]
          }
        ])
      end)

    {:ok, %{"entries" => [res_a]}} = Task.await(t_a, :infinity)
    {:ok, %{"entries" => [res_b]}} = Task.await(t_b, :infinity)

    assert Enum.sort([res_a["disposition"], res_b["disposition"]]) == [
             "stale_ignored",
             "superseded"
           ]
  end

  test "decision -> project_fact reclassification inherits provenance without newer sources and preserves all safety invariants" do
    mk_attr = fn ref, ts_ms, actor ->
      %{
        "source_ref" => ref,
        "actor_id" => actor,
        "message_ts" => ts_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
        "ts_verified" => true
      }
    end

    t0 = 1_766_000_000_000

    assert {:ok, %{"entries" => [%{"entry_id" => dec_id}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "d2f-1", [
               %{
                 "kind" => "decision",
                 "subject" => "HarmonyOS build target",
                 "value" => "Target API 12 for Q1 milestone",
                 "confidence" => "explicit",
                 "source_refs" => ["ref://hm-1"],
                 "source_attribution" => [mk_attr.("ref://hm-1", t0, "slack:u_alice")]
               }
             ])

    # 1. Demote decision -> project_fact omitting source_refs inherits original verified provenance.
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => fact_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^dec_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "d2f-2", [
               %{
                 "kind" => "project_fact",
                 "subject" => "HarmonyOS build target",
                 "value" => "Target API 12 for Q1 milestone",
                 "confidence" => "explicit",
                 "source_refs" => [],
                 "source_attribution" => [],
                 "supersedes_entry_id" => dec_id
               }
             ])

    assert {:ok, [%{entry_id: ^fact_id, kind: "project_fact", payload: fact_payload}]} =
             TriageProductRuntime.list_active_context("project-1",
               kinds: ["project_fact", "decision"],
               knowledge_scopes: ["project"]
             )

    assert fact_payload["source_refs"] == ["ref://hm-1"]

    assert [%{"source_ref" => "ref://hm-1", "actor_id" => "slack:u_alice"}] =
             fact_payload["source_attribution"]

    # 2. Repeating the same demotion after decision is already superseded returns stale_ignored (idempotent).
    assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored", "entry_id" => ^fact_id}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "d2f-3", [
               %{
                 "kind" => "project_fact",
                 "subject" => "HarmonyOS build target",
                 "value" => "Target API 12 for Q1 milestone",
                 "confidence" => "explicit",
                 "source_refs" => [],
                 "source_attribution" => [],
                 "supersedes_entry_id" => dec_id
               }
             ])

    # 3. Replaying the old decision at original timestamp is blocked by retired decision watermark
    #    (both exact replay AND different-value + new-ref replay at t0; strictly newer t0 + 1_000 succeeds).
    assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "d2f-4", [
               %{
                 "kind" => "decision",
                 "subject" => "HarmonyOS build target",
                 "value" => "Target API 12 for Q1 milestone",
                 "confidence" => "explicit",
                 "source_refs" => ["ref://hm-1"],
                 "source_attribution" => [mk_attr.("ref://hm-1", t0, "slack:u_alice")]
               }
             ])

    assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "d2f-4b", [
               %{
                 "kind" => "decision",
                 "subject" => "HarmonyOS build target",
                 "value" => "Different stale value at same t0",
                 "confidence" => "explicit",
                 "source_refs" => ["ref://hm-stale-new-ref"],
                 "source_attribution" => [
                   mk_attr.("ref://hm-stale-new-ref", t0, "slack:u_alice")
                 ]
               }
             ])

    assert {:ok, []} =
             TriageProductRuntime.list_active_context("project-1",
               query: "HarmonyOS",
               kinds: ["decision"],
               knowledge_scopes: ["project"]
             )

    assert {:ok, %{"entries" => [%{"disposition" => "created", "entry_id" => new_hm_dec}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "d2f-4c", [
               %{
                 "kind" => "decision",
                 "subject" => "HarmonyOS build target",
                 "value" => "New rule at t0 + 1_000",
                 "confidence" => "explicit",
                 "source_refs" => ["ref://hm-newer"],
                 "source_attribution" => [
                   mk_attr.("ref://hm-newer", t0 + 1_000, "slack:u_alice")
                 ]
               }
             ])

    assert {:ok, %{}} =
             TriageProductRuntime.resolve_project_context("project-1", "agent-1", new_hm_dec,
               reason: "obsolete"
             )

    # 3b. Rewriting value during decision -> project_fact WITHOUT strictly newer source is rejected (stale_ignored).
    assert {:ok, %{"entries" => [%{"entry_id" => rewrite_dec_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-rw-1",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Rewrite guard",
                   "value" => "Original immutable wording",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://rw-1"],
                   "source_attribution" => [mk_attr.("ref://rw-1", t0 + 500, "slack:u_alice")]
                 }
               ]
             )

    assert {:ok,
            %{"entries" => [%{"disposition" => "stale_ignored", "entry_id" => ^rewrite_dec_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-rw-2",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Rewrite guard",
                   "value" => "Fabricated rewrite with empty sources",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => rewrite_dec_id
                 }
               ]
             )

    assert {:ok,
            %{"entries" => [%{"disposition" => "stale_ignored", "entry_id" => ^rewrite_dec_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-rw-3",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Rewrite guard",
                   "value" => "Fabricated rewrite at same timestamp",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://rw-1"],
                   "source_attribution" => [mk_attr.("ref://rw-1", t0 + 500, "slack:u_alice")],
                   "supersedes_entry_id" => rewrite_dec_id
                 }
               ]
             )

    assert {:ok, [%{entry_id: ^rewrite_dec_id, kind: "decision"}]} =
             TriageProductRuntime.list_active_context("project-1",
               query: "Rewrite guard",
               kinds: ["decision", "project_fact"],
               knowledge_scopes: ["project"]
             )

    # 3b-cross. Changing subject (even with identical value) without strictly newer source is rejected.
    assert {:ok, %{"entries" => [%{"entry_id" => cross_other_fact_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-xsub-0",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Cross subject B",
                   "value" => "Older distinct B value",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://xsub-b0"],
                   "source_attribution" => [mk_attr.("ref://xsub-b0", t0 - 1_000, "slack:u_bob")]
                 }
               ]
             )

    # (i) omit sources, (ii) same timestamp, (iii) destination B occupied by older distinct value + omit sources
    for {batch_id, dest_subj, refs, attrs} <- [
          {"d2f-xsub-1", "Cross subject empty", [], []},
          {"d2f-xsub-2", "Cross subject same-ts", ["ref://rw-1"],
           [mk_attr.("ref://rw-1", t0 + 500, "slack:u_alice")]},
          {"d2f-xsub-3", "Cross subject B", [], []}
        ] do
      assert {:ok,
              %{"entries" => [%{"disposition" => "stale_ignored", "entry_id" => ^rewrite_dec_id}]}} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 batch_id,
                 [
                   %{
                     "kind" => "project_fact",
                     "subject" => dest_subj,
                     "value" => "Original immutable wording",
                     "confidence" => "explicit",
                     "source_refs" => refs,
                     "source_attribution" => attrs,
                     "supersedes_entry_id" => rewrite_dec_id
                   }
                 ]
               )
    end

    assert {:ok, [%{entry_id: ^rewrite_dec_id, kind: "decision"}]} =
             TriageProductRuntime.list_active_context("project-1",
               query: "Rewrite guard",
               kinds: ["decision", "project_fact"],
               knowledge_scopes: ["project"]
             )

    assert {:ok,
            [%{entry_id: ^cross_other_fact_id, payload: %{"value" => "Older distinct B value"}}]} =
             TriageProductRuntime.list_active_context("project-1",
               query: "Cross subject B",
               kinds: ["project_fact"],
               knowledge_scopes: ["project"]
             )

    # Strictly newer source (t0 + 1_500) allows cross-subject demotion.
    assert {:ok,
            %{
              "entries" => [
                %{"disposition" => "superseded", "superseded_entry_id" => ^rewrite_dec_id}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-xsub-4",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Cross subject promoted",
                   "value" => "Original immutable wording",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://rw-new"],
                   "source_attribution" => [
                     mk_attr.("ref://rw-new", t0 + 1_500, "slack:u_alice")
                   ],
                   "supersedes_entry_id" => rewrite_dec_id
                 }
               ]
             )

    # 3c. Empty project_fact slot with retired record at >= watermark rejects equal-timestamp same-subject demotion.
    assert {:ok, %{"entries" => [%{"entry_id" => ret_dec_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-ret-0",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Retired dest slot",
                   "value" => "Original immutable wording",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://ret-d1"],
                   "source_attribution" => [mk_attr.("ref://ret-d1", t0 + 500, "slack:u_alice")]
                 }
               ]
             )

    assert {:ok, %{"entries" => [%{"entry_id" => retired_fact_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-ret-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Retired dest slot",
                   "value" => "Already retired at t0+500",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://ret-f1"],
                   "source_attribution" => [mk_attr.("ref://ret-f1", t0 + 500, "slack:u_alice")]
                 }
               ]
             )

    assert {:ok, %{}} =
             TriageProductRuntime.resolve_project_context("project-1", "agent-1", retired_fact_id,
               reason: "obsolete"
             )

    assert {:ok,
            %{"entries" => [%{"disposition" => "stale_ignored", "entry_id" => ^retired_fact_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-ret-2",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Retired dest slot",
                   "value" => "Original immutable wording",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => ret_dec_id
                 }
               ]
             )

    # 3d. Occupied project_fact slot with same subject+value reinforces losslessly and supersedes decision.
    assert {:ok, %{"entries" => [%{"entry_id" => same_dec_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-occ-0",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Same value dest",
                   "value" => "Original immutable wording",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://same-d1"],
                   "source_attribution" => [mk_attr.("ref://same-d1", t0 + 600, "slack:u_alice")]
                 }
               ]
             )

    assert {:ok, %{"entries" => [%{"entry_id" => same_fact_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-occ-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Same value dest",
                   "value" => "Original immutable wording",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://same-f1"],
                   "source_attribution" => [mk_attr.("ref://same-f1", t0 + 400, "slack:u_bob")]
                 }
               ]
             )

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^same_fact_id,
                  "disposition" => "reinforced",
                  "superseded_entry_id" => ^same_dec_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-occ-2",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Same value dest",
                   "value" => "Original immutable wording",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => same_dec_id
                 }
               ]
             )

    # Readback verifies lossless source_refs, source_attribution, advanced evidence_at_ms, and retired decision.
    assert {:ok, [%{entry_id: ^same_fact_id, kind: "project_fact", payload: same_fact_payload}]} =
             TriageProductRuntime.list_active_context("project-1",
               query: "Same value dest",
               kinds: ["decision", "project_fact"],
               knowledge_scopes: ["project"]
             )

    assert same_fact_payload["source_refs"] == ["ref://same-d1", "ref://same-f1"]
    assert same_fact_payload["evidence_at_ms"] == t0 + 600

    assert Enum.map(same_fact_payload["source_attribution"], &{&1["source_ref"], &1["actor_id"]}) ==
             [{"ref://same-d1", "slack:u_alice"}, {"ref://same-f1", "slack:u_bob"}]

    assert {:ok,
            %{"entries" => [%{"disposition" => "stale_ignored", "entry_id" => ^same_fact_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-occ-3",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Same value dest",
                   "value" => "Original immutable wording",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => same_dec_id
                 }
               ]
             )

    # 3d-dup: Same-value occupied slot with identical sources returns "duplicate" and supersedes decision.
    assert {:ok, %{"entries" => [%{"entry_id" => dup_dec_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-dup-0",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Dup occupied slot",
                   "value" => "Identical source value",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://dup-1"],
                   "source_attribution" => [mk_attr.("ref://dup-1", t0 + 700, "slack:u_alice")]
                 }
               ]
             )

    assert {:ok, %{"entries" => [%{"entry_id" => dup_fact_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-dup-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Dup occupied slot",
                   "value" => "Identical source value",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://dup-1"],
                   "source_attribution" => [mk_attr.("ref://dup-1", t0 + 700, "slack:u_alice")]
                 }
               ]
             )

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^dup_fact_id,
                  "disposition" => "duplicate",
                  "superseded_entry_id" => ^dup_dec_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-dup-2",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Dup occupied slot",
                   "value" => "Identical source value",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => dup_dec_id
                 }
               ]
             )

    # 3d-conflicts: Occupied same-value slot enforces 3-way timestamp conflict, speaker conflict, and >20 cap fail-closed.
    assert {:ok, %{"entries" => [%{"entry_id" => occ_ts_dec}, %{"entry_id" => occ_ts_fact}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-occts-0",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Occ ts conflict",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://occ-ts"],
                   "source_attribution" => [mk_attr.("ref://occ-ts", t0 + 800, "slack:u_alice")]
                 },
                 %{
                   "kind" => "project_fact",
                   "subject" => "Occ ts conflict",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://occ-ts"],
                   "source_attribution" => [mk_attr.("ref://occ-ts", t0 + 900, "slack:u_alice")]
                 }
               ]
             )

    assert {:error, :source_timestamp_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-occts-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Occ ts conflict",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => occ_ts_dec
                 }
               ]
             )

    assert {:ok, rows_occts} =
             TriageProductRuntime.list_active_context("project-1",
               query: "Occ ts conflict",
               kinds: ["decision", "project_fact"],
               knowledge_scopes: ["project"]
             )

    rows_occts =
      rows_occts |> Enum.filter(&(&1.payload["subject"] == "Occ ts conflict"))

    assert Enum.sort(Enum.map(rows_occts, & &1.entry_id)) == Enum.sort([occ_ts_dec, occ_ts_fact])
    assert Enum.all?(rows_occts, &(&1.payload["source_refs"] == ["ref://occ-ts"]))

    assert hd(Enum.find(rows_occts, &(&1.entry_id == occ_ts_dec)).payload["source_attribution"])[
             "message_ts"
           ] == DateTime.to_iso8601(DateTime.from_unix!(t0 + 800, :millisecond))

    assert hd(Enum.find(rows_occts, &(&1.entry_id == occ_ts_fact)).payload["source_attribution"])[
             "message_ts"
           ] == DateTime.to_iso8601(DateTime.from_unix!(t0 + 900, :millisecond))

    assert {:ok, %{"entries" => [%{"entry_id" => occ_sp_dec}, %{"entry_id" => occ_sp_fact}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-occsp-0",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Occ sp conflict",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://occ-sp"],
                   "source_attribution" => [mk_attr.("ref://occ-sp", t0 + 800, "slack:u_alice")]
                 },
                 %{
                   "kind" => "project_fact",
                   "subject" => "Occ sp conflict",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://occ-sp"],
                   "source_attribution" => [mk_attr.("ref://occ-sp", t0 + 800, "slack:u_bob")]
                 }
               ]
             )

    assert {:error, :source_attribution_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-occsp-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Occ sp conflict",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => occ_sp_dec
                 }
               ]
             )

    assert {:ok, rows_occsp} =
             TriageProductRuntime.list_active_context("project-1",
               query: "Occ sp conflict",
               kinds: ["decision", "project_fact"],
               knowledge_scopes: ["project"]
             )

    rows_occsp =
      rows_occsp |> Enum.filter(&(&1.payload["subject"] == "Occ sp conflict"))

    assert Enum.sort(Enum.map(rows_occsp, & &1.entry_id)) == Enum.sort([occ_sp_dec, occ_sp_fact])
    assert Enum.all?(rows_occsp, &(&1.payload["source_refs"] == ["ref://occ-sp"]))

    assert hd(Enum.find(rows_occsp, &(&1.entry_id == occ_sp_dec)).payload["source_attribution"])[
             "actor_id"
           ] == "slack:u_alice"

    assert hd(Enum.find(rows_occsp, &(&1.entry_id == occ_sp_fact)).payload["source_attribution"])[
             "actor_id"
           ] == "slack:u_bob"

    # True 3-way conflict: non-empty incoming source in item conflicts with fresh_active on same ref.
    assert {:ok, %{"entries" => [%{"entry_id" => tri_dec}, %{"entry_id" => tri_fact}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-tri-0",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Three way slot",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://tri-d"],
                   "source_attribution" => [mk_attr.("ref://tri-d", t0 + 800, "slack:u_alice")]
                 },
                 %{
                   "kind" => "project_fact",
                   "subject" => "Three way slot",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://tri-f"],
                   "source_attribution" => [mk_attr.("ref://tri-f", t0 + 800, "slack:u_bob")]
                 }
               ]
             )

    assert {:error, :source_attribution_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-tri-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Three way slot",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://tri-f"],
                   "source_attribution" => [mk_attr.("ref://tri-f", t0 + 800, "slack:u_carol")],
                   "supersedes_entry_id" => tri_dec
                 }
               ]
             )

    assert {:ok, rows_tri} =
             TriageProductRuntime.list_active_context("project-1",
               query: "Three way slot",
               kinds: ["decision", "project_fact"],
               knowledge_scopes: ["project"]
             )

    rows_tri = Enum.filter(rows_tri, &(&1.payload["subject"] == "Three way slot"))
    assert Enum.sort(Enum.map(rows_tri, & &1.entry_id)) == Enum.sort([tri_dec, tri_fact])

    # 3d-diff: Different-value occupied slot checks overlapping provenance conflicts and does not leak old-value refs.
    # (1) Timestamp conflict on shared ref
    assert {:ok, %{"entries" => [%{"entry_id" => diff_ts_fact}, %{"entry_id" => diff_ts_dec}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-diffts-0",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Diff ts slot",
                   "value" => "Old fact B",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://diff-r"],
                   "source_attribution" => [mk_attr.("ref://diff-r", t0 + 100, "slack:u_bob")]
                 },
                 %{
                   "kind" => "decision",
                   "subject" => "Diff ts slot",
                   "value" => "New dec A",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://diff-r"],
                   "source_attribution" => [mk_attr.("ref://diff-r", t0 + 200, "slack:u_bob")]
                 }
               ]
             )

    assert {:error, :source_timestamp_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-diffts-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Diff ts slot",
                   "value" => "New dec A",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => diff_ts_dec
                 }
               ]
             )

    assert {:ok, rows_diffts} =
             TriageProductRuntime.list_active_context("project-1",
               query: "Diff ts slot",
               kinds: ["decision", "project_fact"],
               knowledge_scopes: ["project"]
             )

    rows_diffts = Enum.filter(rows_diffts, &(&1.payload["subject"] == "Diff ts slot"))

    assert Enum.sort(Enum.map(rows_diffts, & &1.entry_id)) ==
             Enum.sort([diff_ts_dec, diff_ts_fact])

    assert Enum.find(rows_diffts, &(&1.entry_id == diff_ts_fact)).payload["value"] == "Old fact B"

    assert hd(
             Enum.find(rows_diffts, &(&1.entry_id == diff_ts_fact)).payload["source_attribution"]
           )["message_ts"] == DateTime.to_iso8601(DateTime.from_unix!(t0 + 100, :millisecond))

    # (2) Speaker conflict on shared ref
    assert {:ok, %{"entries" => [%{"entry_id" => diff_sp_fact}, %{"entry_id" => diff_sp_dec}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-diffsp-0",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Diff sp slot",
                   "value" => "Old fact B",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://diff-sp-r"],
                   "source_attribution" => [mk_attr.("ref://diff-sp-r", t0 + 100, "slack:u_bob")]
                 },
                 %{
                   "kind" => "decision",
                   "subject" => "Diff sp slot",
                   "value" => "New dec A",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://diff-sp-r", "ref://diff-sp-s"],
                   "source_attribution" => [
                     mk_attr.("ref://diff-sp-r", t0 + 100, "slack:u_alice"),
                     mk_attr.("ref://diff-sp-s", t0 + 200, "slack:u_alice")
                   ]
                 }
               ]
             )

    assert {:error, :source_attribution_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-diffsp-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Diff sp slot",
                   "value" => "New dec A",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => diff_sp_dec
                 }
               ]
             )

    assert {:ok, rows_diffsp} =
             TriageProductRuntime.list_active_context("project-1",
               query: "Diff sp slot",
               kinds: ["decision", "project_fact"],
               knowledge_scopes: ["project"]
             )

    rows_diffsp = Enum.filter(rows_diffsp, &(&1.payload["subject"] == "Diff sp slot"))

    assert Enum.sort(Enum.map(rows_diffsp, & &1.entry_id)) ==
             Enum.sort([diff_sp_dec, diff_sp_fact])

    assert hd(
             Enum.find(rows_diffsp, &(&1.entry_id == diff_sp_fact)).payload["source_attribution"]
           )["actor_id"] == "slack:u_bob"

    # (3) Conflict-free different-value replacement supersedes both and keeps only new fact A's refs
    assert {:ok, %{"entries" => [%{"entry_id" => diff_ok_fact}, %{"entry_id" => diff_ok_dec}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-diffok-0",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Diff clean slot",
                   "value" => "Old fact B",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://diff-old-b"],
                   "source_attribution" => [
                     mk_attr.("ref://diff-old-b", t0 + 100, "slack:u_bob")
                   ]
                 },
                 %{
                   "kind" => "decision",
                   "subject" => "Diff clean slot",
                   "value" => "New dec A",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://diff-new-a"],
                   "source_attribution" => [
                     mk_attr.("ref://diff-new-a", t0 + 200, "slack:u_alice")
                   ]
                 }
               ]
             )

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => diff_new_fact_id,
                  "disposition" => "superseded",
                  "superseded_entry_ids" => [^diff_ok_dec, ^diff_ok_fact]
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-diffok-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Diff clean slot",
                   "value" => "New dec A",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => diff_ok_dec
                 }
               ]
             )

    assert {:ok, diff_ok_rows} =
             TriageProductRuntime.list_active_context("project-1",
               query: "Diff clean slot",
               kinds: ["decision", "project_fact"],
               knowledge_scopes: ["project"]
             )

    assert [%{entry_id: ^diff_new_fact_id, kind: "project_fact", payload: diff_ok_payload}] =
             Enum.filter(diff_ok_rows, &(&1.payload["subject"] == "Diff clean slot"))

    assert diff_ok_payload["source_refs"] == ["ref://diff-new-a"]
    assert diff_ok_payload["value"] == "New dec A"

    %{rows: retired_states} =
      Repo.query!(
        "SELECT entry_id, state FROM triage_context_entries WHERE entry_id = ANY($1::text[])",
        [[diff_ok_dec, diff_ok_fact]]
      )

    assert Enum.all?(retired_states, fn [_id, state] -> state == "superseded" end)

    # 3d-extra: Same-batch replay, case/whitespace subject normalization, exact 20 sources, and credential-bearing inherited source.
    assert {:ok, %{"entries" => [%{"entry_id" => norm_dec_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-norm-0",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "MixedCase Target",
                   "value" => "Exact value",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://norm-1"],
                   "source_attribution" => [mk_attr.("ref://norm-1", t0 + 1_000, "slack:u_alice")]
                 }
               ]
             )

    assert {:ok, %{"entries" => [%{"entry_id" => norm_fact_id, "disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-norm-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "  mixedcase target  ",
                   "value" => "Exact value",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => norm_dec_id
                 }
               ]
             )

    # Exact same batch_id replay is idempotent (stale_ignored, no duplicate created).
    assert {:ok,
            %{"entries" => [%{"entry_id" => ^norm_fact_id, "disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-norm-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "  mixedcase target  ",
                   "value" => "Exact value",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => norm_dec_id
                 }
               ]
             )

    assert {:ok, [%{entry_id: ^norm_fact_id, kind: "project_fact"}]} =
             TriageProductRuntime.list_active_context("project-1",
               query: "MixedCase Target",
               kinds: ["decision", "project_fact"],
               knowledge_scopes: ["project"]
             )

    # Exactly 20 merged sources succeeds (15 + 5 = 20).
    assert {:ok, %{"entries" => [%{"entry_id" => exact20_dec_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-20-0",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Exact twenty slot",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://e20-seed"],
                   "source_attribution" => [
                     mk_attr.("ref://e20-seed", t0 + 1_000, "slack:u_alice")
                   ]
                 }
               ]
             )

    refs_15_e20 = for i <- 1..15, do: "ref://e20-old-#{i}"

    Repo.query!(
      "UPDATE triage_context_entries SET payload = jsonb_set(payload, '{source_refs}', $2::jsonb) WHERE entry_id = $1",
      [exact20_dec_id, refs_15_e20]
    )

    refs_5_e20 = for i <- 1..5, do: "ref://e20-new-#{i}"

    assert {:ok,
            %{"entries" => [%{"entry_id" => exact20_fact_id, "disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-20-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Exact twenty slot",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => refs_5_e20,
                   "source_attribution" =>
                     Enum.map(refs_5_e20, &mk_attr.(&1, t0 + 2_000, "slack:u_alice")),
                   "supersedes_entry_id" => exact20_dec_id
                 }
               ]
             )

    assert {:ok, [%{entry_id: ^exact20_fact_id, payload: exact20_payload}]} =
             TriageProductRuntime.list_active_context("project-1",
               query: "Exact twenty slot",
               kinds: ["project_fact"],
               knowledge_scopes: ["project"]
             )

    assert length(exact20_payload["source_refs"]) == 20

    # Inherited source containing a credential fails closed with stale_ignored.
    assert {:ok, %{"entries" => [%{"entry_id" => cred_dec_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-cred-0",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Credential ref slot",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://cred-clean"],
                   "source_attribution" => [
                     mk_attr.("ref://cred-clean", t0 + 1_000, "slack:u_alice")
                   ]
                 }
               ]
             )

    Repo.query!(
      "UPDATE triage_context_entries SET payload = jsonb_set(payload, '{source_refs}', $2::jsonb) WHERE entry_id = $1",
      [cred_dec_id, ["Bearer example_token_1234567890abcdef"]]
    )

    assert {:ok,
            %{"entries" => [%{"disposition" => "stale_ignored", "entry_id" => ^cred_dec_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-cred-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Credential ref slot",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => cred_dec_id
                 }
               ]
             )

    assert {:ok, %{"entries" => [%{"entry_id" => occ_cap_dec}, %{"entry_id" => occ_cap_fact}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-occcap-0",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Occ cap slot",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://occcap-d1"],
                   "source_attribution" => [
                     mk_attr.("ref://occcap-d1", t0 + 800, "slack:u_alice")
                   ]
                 },
                 %{
                   "kind" => "project_fact",
                   "subject" => "Occ cap slot",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://occcap-f1"],
                   "source_attribution" => [
                     mk_attr.("ref://occcap-f1", t0 + 800, "slack:u_alice")
                   ]
                 }
               ]
             )

    Repo.query!(
      "UPDATE triage_context_entries SET payload = jsonb_set(payload, '{source_refs}', $2::jsonb) WHERE entry_id = $1",
      [occ_cap_dec, for(i <- 1..11, do: "ref://occcap-d-#{i}")]
    )

    Repo.query!(
      "UPDATE triage_context_entries SET payload = jsonb_set(payload, '{source_refs}', $2::jsonb) WHERE entry_id = $1",
      [occ_cap_fact, for(i <- 1..10, do: "ref://occcap-f-#{i}")]
    )

    assert {:error, :too_many_sources} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-occcap-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Occ cap slot",
                   "value" => "Same val",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => occ_cap_dec
                 }
               ]
             )

    assert {:ok, rows_occcap} =
             TriageProductRuntime.list_active_context("project-1",
               query: "Occ cap slot",
               kinds: ["decision", "project_fact"],
               knowledge_scopes: ["project"]
             )

    rows_occcap =
      rows_occcap |> Enum.filter(&(&1.payload["subject"] == "Occ cap slot"))

    assert Enum.sort(Enum.map(rows_occcap, & &1.entry_id)) ==
             Enum.sort([occ_cap_dec, occ_cap_fact])

    assert Enum.find(rows_occcap, &(&1.entry_id == occ_cap_fact)).payload["source_refs"] ==
             for(i <- 1..10, do: "ref://occcap-f-#{i}")

    # 3e. Merge dual-conflict priority: follow_up postpone without newer source reports
    #     :follow_up_reschedule_requires_newer_source even when targets share a ref with conflicting speakers.
    fu_next_1 = "2026-12-29T10:00:00Z"
    fu_next_2 = "2026-12-30T10:00:00Z"

    assert {:ok, %{"entries" => [%{"entry_id" => fu_m1}, %{"entry_id" => fu_m2}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-mp-1",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Merge prio A",
                   "value" => "Check A",
                   "confidence" => "explicit",
                   "next_check_at" => fu_next_1,
                   "source_refs" => ["ref://shared-fu"],
                   "source_attribution" => [mk_attr.("ref://shared-fu", t0 + 100, "slack:u_one")]
                 },
                 %{
                   "kind" => "follow_up",
                   "subject" => "Merge prio B",
                   "value" => "Check B",
                   "confidence" => "explicit",
                   "next_check_at" => fu_next_1,
                   "source_refs" => ["ref://shared-fu"],
                   "source_attribution" => [mk_attr.("ref://shared-fu", t0 + 100, "slack:u_two")]
                 }
               ]
             )

    assert {:error, :follow_up_reschedule_requires_newer_source} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-mp-2",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Merge prio unified",
                   "value" => "Check unified",
                   "confidence" => "explicit",
                   "next_check_at" => fu_next_2,
                   "source_refs" => [],
                   "source_attribution" => [],
                   "merge_entry_ids" => [fu_m1, fu_m2]
                 }
               ]
             )

    # 4. Reusing the exact same source timestamp (in_ms == act_ms) or appending a newer source both succeed.
    assert {:ok, %{"entries" => [%{"entry_id" => dec2_id}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "d2f-5", [
               %{
                 "kind" => "decision",
                 "subject" => "AFK ID rollout",
                 "value" => "Phase 1 on staging",
                 "confidence" => "explicit",
                 "source_refs" => ["ref://afk-1"],
                 "source_attribution" => [mk_attr.("ref://afk-1", t0 + 1_000, "slack:u_bob")]
               }
             ])

    assert {:ok,
            %{"entries" => [%{"disposition" => "superseded", "superseded_entry_id" => ^dec2_id}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "d2f-6", [
               %{
                 "kind" => "project_fact",
                 "subject" => "AFK ID rollout",
                 "value" => "Phase 1 on staging",
                 "confidence" => "explicit",
                 "source_refs" => ["ref://afk-1"],
                 "source_attribution" => [mk_attr.("ref://afk-1", t0 + 1_000, "slack:u_bob")],
                 "supersedes_entry_id" => dec2_id
               }
             ])

    assert {:ok, %{"entries" => [%{"entry_id" => dec3_id}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "d2f-7", [
               %{
                 "kind" => "decision",
                 "subject" => "Desktop updater",
                 "value" => "R2 staging channel",
                 "confidence" => "explicit",
                 "source_refs" => ["ref://upd-1"],
                 "source_attribution" => [mk_attr.("ref://upd-1", t0 + 2_000, "slack:u_carol")]
               }
             ])

    assert {:ok, %{"entries" => [%{"entry_id" => fact3_id, "disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "d2f-8", [
               %{
                 "kind" => "project_fact",
                 "subject" => "Desktop updater",
                 "value" => "R2 staging channel verified",
                 "confidence" => "explicit",
                 "source_refs" => ["ref://upd-2"],
                 "source_attribution" => [mk_attr.("ref://upd-2", t0 + 5_000, "slack:u_carol")],
                 "supersedes_entry_id" => dec3_id
               }
             ])

    assert {:ok, [%{payload: fact3_payload}]} =
             TriageProductRuntime.list_active_context("project-1",
               query: "Desktop updater",
               kinds: ["project_fact"],
               knowledge_scopes: ["project"]
             )

    assert Enum.sort(fact3_payload["source_refs"]) == ["ref://upd-1", "ref://upd-2"]

    # 5. Negative gates:
    # (a) Non-decision target with empty source_refs rolls back :reclassify_requires_decision_target.
    assert {:error, :reclassify_requires_decision_target} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-neg-1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Desktop updater renamed",
                   "value" => "Updated",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => fact3_id
                 }
               ]
             )

    # (b) project_fact -> decision still requires non-empty strictly newer source.
    assert {:error, :invalid} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-neg-2",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Desktop updater",
                   "value" => "Promote to decision",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => fact3_id
                 }
               ]
             )

    assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-neg-3",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Desktop updater",
                   "value" => "Promote with same ts",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://upd-2"],
                   "source_attribution" => [mk_attr.("ref://upd-2", t0 + 5_000, "slack:u_carol")],
                   "supersedes_entry_id" => fact3_id
                 }
               ]
             )

    # (c) Destination project_fact slot occupied by a newer different value is NOT overwritten.
    assert {:ok, %{"entries" => [%{"entry_id" => newer_fact_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-neg-4",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Occupied slot",
                   "value" => "Newer truth",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://occ-new"],
                   "source_attribution" => [mk_attr.("ref://occ-new", t0 + 20_000, "slack:u_dan")]
                 }
               ]
             )

    assert {:ok, %{"entries" => [%{"entry_id" => older_dec_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-neg-5",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Occupied slot",
                   "value" => "Older decision",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://occ-old"],
                   "source_attribution" => [mk_attr.("ref://occ-old", t0 + 10_000, "slack:u_dan")]
                 }
               ]
             )

    assert {:ok,
            %{"entries" => [%{"disposition" => "stale_ignored", "entry_id" => ^newer_fact_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-neg-6",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Occupied slot",
                   "value" => "Older decision",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => older_dec_id
                 }
               ]
             )

    # (d) Source timestamp conflict, speaker attribution conflict, and >20 sources fail closed (same-subject fixtures).
    assert {:ok, %{"entries" => [%{"entry_id" => conflict_dec_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-neg-6b",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Conflict slot",
                   "value" => "Older decision",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://conf-old"],
                   "source_attribution" => [
                     mk_attr.("ref://conf-old", t0 + 10_000, "slack:u_dan")
                   ]
                 }
               ]
             )

    assert {:error, :source_timestamp_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-neg-7",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Conflict slot",
                   "value" => "Older decision",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://conf-old"],
                   "source_attribution" => [
                     mk_attr.("ref://conf-old", t0 + 99_000, "slack:u_dan")
                   ],
                   "supersedes_entry_id" => conflict_dec_id
                 }
               ]
             )

    assert {:error, :source_attribution_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-neg-8",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Conflict slot",
                   "value" => "Older decision",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://conf-old"],
                   "source_attribution" => [
                     mk_attr.("ref://conf-old", t0 + 10_000, "slack:u_other")
                   ],
                   "supersedes_entry_id" => conflict_dec_id
                 }
               ]
             )

    refs_15 = for i <- 1..15, do: "ref://cap-old-#{i}"

    Repo.query!(
      "UPDATE triage_context_entries SET payload = jsonb_set(payload, '{source_refs}', $2::jsonb) WHERE entry_id = $1",
      [conflict_dec_id, refs_15]
    )

    refs_6 = for i <- 1..6, do: "ref://cap-new-#{i}"

    assert {:error, :too_many_sources} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-neg-8b",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Conflict slot",
                   "value" => "Too many refs",
                   "confidence" => "explicit",
                   "source_refs" => refs_6,
                   "source_attribution" =>
                     Enum.map(refs_6, &mk_attr.(&1, t0 + 30_000, "slack:u_dan")),
                   "supersedes_entry_id" => conflict_dec_id
                 }
               ]
             )

    # (e) Missing/nonexistent target with empty sources returns stale_ignored.
    assert {:ok,
            %{"entries" => [%{"disposition" => "stale_ignored", "entry_id" => "triage-missing"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-neg-9",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Missing target",
                   "value" => "Nope",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => "triage-missing"
                 }
               ]
             )

    # (f) Demoting a decision whose overlapping source_ref lacks actor_id into an existing
    # active project_fact with actor_id preserves the active project_fact's canonical actor_id.
    assert {:ok, %{"entries" => [%{"entry_id" => existing_fact_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-actor-seed-fact",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Shared actor slot",
                   "value" => "Initial fact",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://shared-actor"],
                   "source_attribution" => [
                     mk_attr.("ref://shared-actor", t0 + 10_000, "slack:u_alice")
                   ]
                 }
               ]
             )

    assert {:ok, %{"entries" => [%{"entry_id" => actorless_dec_id}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-actor-seed-dec",
               [
                 %{
                   "kind" => "decision",
                   "subject" => "Shared actor slot",
                   "value" => "Updated value from decision",
                   "confidence" => "explicit",
                   "source_refs" => ["ref://shared-actor", "ref://shared-actor-newer"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "ref://shared-actor",
                       "message_ts" => t0 + 10_000,
                       "ts_verified" => true
                     },
                     mk_attr.("ref://shared-actor-newer", t0 + 20_000, "slack:u_bob")
                   ]
                 }
               ]
             )

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => demoted_fact_id,
                  "disposition" => "superseded",
                  "superseded_entry_ids" => superseded_ids
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "d2f-actor-demote",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Shared actor slot",
                   "value" => "Updated value from decision",
                   "confidence" => "explicit",
                   "source_refs" => [],
                   "source_attribution" => [],
                   "supersedes_entry_id" => actorless_dec_id
                 }
               ]
             )

    assert existing_fact_id in superseded_ids
    assert actorless_dec_id in superseded_ids

    assert %{rows: [[demoted_payload]]} =
             Repo.query!(
               "SELECT payload FROM triage_context_entries WHERE entry_id = $1 AND state = 'active'",
               [demoted_fact_id]
             )

    shared_attr =
      Enum.find(
        demoted_payload["source_attribution"],
        &(&1["source_ref"] == "ref://shared-actor")
      )

    assert shared_attr["actor_id"] == "slack:u_alice"
  end

  test "list_active_context keyset after_cursor paginates recent (with microsecond ties) and due_before deterministically and rejects invalid combinations" do
    t_newest = ~U[2026-12-20 12:00:00.654321Z]
    t_tie = ~U[2026-12-20 11:00:00.123456Z]
    t_oldest = ~U[2026-12-20 10:00:00.000001Z]

    insert_active_context!("dec-1", "S1", "V1", kind: "decision", updated_at: t_newest)
    insert_active_context!("dec-c", "Sc", "Vc", kind: "decision", updated_at: t_tie)
    insert_active_context!("dec-b", "Sb", "Vb", kind: "decision", updated_at: t_tie)
    insert_active_context!("dec-a", "Sa", "Va", kind: "decision", updated_at: t_tie)
    insert_active_context!("dec-0", "S0", "V0", kind: "decision", updated_at: t_oldest)

    expected_recent = ["dec-1", "dec-c", "dec-b", "dec-a", "dec-0"]

    {recent_ids, pages} =
      Stream.unfold(:start, fn
        :done ->
          nil

        cursor ->
          opts =
            [limit: 2, kinds: ["decision"], knowledge_scopes: ["project"]] ++
              if(cursor == :start, do: [], else: [after_cursor: cursor])

          {:ok, rows} = TriageProductRuntime.list_active_context("project-1", opts)

          case rows do
            [] ->
              nil

            _ ->
              last = List.last(rows)
              assert %DateTime{} = last.updated_at_dt

              next =
                if length(rows) < 2,
                  do: :done,
                  else: {:recent, last.updated_at_dt, last.entry_id}

              {Enum.map(rows, & &1.entry_id), next}
          end
      end)
      |> Enum.reduce({[], 0}, fn ids, {acc, count} -> {acc ++ ids, count + 1} end)

    assert pages == 3
    assert recent_ids == expected_recent

    # Verify due_before mode with identical next_check_at ties broken by entry_id ASC
    due_t1 = ~U[2026-12-20 08:00:00.000000Z]
    due_t2 = ~U[2026-12-20 09:00:00.000000Z]
    due_cut = ~U[2026-12-20 09:30:00.000000Z]
    due_future = ~U[2026-12-20 10:30:00.000000Z]

    insert_active_context!("fu-a", "FA", "VA", kind: "follow_up", next_check_at: due_t1)
    insert_active_context!("fu-b", "FB", "VB", kind: "follow_up", next_check_at: due_t1)
    insert_active_context!("fu-c", "FC", "VC", kind: "follow_up", next_check_at: due_t2)
    insert_active_context!("fu-d", "FD", "VD", kind: "follow_up", next_check_at: due_t2)
    insert_active_context!("fu-future", "FF", "VF", kind: "follow_up", next_check_at: due_future)

    due_ids =
      Stream.unfold(:start, fn
        :done ->
          nil

        cursor ->
          opts =
            [limit: 1, kinds: ["follow_up"], knowledge_scopes: ["project"], due_before: due_cut] ++
              if(cursor == :start, do: [], else: [after_cursor: cursor])

          {:ok, rows} = TriageProductRuntime.list_active_context("project-1", opts)

          case rows do
            [] ->
              nil

            _ ->
              last = List.last(rows)
              next = {:due, last.next_check_at, last.entry_id}
              {Enum.map(rows, & &1.entry_id), next}
          end
      end)
      |> Enum.concat()

    assert due_ids == ["fu-a", "fu-b", "fu-c", "fu-d"]

    # Invalid after_cursor combinations return {:error, :invalid}
    valid_recent = {:recent, t_tie, "dec-b"}
    valid_due = {:due, due_t1, "fu-a"}

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               query: "S1",
               after_cursor: valid_recent
             )

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               entry_ids: ["dec-1"],
               after_cursor: valid_recent
             )

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               due_before: due_cut,
               after_cursor: valid_recent
             )

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               after_cursor: valid_due
             )

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               due_before: due_cut,
               due_after: due_t1,
               after_cursor: valid_due
             )

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               after_cursor: {:recent, t_tie, "   "}
             )

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               after_cursor: {:recent, t_tie, "bad\0id"}
             )

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               due_before: due_cut,
               after_cursor: {:due, due_t1, "bad\0id"}
             )

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               after_cursor: {:recent, t_tie, <<0xFF, 0xFE>>}
             )

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               due_before: due_cut,
               after_cursor: {:due, due_t1, <<0xFF, 0xFE>>}
             )

    assert {:error, :invalid} =
             TriageProductRuntime.list_active_context("project-1",
               after_cursor: :bogus
             )
  end

  test "follow_up supersede isolates cross-kind transitions" do
    base_ms = 1_760_000_000_000
    next_1 = "2027-01-02T01:00:00Z"
    next_2 = "2027-01-02T02:00:00Z"

    fu_src = "https://acme.slack.com/archives/C01ENG001/p1760000000000000"
    dec_src = "https://ci.example.test/runs/dec-1"
    fu2_src = "https://ci.example.test/runs/fu-2"
    pf_src = "https://ci.example.test/runs/pf-1"
    fu3_src = "https://ci.example.test/runs/fu-3"

    {:ok, %{"entries" => [%{"entry_id" => fu_iso_id, "disposition" => "created"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "iso-1", [
        %{
          "kind" => "follow_up",
          "subject" => "Isolation topic",
          "value" => "Wait on review",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "source_refs" => [fu_src],
          "source_attribution" => [make_verified_attr(fu_src, base_ms, "router:a")]
        }
      ])

    {:ok, %{"entries" => [%{"entry_id" => dec_iso_id, "disposition" => "superseded"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "iso-2", [
        %{
          "kind" => "decision",
          "subject" => "Isolation topic",
          "value" => "Decided to ship",
          "confidence" => "explicit",
          "supersedes_entry_id" => fu_iso_id,
          "source_refs" => [dec_src],
          "source_attribution" => [make_verified_attr(dec_src, base_ms + 1_000, "router:a")]
        }
      ])

    assert {:ok, [%{entry_id: ^dec_iso_id, payload: dec_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: dec_iso_id)

    assert dec_payload["source_refs"] == [dec_src]

    {:ok, %{"entries" => [%{"entry_id" => fu2_iso_id, "disposition" => "superseded"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "iso-3", [
        %{
          "kind" => "follow_up",
          "subject" => "Isolation topic",
          "value" => "Post-ship verify",
          "confidence" => "explicit",
          "next_check_at" => next_2,
          "supersedes_entry_id" => dec_iso_id,
          "source_refs" => [fu2_src],
          "source_attribution" => [make_verified_attr(fu2_src, base_ms + 2_000, "router:a")]
        }
      ])

    assert {:ok, [%{entry_id: ^fu2_iso_id, payload: fu2_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: fu2_iso_id)

    assert fu2_payload["source_refs"] == [fu2_src]

    {:ok, %{"entries" => [%{"entry_id" => pf_iso_id, "disposition" => "created"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "iso-4", [
        %{
          "kind" => "project_fact",
          "subject" => "Fact to follow_up",
          "value" => "Known fact",
          "confidence" => "explicit",
          "source_refs" => [pf_src],
          "source_attribution" => [make_verified_attr(pf_src, base_ms, "router:a")]
        }
      ])

    {:ok, %{"entries" => [%{"entry_id" => fu3_iso_id, "disposition" => "superseded"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "iso-5", [
        %{
          "kind" => "follow_up",
          "subject" => "Fact to follow_up",
          "value" => "Track fact",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "supersedes_entry_id" => pf_iso_id,
          "source_refs" => [fu3_src],
          "source_attribution" => [make_verified_attr(fu3_src, base_ms + 3_000, "router:a")]
        }
      ])

    assert {:ok, [%{entry_id: ^fu3_iso_id, payload: fu3_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: fu3_iso_id)

    assert fu3_payload["source_refs"] == [fu3_src]
  end

  test "follow_up supersede filters legacy unverified and credential refs, enforces watermark, and rejects overlapping provenance conflicts" do
    base_ms = 1_760_000_000_000
    next_2 = "2027-01-02T02:00:00Z"
    next_3 = "2027-01-02T03:00:00Z"

    verified_legacy_ref = "slack://imc1/C01ENG001/1760000001.000000"
    unverified_legacy_ref = "feishu://imc1/oc_1/om_unverified_legacy"
    cred_legacy_ref = "https://example.test/doc?X-Amz-Signature=secret123"

    legacy_payload = %{
      "subject" => "Legacy follow_up",
      "value" => "Old state",
      "confidence" => "explicit",
      "knowledge_scope" => "project",
      "follow_up_basis" => "agent_owned",
      "source_refs" => [verified_legacy_ref, unverified_legacy_ref, cred_legacy_ref],
      "source_attribution" => [
        make_verified_attr(verified_legacy_ref, base_ms + 1_000, "U_ALICE"),
        make_verified_attr(cred_legacy_ref, base_ms + 1_500, "router:a")
      ]
    }

    Repo.query!(
      """
      INSERT INTO triage_context_entries
        (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
         state, payload, next_check_at, inserted_at, updated_at)
      VALUES ($1, 'project-1', 'agent-1', 'follow_up', $2, $3, $4, 'active', $5, $6,
              '2027-01-01T18:00:00Z'::timestamptz, '2027-01-01T18:00:00Z'::timestamptz)
      """,
      [
        "legacy-fu-mixed",
        Crypto.hex("legacy-fu-mixed-sub"),
        Crypto.hex("legacy-fu-mixed-val"),
        Crypto.hex("legacy-fu-mixed-ev"),
        legacy_payload,
        ~U[2027-01-02 01:00:00Z]
      ]
    )

    new_ci_ref = "https://ci.example.test/runs/after-legacy"

    {:ok, %{"entries" => [%{"entry_id" => clean_fu_id, "disposition" => "superseded"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "leg-1", [
        %{
          "kind" => "follow_up",
          "subject" => "Legacy follow_up",
          "value" => "Clean state",
          "confidence" => "explicit",
          "next_check_at" => next_2,
          "supersedes_entry_id" => "legacy-fu-mixed",
          "source_refs" => [new_ci_ref],
          "source_attribution" => [make_verified_attr(new_ci_ref, base_ms + 5_000, "router:a")]
        }
      ])

    assert {:ok, [%{entry_id: ^clean_fu_id, payload: clean_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: clean_fu_id)

    assert Enum.sort(clean_payload["source_refs"]) ==
             Enum.sort([verified_legacy_ref, new_ci_ref])

    refute unverified_legacy_ref in clean_payload["source_refs"]
    refute cred_legacy_ref in clean_payload["source_refs"]

    # Watermark on clean_fu_id is complete and valid (rejects same-ms supersede as stale_ignored)
    assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "leg-stale",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Legacy follow_up",
                   "value" => "Stale overwrite",
                   "confidence" => "explicit",
                   "next_check_at" => next_3,
                   "supersedes_entry_id" => clean_fu_id,
                   "source_refs" => ["https://ci.example.test/runs/stale-leg"],
                   "source_attribution" => [
                     make_verified_attr(
                       "https://ci.example.test/runs/stale-leg",
                       base_ms + 5_000,
                       "router:a"
                     )
                   ]
                 }
               ]
             )

    # Overlapping provenance conflicts on follow_up supersede fail closed
    assert {:error, :source_timestamp_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "leg-ts-conflict",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Legacy follow_up",
                   "value" => "Conflict ts",
                   "confidence" => "explicit",
                   "next_check_at" => next_3,
                   "supersedes_entry_id" => clean_fu_id,
                   "source_refs" => [
                     verified_legacy_ref,
                     "https://ci.example.test/runs/conflict-1"
                   ],
                   "source_attribution" => [
                     make_verified_attr(verified_legacy_ref, base_ms + 9_999, "U_ALICE"),
                     make_verified_attr(
                       "https://ci.example.test/runs/conflict-1",
                       base_ms + 10_000,
                       "router:a"
                     )
                   ]
                 }
               ]
             )

    assert {:error, :source_attribution_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "leg-actor-conflict",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Legacy follow_up",
                   "value" => "Conflict actor",
                   "confidence" => "explicit",
                   "next_check_at" => next_3,
                   "supersedes_entry_id" => clean_fu_id,
                   "source_refs" => [
                     verified_legacy_ref,
                     "https://ci.example.test/runs/conflict-2"
                   ],
                   "source_attribution" => [
                     make_verified_attr(verified_legacy_ref, base_ms + 1_000, "U_BOB"),
                     make_verified_attr(
                       "https://ci.example.test/runs/conflict-2",
                       base_ms + 10_000,
                       "router:a"
                     )
                   ]
                 }
               ]
             )
  end

  test "follow_up cross-subject occupied same_val merge carries anchors, replays idempotently, and resolved recreate stays clean" do
    base_ms = 1_760_000_000_000
    next_1 = "2027-01-02T01:00:00Z"
    next_2 = "2027-01-02T02:00:00Z"
    next_3 = "2027-01-02T03:00:00Z"

    target_anchor = "feishu://imc1/oc_1/om_orig"
    active_anchor = "internal:cnv1_9/msg1_delivery"
    merge_ci = "https://ci.example.test/runs/same-val-merge"

    {:ok, %{"entries" => [%{"entry_id" => occ_target_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "occ-1", [
        %{
          "kind" => "follow_up",
          "subject" => "Occupied old subject",
          "value" => "Old pending",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "source_refs" => [target_anchor],
          "source_attribution" => [make_verified_attr(target_anchor, base_ms, "router:a")]
        }
      ])

    {:ok, %{"entries" => [%{"entry_id" => occ_active_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "occ-2", [
        %{
          "kind" => "follow_up",
          "subject" => "Occupied dest subject",
          "value" => "Shared follow-up state",
          "confidence" => "explicit",
          "next_check_at" => next_2,
          "source_refs" => [active_anchor],
          "source_attribution" => [make_verified_attr(active_anchor, base_ms + 2_000, "router:a")]
        }
      ])

    {:ok,
     %{
       "entries" => [
         %{
           "entry_id" => ^occ_active_id,
           "disposition" => "reinforced",
           "superseded_entry_id" => ^occ_target_id
         }
       ]
     }} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "occ-3", [
        %{
          "kind" => "follow_up",
          "subject" => "Occupied dest subject",
          "value" => "Shared follow-up state",
          "confidence" => "explicit",
          "next_check_at" => next_2,
          "supersedes_entry_id" => occ_target_id,
          "source_refs" => [merge_ci],
          "source_attribution" => [make_verified_attr(merge_ci, base_ms + 4_000, "router:a")]
        }
      ])

    assert {:ok, [%{entry_id: ^occ_active_id, payload: occ_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: occ_active_id)

    assert Enum.sort(occ_payload["source_refs"]) ==
             Enum.sort([target_anchor, active_anchor, merge_ci])

    assert length(occ_payload["source_attribution"]) == 3

    # Replay across a new batch_id stays idempotent duplicate
    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^occ_active_id, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "occ-replay",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Occupied dest subject",
                   "value" => "Shared follow-up state",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => occ_target_id,
                   "source_refs" => [merge_ci],
                   "source_attribution" => [
                     make_verified_attr(merge_ci, base_ms + 4_000, "router:a")
                   ]
                 }
               ]
             )

    # Resolved follow_up followed by fresh create does NOT inherit old source_refs
    assert {:ok, %{"disposition" => "resolved"}} =
             TriageProductRuntime.resolve_project_context("project-1", "agent-1", occ_active_id)

    recreated_ref = "https://ci.example.test/runs/fresh-after-resolve"

    {:ok, %{"entries" => [%{"entry_id" => recreated_id, "disposition" => "created"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "occ-recreate", [
        %{
          "kind" => "follow_up",
          "subject" => "Occupied dest subject",
          "value" => "Brand new cycle",
          "confidence" => "explicit",
          "next_check_at" => next_3,
          "source_refs" => [recreated_ref],
          "source_attribution" => [
            make_verified_attr(recreated_ref, base_ms + 10_000, "router:a")
          ]
        }
      ])

    assert {:ok, [%{entry_id: ^recreated_id, payload: recreated_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: recreated_id)

    assert recreated_payload["source_refs"] == [recreated_ref]
  end

  test "follow_up cross-subject same_val merge into occupied slot with legacy unverified refs restores complete watermark for implicit supersede" do
    base_ms = 1_760_000_000_000
    next_1 = "2027-01-02T01:00:00Z"
    next_2 = "2027-01-02T02:00:00Z"
    next_3 = "2027-01-02T03:00:00Z"

    target_anchor = "feishu://imc1/oc_1/om_legacy_occ_src"
    active_verified = "slack://imc1/C01ENG005/1760000002.000000"
    active_unverified = "feishu://imc1/oc_5/om_unverified_legacy_slot"
    merge_ci = "https://ci.example.test/runs/legacy-occ-merge"
    after_ci = "https://ci.example.test/runs/legacy-occ-after"

    {:ok, %{"entries" => [%{"entry_id" => target_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "locc-1", [
        %{
          "kind" => "follow_up",
          "subject" => "Legacy occupied source",
          "value" => "Old pending",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "source_refs" => [target_anchor],
          "source_attribution" => [make_verified_attr(target_anchor, base_ms + 1_000, "router:a")]
        }
      ])

    {:ok, %{"entries" => [%{"entry_id" => dest_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "locc-2", [
        %{
          "kind" => "follow_up",
          "subject" => "Legacy occupied dest",
          "value" => "Shared tracking state",
          "confidence" => "explicit",
          "next_check_at" => next_2,
          "source_refs" => [active_verified],
          "source_attribution" => [
            make_verified_attr(active_verified, base_ms + 2_000, "U_ALICE")
          ]
        }
      ])

    # Inject a legacy unverified ref without attribution into the active destination slot
    %{rows: [[dest_payload]]} =
      Repo.query!("SELECT payload FROM triage_context_entries WHERE entry_id = $1", [dest_id])

    corrupted_payload =
      Map.put(dest_payload, "source_refs", [active_verified, active_unverified])

    Repo.query!(
      "UPDATE triage_context_entries SET payload = $2, updated_at = '2027-01-01T18:00:00Z'::timestamptz WHERE entry_id = $1",
      [dest_id, corrupted_payload]
    )

    # Confirm implicit supersede is blocked while the unverified ref keeps watermark incomplete
    assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "locc-blocked",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Legacy occupied dest",
                   "value" => "Blocked before repair",
                   "confidence" => "explicit",
                   "next_check_at" => next_3,
                   "source_refs" => ["https://ci.example.test/runs/blocked"],
                   "source_attribution" => [
                     make_verified_attr(
                       "https://ci.example.test/runs/blocked",
                       base_ms + 3_000,
                       "router:a"
                     )
                   ]
                 }
               ]
             )

    # Cross-subject same_val merge strips the legacy unverified ref and restores 1:1 alignment
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^dest_id,
                  "disposition" => "reinforced",
                  "superseded_entry_id" => ^target_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "locc-merge",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Legacy occupied dest",
                   "value" => "Shared tracking state",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => target_id,
                   "source_refs" => [merge_ci],
                   "source_attribution" => [
                     make_verified_attr(merge_ci, base_ms + 5_000, "router:a")
                   ]
                 }
               ]
             )

    assert {:ok, [%{entry_id: ^dest_id, payload: repaired_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: dest_id)

    assert Enum.sort(repaired_payload["source_refs"]) ==
             Enum.sort([target_anchor, active_verified, merge_ci])

    refute active_unverified in repaired_payload["source_refs"]
    assert length(repaired_payload["source_attribution"]) == 3

    assert Enum.sort(Enum.map(repaired_payload["source_attribution"], & &1["source_ref"])) ==
             Enum.sort(repaired_payload["source_refs"])

    # Subsequent implicit same-subject supersede (without supersedes_entry_id) now succeeds
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => next_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^dest_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "locc-after",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Legacy occupied dest",
                   "value" => "Advanced after repair",
                   "confidence" => "explicit",
                   "next_check_at" => next_3,
                   "source_refs" => [after_ci],
                   "source_attribution" => [
                     make_verified_attr(after_ci, base_ms + 8_000, "router:a")
                   ]
                 }
               ]
             )

    assert {:ok, [%{entry_id: ^next_id, payload: next_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: next_id)

    assert Enum.sort(next_payload["source_refs"]) ==
             Enum.sort([target_anchor, active_verified, merge_ci, after_ci])
  end

  test "follow_up implicit supersede preserves anchors and blocks conflicting reinforce or exact-hit replays from bumping watermark" do
    base_ms = 1_760_000_000_000
    next_1 = "2027-01-02T01:00:00Z"
    next_2 = "2027-01-02T02:00:00Z"
    next_3 = "2027-01-02T03:00:00Z"

    ref_a = "https://acme.slack.com/archives/C01ENG002/p1760000010000000"
    ref_b = "https://ci.example.test/runs/imp-b"
    ref_c = "https://ci.example.test/runs/imp-c"
    ts_10 = base_ms + 10_000
    ts_20 = base_ms + 20_000
    ts_30 = base_ms + 30_000
    ts_40 = base_ms + 40_000

    # A@10 creates follow_up
    {:ok, %{"entries" => [%{"entry_id" => e0_id, "disposition" => "created"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "imp-0", [
        %{
          "kind" => "follow_up",
          "subject" => "Implicit follow_up",
          "value" => "Wait round 1",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "source_refs" => [ref_a],
          "source_attribution" => [make_verified_attr(ref_a, ts_10, "U_ALICE")]
        }
      ])

    # B@20 implicitly supersedes to [A@10, B@20] with watermark 20
    imp_t1_cand = %{
      "kind" => "follow_up",
      "subject" => "Implicit follow_up",
      "value" => "Wait round 2",
      "confidence" => "explicit",
      "next_check_at" => next_2,
      "source_refs" => [ref_b],
      "source_attribution" => [make_verified_attr(ref_b, ts_20, "U_ALICE")]
    }

    {:ok,
     %{
       "entries" => [
         %{
           "entry_id" => e1_id,
           "disposition" => "superseded",
           "superseded_entry_id" => ^e0_id
         }
       ]
     }} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "imp-1", [
        imp_t1_cand
      ])

    assert {:ok, [%{entry_id: ^e1_id, payload: e1_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: e1_id)

    assert Enum.sort(e1_payload["source_refs"]) == Enum.sort([ref_a, ref_b])
    assert e1_payload["evidence_at_ms"] == ts_20

    # Consistent replay of B@20 stays noop duplicate
    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^e1_id, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "imp-1-dup",
               [imp_t1_cand]
             )

    # Same-value reinforce with conflicting timestamp B@40 rolls back and never bumps watermark
    assert {:error, :source_timestamp_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "imp-1-ts-conflict",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Implicit follow_up",
                   "value" => "Wait round 2",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "source_refs" => [ref_b],
                   "source_attribution" => [make_verified_attr(ref_b, ts_40, "U_ALICE")]
                 }
               ]
             )

    # Same-value reinforce with conflicting direct speaker also rolls back
    assert {:error, :source_attribution_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "imp-1-actor-conflict",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Implicit follow_up",
                   "value" => "Wait round 2",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "source_refs" => [ref_b],
                   "source_attribution" => [make_verified_attr(ref_b, ts_20, "U_BOB")]
                 }
               ]
             )

    # Exact-hit [A@10, B@40] and [A@10, B@20 (U_BOB)] also roll back
    assert {:error, :source_timestamp_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "imp-1-exact-ts-conflict",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Implicit follow_up",
                   "value" => "Wait round 2",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "source_refs" => [ref_a, ref_b],
                   "source_attribution" => [
                     make_verified_attr(ref_a, ts_10, "U_ALICE"),
                     make_verified_attr(ref_b, ts_40, "U_ALICE")
                   ]
                 }
               ]
             )

    assert {:error, :source_attribution_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "imp-1-exact-actor-conflict",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Implicit follow_up",
                   "value" => "Wait round 2",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "source_refs" => [ref_a, ref_b],
                   "source_attribution" => [
                     make_verified_attr(ref_a, ts_10, "U_ALICE"),
                     make_verified_attr(ref_b, ts_20, "U_BOB")
                   ]
                 }
               ]
             )

    # Persisted watermark is still ts_20, so legitimate C@30 implicit supersede succeeds
    assert {:ok, [%{entry_id: ^e1_id, payload: persisted_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: e1_id)

    assert persisted_payload["evidence_at_ms"] == ts_20

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => e2_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^e1_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "imp-2", [
               %{
                 "kind" => "follow_up",
                 "subject" => "Implicit follow_up",
                 "value" => "Wait round 3",
                 "confidence" => "explicit",
                 "next_check_at" => next_3,
                 "source_refs" => [ref_c],
                 "source_attribution" => [make_verified_attr(ref_c, ts_30, "U_ALICE")]
               }
             ])

    assert {:ok, [%{entry_id: ^e2_id, payload: e2_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: e2_id)

    assert Enum.sort(e2_payload["source_refs"]) == Enum.sort([ref_a, ref_b, ref_c])
    assert e2_payload["evidence_at_ms"] == ts_30
  end

  test "follow_up cross-batch supersede replay rejects inherited old refs and unverified timestamps while allowing exact replay" do
    base_ms = 1_760_000_000_000
    next_1 = "2027-01-02T01:00:00Z"
    next_2 = "2027-01-02T02:00:00Z"

    ref_a = "https://acme.slack.com/archives/C01ENG003/p1760000010000000"
    ref_b = "https://ci.example.test/runs/replay-b"
    ts_10 = base_ms + 10_000
    ts_20 = base_ms + 20_000
    ts_40 = base_ms + 40_000

    {:ok, %{"entries" => [%{"entry_id" => e0_id, "disposition" => "created"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "rep-0", [
        %{
          "kind" => "follow_up",
          "subject" => "Replay gate topic",
          "value" => "Round 1",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "source_refs" => [ref_a],
          "source_attribution" => [make_verified_attr(ref_a, ts_10, "U_ALICE")]
        }
      ])

    {:ok,
     %{
       "entries" => [
         %{
           "entry_id" => e1_id,
           "state" => "active",
           "disposition" => "superseded",
           "superseded_entry_id" => ^e0_id
         }
       ]
     }} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "rep-1", [
        %{
          "kind" => "follow_up",
          "subject" => "Replay gate topic",
          "value" => "Round 2",
          "confidence" => "explicit",
          "next_check_at" => next_2,
          "supersedes_entry_id" => e0_id,
          "source_refs" => [ref_b],
          "source_attribution" => [make_verified_attr(ref_b, ts_20, "U_ALICE")]
        }
      ])

    # Stale subset with only inherited old ref [A@10] must return stale_ignored, never duplicate
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^e1_id,
                  "state" => "ignored",
                  "disposition" => "stale_ignored"
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "rep-stale-old-ref",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Replay gate topic",
                   "value" => "Round 2",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => e0_id,
                   "source_refs" => [ref_a],
                   "source_attribution" => [make_verified_attr(ref_a, ts_10, "U_ALICE")]
                 }
               ]
             )

    # Unverified timestamp on [B] must also return stale_ignored
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^e1_id,
                  "state" => "ignored",
                  "disposition" => "stale_ignored"
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "rep-unverified",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Replay gate topic",
                   "value" => "Round 2",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => e0_id,
                   "source_refs" => [ref_b]
                 }
               ]
             )

    # Full merged ref set [A, B] matching e1_id's stored evidence_key without verified timestamps
    # must also go through replay gating and return stale_ignored (never exact-hit duplicate)
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^e1_id,
                  "state" => "ignored",
                  "disposition" => "stale_ignored"
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "rep-full-exact-unverified",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Replay gate topic",
                   "value" => "Round 2",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => e0_id,
                   "source_refs" => [ref_a, ref_b]
                 }
               ]
             )

    # Exact replay [B@20] stays idempotent duplicate
    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^e1_id, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "rep-exact",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Replay gate topic",
                   "value" => "Round 2",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => e0_id,
                   "source_refs" => [ref_b],
                   "source_attribution" => [make_verified_attr(ref_b, ts_20, "U_ALICE")]
                 }
               ]
             )

    # Replay with conflicting timestamp [B@40] rolls back :source_timestamp_conflict
    assert {:error, :source_timestamp_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "rep-conflict",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Replay gate topic",
                   "value" => "Round 2",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => e0_id,
                   "source_refs" => [ref_b],
                   "source_attribution" => [make_verified_attr(ref_b, ts_40, "U_ALICE")]
                 }
               ]
             )
  end

  test "follow_up dual supersede into occupied follow_up slot does not leak decision refs while preserving active follow_up refs" do
    base_ms = 1_760_000_000_000
    next_1 = "2027-01-02T01:00:00Z"
    next_2 = "2027-01-02T02:00:00Z"

    dec_dual_ref = "https://ci.example.test/runs/dec-dual-no-leak"
    fu_dual_active_ref = "telegram://con_tg/-1001/99"
    dual_new_ref = "https://ci.example.test/runs/dual-new"

    {:ok, %{"entries" => [%{"entry_id" => dec_dual_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "dual-1", [
        %{
          "kind" => "decision",
          "subject" => "Old decision dual",
          "value" => "Old rule",
          "confidence" => "explicit",
          "source_refs" => [dec_dual_ref],
          "source_attribution" => [
            make_verified_attr(dec_dual_ref, base_ms + 200_000, "router:a")
          ]
        }
      ])

    {:ok, %{"entries" => [%{"entry_id" => fu_dual_active_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "dual-2", [
        %{
          "kind" => "follow_up",
          "subject" => "Dual dest follow_up",
          "value" => "Tracking v1",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "source_refs" => [fu_dual_active_ref],
          "source_attribution" => [
            make_verified_attr(fu_dual_active_ref, base_ms + 201_000, "router:a")
          ]
        }
      ])

    {:ok,
     %{
       "entries" => [
         %{
           "entry_id" => dual_res_id,
           "disposition" => "superseded",
           "superseded_entry_ids" => [^dec_dual_id, ^fu_dual_active_id]
         }
       ]
     }} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "dual-3", [
        %{
          "kind" => "follow_up",
          "subject" => "Dual dest follow_up",
          "value" => "Tracking v2",
          "confidence" => "explicit",
          "next_check_at" => next_2,
          "supersedes_entry_id" => dec_dual_id,
          "source_refs" => [dual_new_ref],
          "source_attribution" => [
            make_verified_attr(dual_new_ref, base_ms + 205_000, "router:a")
          ]
        }
      ])

    assert {:ok, [%{entry_id: ^dual_res_id, payload: dual_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: dual_res_id)

    assert Enum.sort(dual_payload["source_refs"]) ==
             Enum.sort([fu_dual_active_ref, dual_new_ref])

    refute dec_dual_ref in dual_payload["source_refs"]
  end

  test "follow_up supersede 3-tier priority eviction keeps Tier 0 and Tier 1 anchors plus newest Tier 2 refs up to 20" do
    base_ms = 1_760_000_000_000
    next_1 = "2027-01-02T01:00:00Z"
    next_2 = "2027-01-02T02:00:00Z"
    next_3 = "2027-01-02T03:00:00Z"

    tier0_refs = [
      {"slack://imc1/C1/1760000300.000000", base_ms + 300_000},
      {"feishu://imc1/oc_1/om_t0", base_ms + 301_000},
      {"lark://imc1/oc_1/om_t0", base_ms + 302_000},
      {"telegram://con_tg/-1001/303", base_ms + 303_000},
      {"qq://imc1/g1/m304", base_ms + 304_000},
      {"weixin://imc1/g1/m305", base_ms + 305_000},
      {"https://acme.slack.com/archives/C01ENG009/p1760000306000000", base_ms + 306_000}
    ]

    tier1_refs = [
      {"internal:cnv1_t1/msg1_a", base_ms + 307_000},
      {"internal:cnv1_t1/msg1_b", base_ms + 308_000}
    ]

    query_only_archives_ref = "https://ci.example.test/runs/0?redirect=/archives/C01/p1"

    {:ok, %{"entries" => [%{"entry_id" => tier_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "tier-0", [
        %{
          "kind" => "follow_up",
          "subject" => "Tier eviction test",
          "value" => "Seed anchors",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "source_refs" =>
            Enum.map(tier0_refs ++ tier1_refs, &elem(&1, 0)) ++ [query_only_archives_ref],
          "source_attribution" =>
            Enum.map(tier0_refs ++ tier1_refs, fn {r, ts} ->
              make_verified_attr(r, ts, "router:a")
            end) ++
              [make_verified_attr(query_only_archives_ref, base_ms + 309_000, "router:a")]
        }
      ])

    # Add 12 CI refs across 2 rounds (total 22 > 20): 7 Tier 0 + 2 Tier 1 + 11 newest Tier 2 kept;
    # query_only_archives_ref (oldest Tier 2) and ci-tier-1 (2nd oldest Tier 2) must be evicted.
    round1_cis =
      for i <- 1..6,
          do: {"https://ci.example.test/runs/tier-#{i}", base_ms + 310_000 + i * 1_000}

    round2_cis =
      for i <- 7..12,
          do: {"https://ci.example.test/runs/tier-#{i}", base_ms + 320_000 + i * 1_000}

    {:ok, %{"entries" => [%{"entry_id" => tier_id_1, "disposition" => "superseded"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "tier-1", [
        %{
          "kind" => "follow_up",
          "subject" => "Tier eviction test",
          "value" => "Round 1",
          "confidence" => "explicit",
          "next_check_at" => next_2,
          "supersedes_entry_id" => tier_id,
          "source_refs" => Enum.map(round1_cis, &elem(&1, 0)),
          "source_attribution" =>
            Enum.map(round1_cis, fn {r, ts} -> make_verified_attr(r, ts, "router:a") end)
        }
      ])

    {:ok, %{"entries" => [%{"entry_id" => tier_id_2, "disposition" => "superseded"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "tier-2", [
        %{
          "kind" => "follow_up",
          "subject" => "Tier eviction test",
          "value" => "Round 2",
          "confidence" => "explicit",
          "next_check_at" => next_3,
          "supersedes_entry_id" => tier_id_1,
          "source_refs" => Enum.map(round2_cis, &elem(&1, 0)),
          "source_attribution" =>
            Enum.map(round2_cis, fn {r, ts} -> make_verified_attr(r, ts, "router:a") end)
        }
      ])

    assert {:ok, [%{entry_id: ^tier_id_2, payload: tier_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: tier_id_2)

    assert length(tier_payload["source_refs"]) == 20
    assert length(tier_payload["source_attribution"]) == 20

    for {ref, _} <- tier0_refs ++ tier1_refs do
      assert ref in tier_payload["source_refs"]
    end

    refute query_only_archives_ref in tier_payload["source_refs"]
    refute "https://ci.example.test/runs/tier-1" in tier_payload["source_refs"]

    for i <- 2..12 do
      assert "https://ci.example.test/runs/tier-#{i}" in tier_payload["source_refs"]
    end
  end

  test "follow_up multi-merge into same occupied slot tracks per-superseded-row evidence_key and gates retired-target exact hits" do
    base_ms = 1_760_000_000_000
    next_1 = "2027-01-02T01:00:00Z"
    next_2 = "2027-01-02T02:00:00Z"

    anchor_a = "feishu://imc1/oc_1/om_multi_a"
    anchor_b = "feishu://imc1/oc_1/om_multi_b"
    anchor_d = "slack://imc1/C01ENG010/1760000012.000000"
    ref_x = "https://ci.example.test/runs/multi-x"
    ref_y = "https://ci.example.test/runs/multi-y"

    ts_10 = base_ms + 10_000
    ts_12 = base_ms + 12_000
    ts_15 = base_ms + 15_000
    ts_20 = base_ms + 20_000
    ts_30 = base_ms + 30_000

    {:ok, %{"entries" => [%{"entry_id" => id_a}, %{"entry_id" => id_b}, %{"entry_id" => id_d}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "multi-seed", [
        %{
          "kind" => "follow_up",
          "subject" => "Multi merge source A",
          "value" => "Old pending A",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "source_refs" => [anchor_a],
          "source_attribution" => [make_verified_attr(anchor_a, ts_10, "router:a")]
        },
        %{
          "kind" => "follow_up",
          "subject" => "Multi merge source B",
          "value" => "Old pending B",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "source_refs" => [anchor_b],
          "source_attribution" => [make_verified_attr(anchor_b, ts_15, "router:a")]
        },
        %{
          "kind" => "follow_up",
          "subject" => "Multi merge dest D",
          "value" => "Shared dest follow-up",
          "confidence" => "explicit",
          "next_check_at" => next_2,
          "source_refs" => [anchor_d],
          "source_attribution" => [make_verified_attr(anchor_d, ts_12, "U_ALICE")]
        }
      ])

    # Merge 1: A + X@20 -> D
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^id_d,
                  "state" => "active",
                  "disposition" => "reinforced",
                  "superseded_entry_id" => ^id_a
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "multi-merge-a",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Multi merge dest D",
                   "value" => "Shared dest follow-up",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => id_a,
                   "source_refs" => [ref_x],
                   "source_attribution" => [make_verified_attr(ref_x, ts_20, "router:a")]
                 }
               ]
             )

    # Merge 2: B + Y@30 -> D
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^id_d,
                  "state" => "active",
                  "disposition" => "reinforced",
                  "superseded_entry_id" => ^id_b
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "multi-merge-b",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Multi merge dest D",
                   "value" => "Shared dest follow-up",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => id_b,
                   "source_refs" => [ref_y],
                   "source_attribution" => [make_verified_attr(ref_y, ts_30, "router:a")]
                 }
               ]
             )

    assert {:ok, [%{entry_id: ^id_d, payload: d_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: id_d)

    full_d_refs = d_payload["source_refs"]
    assert Enum.sort(full_d_refs) == Enum.sort([anchor_a, anchor_b, anchor_d, ref_x, ref_y])

    # Cross-batch replay of (A, [X@20]) returns duplicate
    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^id_d, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "multi-replay-a",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Multi merge dest D",
                   "value" => "Shared dest follow-up",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => id_a,
                   "source_refs" => [ref_x],
                   "source_attribution" => [make_verified_attr(ref_x, ts_20, "router:a")]
                 }
               ]
             )

    # Cross-batch replay of (B, [Y@30]) returns duplicate
    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^id_d, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "multi-replay-b",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Multi merge dest D",
                   "value" => "Shared dest follow-up",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => id_b,
                   "source_refs" => [ref_y],
                   "source_attribution" => [make_verified_attr(ref_y, ts_30, "router:a")]
                 }
               ]
             )

    # Mismatched (A, [Y@30]) returns stale_ignored
    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^id_d, "state" => "ignored", "disposition" => "stale_ignored"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "multi-mismatch-a-y",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Multi merge dest D",
                   "value" => "Shared dest follow-up",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => id_a,
                   "source_refs" => [ref_y],
                   "source_attribution" => [make_verified_attr(ref_y, ts_30, "router:a")]
                 }
               ]
             )

    # Retired target A + full D source_refs without verified timestamps returns stale_ignored
    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^id_d, "state" => "ignored", "disposition" => "stale_ignored"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "multi-full-unverified",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Multi merge dest D",
                   "value" => "Shared dest follow-up",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => id_a,
                   "source_refs" => full_d_refs
                 }
               ]
             )

    # Retired target A + exact stored evidence_key refs ([anchor_d]) without verified timestamps
    # must NOT bypass replay gating via exact-hit branch
    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^id_d, "state" => "ignored", "disposition" => "stale_ignored"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "multi-exact-unverified",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Multi merge dest D",
                   "value" => "Shared dest follow-up",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => id_a,
                   "source_refs" => [anchor_d]
                 }
               ]
             )
  end

  test "follow_up same-subject same-value reinforce upgrades synthetic attribution to verified and unblocks implicit supersede" do
    base_ms = 1_760_000_000_000
    next_1 = "2027-01-02T01:00:00Z"
    next_2 = "2027-01-02T02:00:00Z"

    ref_v = "slack://imc1/C01ENG011/1760000010.000000"
    ref_u = "https://ci.example.test/runs/synth-u"
    ref_w = "https://ci.example.test/runs/after-upgrade-w"
    ts_10 = base_ms + 10_000
    ts_20 = base_ms + 20_000
    ts_30 = base_ms + 30_000

    synthetic_u_attr = %{
      "source_ref" => ref_u,
      "actor_id" => "router:a",
      "message_ts" => ts_10 |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
      "sent_at_synthetic" => true
    }

    {:ok, %{"entries" => [%{"entry_id" => e0_id, "disposition" => "created"}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "upg-0", [
        %{
          "kind" => "follow_up",
          "subject" => "Synthetic attribution follow_up",
          "value" => "Waiting on check",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "follow_up_basis" => "agent_owned",
          "source_refs" => [ref_v, ref_u],
          "source_attribution" => [make_verified_attr(ref_v, ts_10, "U_ALICE"), synthetic_u_attr]
        }
      ])

    # Implicit supersede is initially blocked because ref_u has sent_at_synthetic: true
    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^e0_id, "state" => "ignored", "disposition" => "stale_ignored"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "upg-blocked",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Synthetic attribution follow_up",
                   "value" => "Blocked before upgrade",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "follow_up_basis" => "agent_owned",
                   "source_refs" => [ref_w],
                   "source_attribution" => [make_verified_attr(ref_w, ts_30, "U_ALICE")]
                 }
               ]
             )

    # Same-subject same-value with supersedes_entry_id: e0_id upgrades ref_u to verified U@20
    upgrade_cand = %{
      "kind" => "follow_up",
      "subject" => "Synthetic attribution follow_up",
      "value" => "Waiting on check",
      "confidence" => "explicit",
      "next_check_at" => next_1,
      "follow_up_basis" => "agent_owned",
      "supersedes_entry_id" => e0_id,
      "source_refs" => [ref_u],
      "source_attribution" => [make_verified_attr(ref_u, ts_20, "U_ALICE")]
    }

    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^e0_id, "state" => "active", "disposition" => "reinforced"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "upg-reinforce",
               [upgrade_cand]
             )

    assert {:ok, [%{entry_id: ^e0_id, payload: upgraded_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: e0_id)

    assert upgraded_payload["evidence_at_ms"] == ts_20
    assert upgraded_payload["evidence_ts_explicit"] == true
    assert upgraded_payload["last_obligation_id"] == "group-triage:upg-reinforce"

    u_attr = Enum.find(upgraded_payload["source_attribution"], &(&1["source_ref"] == ref_u))
    assert u_attr["ts_verified"] == true
    assert u_attr["sent_at_synthetic"] == nil
    assert u_attr["actor_id"] == "U_ALICE"

    # Replaying the exact same request returns duplicate with no DB write
    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^e0_id, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "upg-replay",
               [upgrade_cand]
             )

    assert {:ok, [%{entry_id: ^e0_id, payload: after_replay_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: e0_id)

    assert after_replay_payload["last_obligation_id"] == "group-triage:upg-reinforce"

    # Subsequent implicit supersede without supersedes_entry_id now succeeds with [W@30]
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => e1_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^e0_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "upg-implicit-ok",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Synthetic attribution follow_up",
                   "value" => "Advanced after attribution repair",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "follow_up_basis" => "agent_owned",
                   "source_refs" => [ref_w],
                   "source_attribution" => [make_verified_attr(ref_w, ts_30, "U_ALICE")]
                 }
               ]
             )

    assert {:ok, [%{entry_id: ^e1_id, payload: e1_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: e1_id)

    assert Enum.sort(e1_payload["source_refs"]) == Enum.sort([ref_v, ref_u, ref_w])
    assert e1_payload["evidence_at_ms"] == ts_30
  end

  test "cross-kind decision supersede into occupied same-value follow_up enforces conflict checks and does not carry decision refs" do
    base_ms = 1_760_000_000_000
    next_1 = "2027-01-02T01:00:00Z"
    next_2 = "2027-01-02T02:00:00Z"

    dec_ref = "https://ci.example.test/runs/xkind-dec-ref"
    ref_x = "slack://imc1/C01ENG012/1760000020.000000"
    ref_y = "https://ci.example.test/runs/xkind-y"
    ref_c = "https://ci.example.test/runs/xkind-c"

    ts_10 = base_ms + 10_000
    ts_20 = base_ms + 20_000
    ts_25 = base_ms + 25_000
    ts_30 = base_ms + 30_000
    ts_40 = base_ms + 40_000

    {:ok, %{"entries" => [%{"entry_id" => dec_id}, %{"entry_id" => fu_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "xkind-seed", [
        %{
          "kind" => "decision",
          "subject" => "Old cross-kind decision",
          "value" => "Old decision value",
          "confidence" => "explicit",
          "source_refs" => [dec_ref],
          "source_attribution" => [make_verified_attr(dec_ref, ts_10, "U_ALICE")]
        },
        %{
          "kind" => "follow_up",
          "subject" => "Occupied same-value follow_up",
          "value" => "Shared tracking state",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "source_refs" => [ref_x],
          "source_attribution" => [make_verified_attr(ref_x, ts_20, "U_ALICE")]
        }
      ])

    # Conflicting timestamp [X@40] against occupied follow_up [X@20] rolls back atomically
    assert {:error, :source_timestamp_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "xkind-conflict",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Occupied same-value follow_up",
                   "value" => "Shared tracking state",
                   "confidence" => "explicit",
                   "next_check_at" => next_1,
                   "supersedes_entry_id" => dec_id,
                   "source_refs" => [ref_x],
                   "source_attribution" => [make_verified_attr(ref_x, ts_40, "U_ALICE")]
                 }
               ]
             )

    # Both decision and follow_up remain intact; follow_up watermark stays 20
    assert {:ok, active_after_conflict} =
             TriageProductRuntime.list_active_context("project-1", entry_ids: [dec_id, fu_id])

    assert Enum.sort(Enum.map(active_after_conflict, & &1.entry_id)) ==
             Enum.sort([dec_id, fu_id])

    fu_after_conflict = Enum.find(active_after_conflict, &(&1.entry_id == fu_id))
    assert fu_after_conflict.payload["evidence_at_ms"] == ts_20
    assert fu_after_conflict.payload["source_refs"] == [ref_x]

    # Non-conflicting cross-kind same-value supersede keeps follow_up refs without leaking decision ref
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^fu_id,
                  "state" => "active",
                  "disposition" => "reinforced",
                  "superseded_entry_id" => ^dec_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "xkind-ok",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Occupied same-value follow_up",
                   "value" => "Shared tracking state",
                   "confidence" => "explicit",
                   "next_check_at" => next_1,
                   "supersedes_entry_id" => dec_id,
                   "source_refs" => [ref_y],
                   "source_attribution" => [make_verified_attr(ref_y, ts_25, "U_ALICE")]
                 }
               ]
             )

    assert {:ok, [%{entry_id: ^fu_id, payload: fu_after_merge}]} =
             TriageProductRuntime.list_context("project-1", entry_id: fu_id)

    assert Enum.sort(fu_after_merge["source_refs"]) == Enum.sort([ref_x, ref_y])
    refute dec_ref in fu_after_merge["source_refs"]
    assert fu_after_merge["evidence_at_ms"] == ts_25

    # Replaying the cross-kind supersede stays idempotent duplicate
    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^fu_id, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "xkind-replay",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Occupied same-value follow_up",
                   "value" => "Shared tracking state",
                   "confidence" => "explicit",
                   "next_check_at" => next_1,
                   "supersedes_entry_id" => dec_id,
                   "source_refs" => [ref_y],
                   "source_attribution" => [make_verified_attr(ref_y, ts_25, "U_ALICE")]
                 }
               ]
             )

    # Subsequent implicit supersede with [C@30] succeeds (confirming X@40 never poisoned watermark)
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => fu_next_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^fu_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "xkind-after-c",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Occupied same-value follow_up",
                   "value" => "Next stage",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "source_refs" => [ref_c],
                   "source_attribution" => [make_verified_attr(ref_c, ts_30, "U_ALICE")]
                 }
               ]
             )

    assert {:ok, [%{entry_id: ^fu_next_id, payload: fu_next_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: fu_next_id)

    assert Enum.sort(fu_next_payload["source_refs"]) == Enum.sort([ref_x, ref_y, ref_c])
    assert fu_next_payload["evidence_at_ms"] == ts_30
  end

  test "follow_up full-ref and single-ref synthetic upgrades reinforce cleanly and unsorted verified multi-ref replay is zero-write duplicate" do
    base_ms = 1_760_000_000_000
    next_1 = "2027-01-02T01:00:00Z"
    next_2 = "2027-01-02T02:00:00Z"

    ts_10 = base_ms + 10_000
    ts_20 = base_ms + 20_000
    ts_30 = base_ms + 30_000

    synthetic_attr = fn ref ->
      %{
        "source_ref" => ref,
        "actor_id" => "router:a",
        "message_ts" => ts_10 |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
        "sent_at_synthetic" => true
      }
    end

    # 1. Full ref-set [V@10, U(synthetic)] upgraded via full [V@10, U@20] without and with supersedes_entry_id
    for {tag, with_sup?} <- [{"nosup", false}, {"withsup", true}] do
      ref_v = "slack://imc1/C01ENG020/1760000010.00000#{if with_sup?, do: "2", else: "1"}"
      ref_u = "https://ci.example.test/runs/full-upg-u-#{tag}"
      ref_w = "https://ci.example.test/runs/full-upg-w-#{tag}"
      subject = "Full ref synthetic upgrade #{tag}"

      {:ok, %{"entries" => [%{"entry_id" => e0_id, "disposition" => "created"}]}} =
        TriageProductRuntime.record_group_triage_context(
          "project-1",
          "agent-1",
          "full-upg-seed-#{tag}",
          [
            %{
              "kind" => "follow_up",
              "subject" => subject,
              "value" => "Pending full ref repair",
              "confidence" => "explicit",
              "next_check_at" => next_1,
              "follow_up_basis" => "agent_owned",
              "source_refs" => [ref_v, ref_u],
              "source_attribution" => [
                make_verified_attr(ref_v, ts_10, "U_ALICE"),
                synthetic_attr.(ref_u)
              ]
            }
          ]
        )

      full_upgrade_cand =
        %{
          "kind" => "follow_up",
          "subject" => subject,
          "value" => "Pending full ref repair",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "follow_up_basis" => "agent_owned",
          "source_refs" => [ref_v, ref_u],
          "source_attribution" => [
            make_verified_attr(ref_v, ts_10, "U_ALICE"),
            make_verified_attr(ref_u, ts_20, "U_ALICE")
          ]
        }
        |> then(&if(with_sup?, do: Map.put(&1, "supersedes_entry_id", e0_id), else: &1))

      assert {:ok,
              %{
                "entries" => [
                  %{"entry_id" => ^e0_id, "state" => "active", "disposition" => "reinforced"}
                ]
              }} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "full-upg-apply-#{tag}",
                 [full_upgrade_cand]
               )

      assert {:ok, [%{entry_id: ^e0_id, payload: upgraded}]} =
               TriageProductRuntime.list_context("project-1", entry_id: e0_id)

      assert upgraded["evidence_at_ms"] == ts_20
      assert upgraded["evidence_ts_explicit"] == true
      assert upgraded["last_obligation_id"] == "group-triage:full-upg-apply-#{tag}"
      u_attr = Enum.find(upgraded["source_attribution"], &(&1["source_ref"] == ref_u))
      assert u_attr["ts_verified"] == true
      assert u_attr["sent_at_synthetic"] == nil

      # Replay of the full verified set is a zero-write duplicate
      assert {:ok,
              %{
                "entries" => [
                  %{"entry_id" => ^e0_id, "state" => "active", "disposition" => "duplicate"}
                ]
              }} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "full-upg-replay-#{tag}",
                 [full_upgrade_cand]
               )

      assert {:ok, [%{entry_id: ^e0_id, payload: after_replay}]} =
               TriageProductRuntime.list_context("project-1", entry_id: e0_id)

      assert after_replay["last_obligation_id"] == "group-triage:full-upg-apply-#{tag}"

      # Subsequent implicit supersede with [W@30] succeeds
      assert {:ok,
              %{
                "entries" => [
                  %{
                    "entry_id" => e1_id,
                    "state" => "active",
                    "disposition" => "superseded",
                    "superseded_entry_id" => ^e0_id
                  }
                ]
              }} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "full-upg-next-#{tag}",
                 [
                   %{
                     "kind" => "follow_up",
                     "subject" => subject,
                     "value" => "Advanced after full repair",
                     "confidence" => "explicit",
                     "next_check_at" => next_2,
                     "follow_up_basis" => "agent_owned",
                     "source_refs" => [ref_w],
                     "source_attribution" => [make_verified_attr(ref_w, ts_30, "U_ALICE")]
                   }
                 ]
               )

      assert {:ok, [%{entry_id: ^e1_id, payload: e1_payload}]} =
               TriageProductRuntime.list_context("project-1", entry_id: e1_id)

      assert Enum.sort(e1_payload["source_refs"]) == Enum.sort([ref_v, ref_u, ref_w])
      assert e1_payload["evidence_at_ms"] == ts_30
    end

    # 2. Single-ref [U(synthetic)] upgraded via [U@20(verified)]
    single_u = "https://ci.example.test/runs/single-synth-u"
    single_w = "https://ci.example.test/runs/single-after-w"

    {:ok, %{"entries" => [%{"entry_id" => single_id, "disposition" => "created"}]}} =
      TriageProductRuntime.record_group_triage_context(
        "project-1",
        "agent-1",
        "single-upg-seed",
        [
          %{
            "kind" => "follow_up",
            "subject" => "Single ref synthetic upgrade",
            "value" => "Waiting on single check",
            "confidence" => "explicit",
            "next_check_at" => next_1,
            "follow_up_basis" => "agent_owned",
            "source_refs" => [single_u],
            "source_attribution" => [synthetic_attr.(single_u)]
          }
        ]
      )

    single_upgrade_cand = %{
      "kind" => "follow_up",
      "subject" => "Single ref synthetic upgrade",
      "value" => "Waiting on single check",
      "confidence" => "explicit",
      "next_check_at" => next_1,
      "follow_up_basis" => "agent_owned",
      "source_refs" => [single_u],
      "source_attribution" => [make_verified_attr(single_u, ts_20, "U_ALICE")]
    }

    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^single_id, "state" => "active", "disposition" => "reinforced"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "single-upg-apply",
               [single_upgrade_cand]
             )

    assert {:ok, [%{entry_id: ^single_id, payload: single_upgraded}]} =
             TriageProductRuntime.list_context("project-1", entry_id: single_id)

    assert single_upgraded["evidence_at_ms"] == ts_20
    assert single_upgraded["evidence_ts_explicit"] == true
    assert single_upgraded["last_obligation_id"] == "group-triage:single-upg-apply"
    assert hd(single_upgraded["source_attribution"])["ts_verified"] == true

    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^single_id, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "single-upg-replay",
               [single_upgrade_cand]
             )

    assert {:ok, [%{entry_id: ^single_id, payload: single_after_replay}]} =
             TriageProductRuntime.list_context("project-1", entry_id: single_id)

    assert single_after_replay["last_obligation_id"] == "group-triage:single-upg-apply"

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => single_next_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^single_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "single-upg-next",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Single ref synthetic upgrade",
                   "value" => "Advanced after single repair",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "follow_up_basis" => "agent_owned",
                   "source_refs" => [single_w],
                   "source_attribution" => [make_verified_attr(single_w, ts_30, "U_ALICE")]
                 }
               ]
             )

    assert {:ok, [%{entry_id: ^single_next_id, payload: single_next_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: single_next_id)

    assert Enum.sort(single_next_payload["source_refs"]) == Enum.sort([single_u, single_w])

    # 3. Initial creation with unsorted verified multi-refs [V@10, U@20] (V > U) replays as zero-write duplicate
    ref_high = "https://ci.example.test/runs/z-unsorted-v"
    ref_low = "https://ci.example.test/runs/a-unsorted-u"
    assert ref_high > ref_low

    unsorted_cand = %{
      "kind" => "follow_up",
      "subject" => "Unsorted verified multi-ref follow_up",
      "value" => "Track unsorted verified refs",
      "confidence" => "explicit",
      "next_check_at" => next_1,
      "follow_up_basis" => "agent_owned",
      "source_refs" => [ref_high, ref_low],
      "source_attribution" => [
        make_verified_attr(ref_high, ts_10, "U_ALICE"),
        make_verified_attr(ref_low, ts_20, "U_ALICE")
      ]
    }

    assert {:ok, %{"entries" => [%{"entry_id" => unsorted_id, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "unsorted-seed",
               [unsorted_cand]
             )

    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^unsorted_id, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "unsorted-replay",
               [unsorted_cand]
             )

    assert {:ok, [%{entry_id: ^unsorted_id, payload: unsorted_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: unsorted_id)

    assert unsorted_payload["last_obligation_id"] == "group-triage:unsorted-seed"
  end

  test "cross-kind decision supersede into occupied and empty follow_up slots enforces symmetric first-write and replay conflict checks" do
    base_ms = 1_760_000_000_000
    next_1 = "2027-01-02T01:00:00Z"
    next_2 = "2027-01-02T02:00:00Z"

    ts_5 = base_ms + 5_000
    ts_10 = base_ms + 10_000
    ts_12 = base_ms + 12_000
    ts_15 = base_ms + 15_000
    ts_20 = base_ms + 20_000

    # 1. Occupied same-value follow_up D(Y@15) + decision(X@10, U_ALICE)
    ref_x_occ = "https://ci.example.test/runs/sym-occ-x"
    ref_y_occ = "https://ci.example.test/runs/sym-occ-y"
    ref_z_occ = "https://ci.example.test/runs/sym-occ-z"

    {:ok, %{"entries" => [%{"entry_id" => dec_occ_id}, %{"entry_id" => d_occ_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "sym-occ-seed", [
        %{
          "kind" => "decision",
          "subject" => "Symmetric occupied decision",
          "value" => "Old decision",
          "confidence" => "explicit",
          "source_refs" => [ref_x_occ],
          "source_attribution" => [make_verified_attr(ref_x_occ, ts_10, "U_ALICE")]
        },
        %{
          "kind" => "follow_up",
          "subject" => "Symmetric occupied follow_up",
          "value" => "Shared value",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "source_refs" => [ref_y_occ],
          "source_attribution" => [make_verified_attr(ref_y_occ, ts_15, "U_ALICE")]
        }
      ])

    # Timestamp conflict on X@20 rolls back on FIRST write; both decision and D stay untouched
    assert {:error, :source_timestamp_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-occ-ts-conflict",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Symmetric occupied follow_up",
                   "value" => "Shared value",
                   "confidence" => "explicit",
                   "next_check_at" => next_1,
                   "supersedes_entry_id" => dec_occ_id,
                   "source_refs" => [ref_x_occ],
                   "source_attribution" => [make_verified_attr(ref_x_occ, ts_20, "U_ALICE")]
                 }
               ]
             )

    # Direct speaker conflict on X@10 (U_BOB vs U_ALICE) rolls back on FIRST write
    assert {:error, :source_attribution_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-occ-actor-conflict",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Symmetric occupied follow_up",
                   "value" => "Shared value",
                   "confidence" => "explicit",
                   "next_check_at" => next_1,
                   "supersedes_entry_id" => dec_occ_id,
                   "source_refs" => [ref_x_occ, ref_z_occ],
                   "source_attribution" => [
                     make_verified_attr(ref_x_occ, ts_10, "U_BOB"),
                     make_verified_attr(ref_z_occ, ts_20, "U_ALICE")
                   ]
                 }
               ]
             )

    assert {:ok, active_occ} =
             TriageProductRuntime.list_active_context("project-1",
               entry_ids: [dec_occ_id, d_occ_id]
             )

    assert Enum.sort(Enum.map(active_occ, & &1.entry_id)) == Enum.sort([dec_occ_id, d_occ_id])
    d_occ_row = Enum.find(active_occ, &(&1.entry_id == d_occ_id))
    assert d_occ_row.payload["source_refs"] == [ref_y_occ]
    assert d_occ_row.payload["evidence_at_ms"] == ts_15

    # Matching X@10 + newer Z@20 succeeds on first write and replays as duplicate across batch_id
    occ_ok_cand = %{
      "kind" => "follow_up",
      "subject" => "Symmetric occupied follow_up",
      "value" => "Shared value",
      "confidence" => "explicit",
      "next_check_at" => next_1,
      "supersedes_entry_id" => dec_occ_id,
      "source_refs" => [ref_x_occ, ref_z_occ],
      "source_attribution" => [
        make_verified_attr(ref_x_occ, ts_10, "U_ALICE"),
        make_verified_attr(ref_z_occ, ts_20, "U_ALICE")
      ]
    }

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^d_occ_id,
                  "state" => "active",
                  "disposition" => "reinforced",
                  "superseded_entry_id" => ^dec_occ_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-occ-ok",
               [occ_ok_cand]
             )

    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^d_occ_id, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-occ-replay",
               [occ_ok_cand]
             )

    # 2. Empty follow_up slot + decision(X@10, U_ALICE)
    ref_x_empty = "https://ci.example.test/runs/sym-empty-x"
    ref_z_empty = "https://ci.example.test/runs/sym-empty-z"

    {:ok, %{"entries" => [%{"entry_id" => dec_empty_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "sym-empty-seed", [
        %{
          "kind" => "decision",
          "subject" => "Symmetric empty decision",
          "value" => "Old empty decision",
          "confidence" => "explicit",
          "source_refs" => [ref_x_empty],
          "source_attribution" => [make_verified_attr(ref_x_empty, ts_10, "U_ALICE")]
        }
      ])

    # Timestamp conflict on X@20 rolls back on FIRST write; decision stays active and no follow_up created
    assert {:error, :source_timestamp_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-empty-ts-conflict",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Symmetric empty follow_up",
                   "value" => "Migrated to follow_up",
                   "confidence" => "explicit",
                   "next_check_at" => next_1,
                   "supersedes_entry_id" => dec_empty_id,
                   "source_refs" => [ref_x_empty],
                   "source_attribution" => [make_verified_attr(ref_x_empty, ts_20, "U_ALICE")]
                 }
               ]
             )

    # Direct speaker conflict on X@10 (U_BOB vs U_ALICE) rolls back on FIRST write
    assert {:error, :source_attribution_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-empty-actor-conflict",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Symmetric empty follow_up",
                   "value" => "Migrated to follow_up",
                   "confidence" => "explicit",
                   "next_check_at" => next_1,
                   "supersedes_entry_id" => dec_empty_id,
                   "source_refs" => [ref_x_empty, ref_z_empty],
                   "source_attribution" => [
                     make_verified_attr(ref_x_empty, ts_10, "U_BOB"),
                     make_verified_attr(ref_z_empty, ts_20, "U_ALICE")
                   ]
                 }
               ]
             )

    assert {:ok, [%{entry_id: ^dec_empty_id, state: :active}]} =
             TriageProductRuntime.list_context("project-1", entry_id: dec_empty_id)

    assert {:ok, active_follow_ups} =
             TriageProductRuntime.list_active_context("project-1", kinds: ["follow_up"])

    refute Enum.any?(active_follow_ups, &(&1.payload["subject"] == "Symmetric empty follow_up"))

    # New link Z@20 succeeds on first write (without carrying decision's X) and replays as duplicate
    empty_ok_cand = %{
      "kind" => "follow_up",
      "subject" => "Symmetric empty follow_up",
      "value" => "Migrated to follow_up",
      "confidence" => "explicit",
      "next_check_at" => next_1,
      "supersedes_entry_id" => dec_empty_id,
      "source_refs" => [ref_z_empty],
      "source_attribution" => [make_verified_attr(ref_z_empty, ts_20, "U_ALICE")]
    }

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => empty_fu_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^dec_empty_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-empty-ok",
               [empty_ok_cand]
             )

    assert {:ok, [%{entry_id: ^empty_fu_id, payload: empty_fu_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: empty_fu_id)

    assert empty_fu_payload["source_refs"] == [ref_z_empty]
    refute ref_x_empty in empty_fu_payload["source_refs"]

    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^empty_fu_id, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-empty-replay",
               [empty_ok_cand]
             )

    # 3. Occupied different-value follow_up D(Y@12) + decision(X@10, U_ALICE) dual-supersede conflict symmetry
    ref_x_dual = "https://ci.example.test/runs/sym-dual-x"
    ref_y_dual = "https://ci.example.test/runs/sym-dual-y"
    ref_z_dual = "https://ci.example.test/runs/sym-dual-z"

    {:ok, %{"entries" => [%{"entry_id" => dec_dual_id}, %{"entry_id" => fu_dual_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "sym-dual-seed", [
        %{
          "kind" => "decision",
          "subject" => "Symmetric dual decision",
          "value" => "Old dual decision",
          "confidence" => "explicit",
          "source_refs" => [ref_x_dual],
          "source_attribution" => [make_verified_attr(ref_x_dual, ts_10, "U_ALICE")]
        },
        %{
          "kind" => "follow_up",
          "subject" => "Symmetric dual follow_up",
          "value" => "Old dual follow_up",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "source_refs" => [ref_y_dual],
          "source_attribution" => [make_verified_attr(ref_y_dual, ts_12, "U_ALICE")]
        }
      ])

    assert {:error, :source_timestamp_conflict} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-dual-ts-conflict",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Symmetric dual follow_up",
                   "value" => "Replaced dual follow_up",
                   "confidence" => "explicit",
                   "next_check_at" => next_2,
                   "supersedes_entry_id" => dec_dual_id,
                   "source_refs" => [ref_x_dual],
                   "source_attribution" => [make_verified_attr(ref_x_dual, ts_20, "U_ALICE")]
                 }
               ]
             )

    assert {:ok, [%{entry_id: ^dec_dual_id, state: :active}]} =
             TriageProductRuntime.list_context("project-1", entry_id: dec_dual_id)

    assert {:ok, [%{entry_id: ^fu_dual_id, state: :active, payload: fu_dual_after_conflict}]} =
             TriageProductRuntime.list_context("project-1", entry_id: fu_dual_id)

    assert fu_dual_after_conflict["source_refs"] == [ref_y_dual]
    assert fu_dual_after_conflict["evidence_at_ms"] == ts_12

    dual_ok_cand = %{
      "kind" => "follow_up",
      "subject" => "Symmetric dual follow_up",
      "value" => "Replaced dual follow_up",
      "confidence" => "explicit",
      "next_check_at" => next_2,
      "supersedes_entry_id" => dec_dual_id,
      "source_refs" => [ref_z_dual],
      "source_attribution" => [make_verified_attr(ref_z_dual, ts_20, "U_ALICE")]
    }

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => dual_next_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_ids" => superseded_dual_ids
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-dual-ok",
               [dual_ok_cand]
             )

    assert Enum.sort(superseded_dual_ids) == Enum.sort([dec_dual_id, fu_dual_id])

    assert {:ok, [%{entry_id: ^dual_next_id, payload: dual_next_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: dual_next_id)

    assert Enum.sort(dual_next_payload["source_refs"]) == Enum.sort([ref_y_dual, ref_z_dual])
    refute ref_x_dual in dual_next_payload["source_refs"]

    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^dual_next_id, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-dual-replay",
               [dual_ok_cand]
             )

    # 4. Occupied same-value D(Y@5) + decision(X@10) with matching X@10 + Z@20 vs strict watermark [X@10] alone
    ref_x_low = "https://ci.example.test/runs/sym-low-x"
    ref_y_low = "https://ci.example.test/runs/sym-low-y"
    ref_z_low = "https://ci.example.test/runs/sym-low-z"

    {:ok, %{"entries" => [%{"entry_id" => dec_low_id}, %{"entry_id" => d_low_id}]}} =
      TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "sym-low-seed", [
        %{
          "kind" => "decision",
          "subject" => "Symmetric low decision",
          "value" => "Old low decision",
          "confidence" => "explicit",
          "source_refs" => [ref_x_low],
          "source_attribution" => [make_verified_attr(ref_x_low, ts_10, "U_ALICE")]
        },
        %{
          "kind" => "follow_up",
          "subject" => "Symmetric low follow_up",
          "value" => "Shared low value",
          "confidence" => "explicit",
          "next_check_at" => next_1,
          "source_refs" => [ref_y_low],
          "source_attribution" => [make_verified_attr(ref_y_low, ts_5, "U_ALICE")]
        }
      ])

    # [X@10] alone stays stale_ignored against decision(X@10) due to strict monotonic watermark
    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^dec_low_id,
                  "state" => "ignored",
                  "disposition" => "stale_ignored"
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-low-same-ts",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "Symmetric low follow_up",
                   "value" => "Shared low value",
                   "confidence" => "explicit",
                   "next_check_at" => next_1,
                   "supersedes_entry_id" => dec_low_id,
                   "source_refs" => [ref_x_low],
                   "source_attribution" => [make_verified_attr(ref_x_low, ts_10, "U_ALICE")]
                 }
               ]
             )

    # New link Z@20 supersedes decision(X@10) into D(Y@5) and replays as duplicate
    low_ok_cand = %{
      "kind" => "follow_up",
      "subject" => "Symmetric low follow_up",
      "value" => "Shared low value",
      "confidence" => "explicit",
      "next_check_at" => next_1,
      "supersedes_entry_id" => dec_low_id,
      "source_refs" => [ref_z_low],
      "source_attribution" => [make_verified_attr(ref_z_low, ts_20, "U_ALICE")]
    }

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => ^d_low_id,
                  "state" => "active",
                  "disposition" => "reinforced",
                  "superseded_entry_id" => ^dec_low_id
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-low-ok",
               [low_ok_cand]
             )

    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^d_low_id, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "sym-low-replay",
               [low_ok_cand]
             )
  end

  defp make_verified_attr(ref, ts_ms, actor) do
    %{
      "source_ref" => ref,
      "actor_id" => actor,
      "message_ts" => ts_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
      "ts_verified" => true
    }
  end

  test "B1: reflection: actor attribution merges cleanly with direct human speaker on the same source_ref" do
    t0 = 1_760_000_100_000
    t1 = t0 + 60_000
    shared_ref = "https://acme.slack.com/archives/C01B1TEST/p#{t0 * 1_000}"

    assert {:ok, %{"entries" => [%{"entry_id" => id_a}, %{"entry_id" => id_b}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "b1-refl-merge-seed",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Staging deploy window",
                   "value" => "Deploys run every hour",
                   "confidence" => "explicit",
                   "source_refs" => [shared_ref],
                   "source_attribution" => [make_verified_attr(shared_ref, t0, "slack:U_ALICE")]
                 },
                 %{
                   "kind" => "project_fact",
                   "subject" => "Staging deploy cadence",
                   "value" => "Deploys run hourly on the hour",
                   "confidence" => "explicit",
                   "source_refs" => [shared_ref],
                   "source_attribution" => [
                     make_verified_attr(shared_ref, t0, "reflection:agt_worker_1")
                   ]
                 }
               ]
             )

    assert {:ok,
            %{
              "entries" => [
                %{
                  "entry_id" => merged_id,
                  "disposition" => "superseded",
                  "superseded_entry_ids" => superseded_ids
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "b1-refl-merge-exec",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "Staging deploy window",
                   "value" => "Deploys run hourly on the hour",
                   "confidence" => "explicit",
                   "merge_entry_ids" => [id_a, id_b],
                   "source_refs" => ["https://ci.example.test/runs/b1-merge"],
                   "source_attribution" => [
                     make_verified_attr(
                       "https://ci.example.test/runs/b1-merge",
                       t1,
                       "reflection:agt_worker_1"
                     )
                   ]
                 }
               ]
             )

    assert Enum.sort(superseded_ids) == Enum.sort([id_a, id_b])

    assert {:ok, [%{entry_id: ^merged_id, payload: merged_payload}]} =
             TriageProductRuntime.list_context("project-1", entry_id: merged_id)

    shared_attr =
      Enum.find(merged_payload["source_attribution"], &(&1["source_ref"] == shared_ref))

    assert shared_attr["actor_id"] == "slack:U_ALICE"
  end

  defp insert_active_context!(entry_id, subject, value, opts \\ []) do
    kind = Keyword.get(opts, :kind, "project_fact")
    knowledge_scope = Keyword.get(opts, :knowledge_scope, "project")
    updated_at = Keyword.get(opts, :updated_at, SystemsClock.utc_now())
    evidence_at_ms = Keyword.get(opts, :evidence_at_ms)

    next_check_at =
      Keyword.get_lazy(opts, :next_check_at, fn ->
        if kind == "follow_up", do: ~U[2026-12-15 00:00:00Z], else: nil
      end)

    payload =
      %{
        "subject" => subject,
        "value" => value,
        "confidence" => "explicit",
        "knowledge_scope" => knowledge_scope,
        "source_refs" => []
      }
      |> then(&if(evidence_at_ms, do: Map.put(&1, "evidence_at_ms", evidence_at_ms), else: &1))

    Repo.query!(
      """
      INSERT INTO triage_context_entries
        (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
         state, payload, next_check_at, inserted_at, updated_at)
      VALUES ($1, 'project-1', 'agent-1', $2, $3, $4, $5, 'active', $6, $7, $8, $8)
      """,
      [
        entry_id,
        kind,
        Crypto.hex("#{entry_id}-subject"),
        Crypto.hex("#{entry_id}-value"),
        Crypto.hex("#{entry_id}-evidence"),
        payload,
        next_check_at,
        updated_at
      ]
    )
  end
end
