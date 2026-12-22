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
  end

  test "concurrent postpones of one due follow_up to different times keep exactly one" do
    for i <- 1..5 do
      project = "proj-postpone-#{i}"
      {entry_id, now} = insert_due_follow_up!(project)

      results =
        race(
          for hours <- 1..2 do
            fn -> postpone(project, entry_id, DateTime.add(now, hours, :hour)) end
          end
        )

      assert ["stale_ignored", "superseded"] =
               results |> Enum.map(fn {:ok, r} -> r["disposition"] end) |> Enum.sort()

      {:ok, winner} = Enum.find(results, &match?({:ok, %{"disposition" => "superseded"}}, &1))
      assert {:ok, [%{entry_id: active_id}]} = TriageProductRuntime.list_active_context(project)
      assert active_id == winner["entry_id"]
    end
  end

  test "a concurrent resolve and postpone of one due follow_up never leave two outcomes" do
    for i <- 1..5 do
      project = "proj-resolve-postpone-#{i}"
      {entry_id, now} = insert_due_follow_up!(project)

      [{:ok, resolved}, {:ok, postponed}] =
        race([
          fn -> TriageProductRuntime.resolve_project_context(project, "agent-1", entry_id) end,
          fn -> postpone(project, entry_id, DateTime.add(now, 1, :hour)) end
        ])

      {:ok, active} = TriageProductRuntime.list_active_context(project)

      case resolved["disposition"] do
        "resolved" ->
          assert postponed["disposition"] == "stale_ignored"
          assert active == []

        "already_superseded" ->
          assert postponed["disposition"] == "superseded"
          assert Enum.map(active, & &1.entry_id) == [postponed["entry_id"]]
      end
    end

    # Fixed order: the resolve wins.
    {entry_id, now} = insert_due_follow_up!("proj-resolved-first")

    assert {:ok, %{"disposition" => "resolved"}} =
             TriageProductRuntime.resolve_project_context(
               "proj-resolved-first",
               "agent-1",
               entry_id
             )

    assert {:ok, %{"disposition" => "stale_ignored", "entry_id" => ^entry_id}} =
             postpone("proj-resolved-first", entry_id, DateTime.add(now, 1, :hour))
  end

  test "a full replacement with the same next_check_at is not a replayed postpone" do
    for {project, change} <- [
          {"proj-new-value", %{"value" => "Ask the owner to merge"}},
          {"proj-new-subject", %{"subject" => "Release notes"}}
        ] do
      {entry_id, now} = insert_due_follow_up!(project)
      at = DateTime.add(now, 1, :hour)

      replacement =
        project
        |> follow_up(now, at, -30)
        |> Map.merge(change)
        |> Map.put("supersedes_entry_id", entry_id)

      assert %{"disposition" => "superseded", "entry_id" => new_id} =
               record_one!(project, replacement)

      assert {:ok, %{"disposition" => "stale_ignored", "entry_id" => ^entry_id}} =
               postpone(project, entry_id, at)

      assert {:ok, [%{entry_id: ^new_id}]} = TriageProductRuntime.list_active_context(project)
    end
  end

  test "a replayed postpone stays a duplicate after new evidence reinforces the entry" do
    project = "proj-reinforced"
    {entry_id, now} = insert_due_follow_up!(project)
    at = DateTime.add(now, 1, :hour)

    assert {:ok, %{"disposition" => "superseded", "entry_id" => new_id}} =
             postpone(project, entry_id, at)

    evidence = follow_up(project <> "-newer", now, at, -30)

    assert %{"disposition" => "reinforced", "entry_id" => ^new_id} =
             record_one!(project, evidence)

    {_state, payload} = stored(new_id)
    assert payload["last_obligation_id"] != payload["obligation_id"]

    assert {:ok, %{"disposition" => "duplicate", "entry_id" => ^new_id}} =
             postpone(project, entry_id, at)
  end

  test "postponing a legacy follow_up without a basis does not invent one" do
    {entry_id, now} = insert_due_follow_up!("proj-no-basis")
    update_stored!(entry_id, "payload = payload - 'follow_up_basis'")

    assert {:ok, %{"disposition" => "superseded", "entry_id" => new_id}} =
             postpone("proj-no-basis", entry_id, DateTime.add(now, 1, :hour))

    {"active", payload} = stored(new_id)
    refute Map.has_key?(payload, "follow_up_basis")
  end

  test "postponing a malformed or credential-bearing follow_up is invalid and changes nothing" do
    credential = "password=" <> "hunter2-example"

    for {change, i} <-
          Enum.with_index([
            "payload = payload - 'subject'",
            "payload = payload - 'value'",
            "payload = payload - 'source_refs'",
            "payload = jsonb_set(payload, '{source_refs}', '[]')",
            "subject_key = repeat('a', 64)",
            "payload = jsonb_set(payload, '{value}', '\"#{credential}\"')",
            "payload = jsonb_set(payload, '{source_refs}', '[\"#{credential}\"]')"
          ]) do
      project = "proj-invalid-#{i}"
      {entry_id, now} = insert_due_follow_up!(project)
      update_stored!(entry_id, change)
      before = stored(entry_id)

      assert {:error, :invalid} = postpone(project, entry_id, DateTime.add(now, 1, :hour))
      assert {"active", _payload} = before
      assert stored(entry_id) == before

      assert %{rows: [[1]]} =
               Repo.query!("SELECT count(*) FROM triage_context_entries WHERE project_id = $1", [
                 project
               ])
    end
  end

  defp stored(entry_id) do
    %{rows: [[state, payload]]} =
      Repo.query!("SELECT state, payload FROM triage_context_entries WHERE entry_id = $1", [
        entry_id
      ])

    {state, payload}
  end

  defp update_stored!(entry_id, change),
    do: Repo.query!("UPDATE triage_context_entries SET #{change} WHERE entry_id = $1", [entry_id])

  defp postpone(project, entry_id, at),
    do: TriageProductRuntime.reschedule_due_follow_up(project, "agent-1", "batch-1", entry_id, at)

  defp race(funs) do
    tasks =
      for fun <- funs do
        Task.async(fn ->
          receive do
            :go -> fun.()
          end
        end)
      end

    Enum.each(tasks, &send(&1.pid, :go))
    Enum.map(tasks, &Task.await(&1, :infinity))
  end

  defp insert_due_follow_up!(project) do
    now = DateTime.truncate(SystemsClock.utc_now(), :second)
    due = follow_up(project, now, DateTime.add(now, -60, :second), -120)
    %{"entry_id" => entry_id, "disposition" => "created"} = record_one!(project, due)
    {entry_id, now}
  end

  defp record_one!(project, candidate) do
    batch = "record-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, %{"entries" => [entry]}} =
      TriageProductRuntime.record_group_triage_context(project, "agent-1", batch, [candidate])

    entry
  end

  defp follow_up(tag, now, next_check_at, evidence_offset_s) do
    ref = "feishu://c1/oc_1/#{tag}#{evidence_offset_s}"
    sent_at = now |> DateTime.add(evidence_offset_s, :second) |> DateTime.to_iso8601()

    %{
      "kind" => "follow_up",
      "subject" => "Upstream PR",
      "value" => "Check whether the PR merged",
      "confidence" => "explicit",
      "next_check_at" => next_check_at,
      "source_refs" => [ref],
      "source_attribution" => [
        %{"source_ref" => ref, "message_ts" => sent_at, "ts_verified" => true}
      ]
    }
  end

  defp insert_active_context!(entry_id, subject, value, opts \\ []) do
    kind = Keyword.get(opts, :kind, "project_fact")
    knowledge_scope = Keyword.get(opts, :knowledge_scope, "project")
    updated_at = Keyword.get(opts, :updated_at, SystemsClock.utc_now())
    evidence_at_ms = Keyword.get(opts, :evidence_at_ms)

    next_check_at =
      if kind == "follow_up" do
        ~U[2026-12-15 00:00:00Z]
      else
        nil
      end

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
