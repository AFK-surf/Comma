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
          "message_ts" => "10"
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

    # 2d. Exact replay of the active entry is a zero-UPDATE duplicate (updated_at, ctid, xmax untouched).
    %{rows: [[before_replay_us, ctid_replay_before, xmax_replay_before]]} =
      Repo.query!(
        "SELECT (extract(epoch FROM updated_at) * 1000000)::bigint, ctid::text, xmax::text FROM triage_context_entries WHERE entry_id = $1",
        [superseded_new_id]
      )

    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [
                %{
                  "entry_id" => ^superseded_new_id,
                  "state" => "active",
                  "disposition" => "duplicate"
                }
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_exact_replay",
               [tg_correction]
             )

    %{rows: [[after_replay_us, ctid_replay_after, xmax_replay_after]]} =
      Repo.query!(
        "SELECT (extract(epoch FROM updated_at) * 1000000)::bigint, ctid::text, xmax::text FROM triage_context_entries WHERE entry_id = $1",
        [superseded_new_id]
      )

    assert after_replay_us == before_replay_us
    assert {ctid_replay_after, xmax_replay_after} == {ctid_replay_before, xmax_replay_before}

    # 3. Twenty matching Feishu reinforcements keep the entry active, NEVER bump updated_at,
    # and NEVER evict the establishing Telegram source_ref or its author attribution.
    # The first 19 add new source_refs (total 20); the 20th is capped at 20 refs
    # so only its newer timestamp advances evidence_at_ms, and an identical replay
    # of a 21st capped entry with no newer timestamp performs ZERO SQL UPDATEs (proven via ctid/xmax).
    for i <- 1..20 do
      feishu_match = %{
        "kind" => "decision",
        "subject" => "发布日期",
        "value" => "每周五下午发布",
        "confidence" => "explicit",
        "source_refs" => ["feishu://con_fs/oc_rd/om_#{i}"],
        "source_attribution" => [
          %{
            "source_ref" => "feishu://con_fs/oc_rd/om_#{i}",
            "actor_id" => "feishu:ou_#{i}",
            "message_ts" =>
              "2026-12-02T10:00:#{String.pad_leading(Integer.to_string(i), 2, "0")}Z",
            "ts_verified" => true
          }
        ]
      }

      assert {:ok, %{"active_count" => 1, "entries" => [%{"disposition" => "reinforced"}]}} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "gtb_reinforce_#{i}",
                 [feishu_match]
               )
    end

    # Prove via PG (ctid, xmax) that exact replay and a 21st capped reinforcement
    # with an older/equal timestamp perform 0 SQL UPDATEs.
    %{rows: [[ctid_before, xmax_before]]} =
      Repo.query!(
        "SELECT ctid::text, xmax::text FROM triage_context_entries WHERE entry_id = $1",
        [superseded_new_id]
      )

    capped_21 = %{
      "kind" => "decision",
      "subject" => "发布日期",
      "value" => "每周五下午发布",
      "confidence" => "explicit",
      "source_refs" => ["feishu://con_fs/oc_rd/om_21"],
      "source_attribution" => [
        %{
          "source_ref" => "feishu://con_fs/oc_rd/om_21",
          "actor_id" => "feishu:ou_21",
          "message_ts" => "2026-12-02T10:00:20Z",
          "ts_verified" => true
        }
      ]
    }

    assert {:ok, %{"active_count" => 1, "entries" => [%{"disposition" => "duplicate"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_reinforce_21_noop",
               [capped_21]
             )

    %{rows: [[ctid_after, xmax_after]]} =
      Repo.query!(
        "SELECT ctid::text, xmax::text FROM triage_context_entries WHERE entry_id = $1",
        [superseded_new_id]
      )

    assert {ctid_after, xmax_after} == {ctid_before, xmax_before}

    %{rows: [[after_reinforce_us]]} =
      Repo.query!(
        "SELECT (extract(epoch FROM updated_at) * 1000000)::bigint FROM triage_context_entries WHERE entry_id = $1",
        [superseded_new_id]
      )

    assert after_reinforce_us == before_replay_us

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
    assert length(only_project.payload["source_refs"]) == 20
    assert hd(only_project.payload["source_refs"]) == "telegram://con_tg/-1001/42"
    assert "feishu://con_fs/oc_rd/om_9" in only_project.payload["source_refs"]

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

  test "source_attribution requires 1-to-1 correspondence with source_refs and incomplete multi-source timestamps cannot supersede" do
    base = %{
      "kind" => "project_fact",
      "subject" => "归因完整性",
      "value" => "初版值",
      "confidence" => "explicit",
      "source_refs" => ["slack://T1/C1/1"],
      "source_attribution" => [
        %{"source_ref" => "slack://T1/C1/1", "actor_id" => "U1", "message_ts" => "100"}
      ]
    }

    assert {:ok, %{"entries" => [%{"disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "attr_0", [
               base
             ])

    # Missing attribution entry for one of source_refs -> :invalid
    missing_ref_attr = %{
      base
      | "value" => "漏项归因",
        "source_refs" => ["slack://T1/C1/2", "slack://T1/C1/3"],
        "source_attribution" => [
          %{"source_ref" => "slack://T1/C1/2", "actor_id" => "U2", "message_ts" => "200"}
        ]
    }

    assert {:error, :invalid} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "attr_1", [
               missing_ref_attr
             ])

    # Duplicate source_ref inside source_attribution -> :invalid
    dup_ref_attr = %{
      base
      | "value" => "重复归因",
        "source_refs" => ["slack://T1/C1/2", "slack://T1/C1/3"],
        "source_attribution" => [
          %{"source_ref" => "slack://T1/C1/2", "actor_id" => "U2", "message_ts" => "200"},
          %{"source_ref" => "slack://T1/C1/2", "actor_id" => "U3", "message_ts" => "300"}
        ]
    }

    assert {:error, :invalid} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "attr_2", [
               dup_ref_attr
             ])

    # Multi-source candidate where 1 of 2 refs lacks message_ts -> complete?: false -> stale_ignored
    incomplete_ts = %{
      base
      | "value" => "缺时间多源覆盖",
        "source_refs" => ["slack://T1/C1/2", "slack://T1/C1/3"],
        "source_attribution" => [
          %{"source_ref" => "slack://T1/C1/2", "actor_id" => "U2", "message_ts" => "500"},
          %{"source_ref" => "slack://T1/C1/3", "actor_id" => "U3"}
        ]
    }

    assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "attr_3", [
               incomplete_ts
             ])

    # Multi-source candidate where ALL refs carry valid message_ts -> supersedes cleanly
    complete_ts = %{
      base
      | "value" => "全时间多源覆盖",
        "source_refs" => ["slack://T1/C1/2", "slack://T1/C1/3"],
        "source_attribution" => [
          %{"source_ref" => "slack://T1/C1/2", "actor_id" => "U2", "message_ts" => "500"},
          %{"source_ref" => "slack://T1/C1/3", "actor_id" => "U3", "message_ts" => "600"}
        ]
    }

    assert {:ok, %{"entries" => [%{"disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "attr_4", [
               complete_ts
             ])

    # Duplicate source_refs: ["r", "r"] rejected as :invalid.
    assert {:error, :invalid} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "attr_dup",
               [
                 %{
                   base
                   | "value" => "重复引用数组",
                     "source_refs" => ["slack://T1/C1/dup", "slack://T1/C1/dup"],
                     "source_attribution" => [
                       %{
                         "source_ref" => "slack://T1/C1/dup",
                         "actor_id" => "U2",
                         "message_ts" => "900"
                       }
                     ]
                 }
               ]
             )

    # Explicit knowledge_scope: "unattributed" returns not_retained even with newer attribution.
    assert {:ok, %{"active_count" => 0, "entries" => [%{"disposition" => "not_retained"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "attr_un", [
               %{
                 base
                 | "value" => "无归因覆盖尝试",
                   "source_refs" => ["slack://T1/C1/un"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "slack://T1/C1/un",
                       "actor_id" => "U2",
                       "message_ts" => "999"
                     }
                   ]
               }
               |> Map.put("knowledge_scope", "unattributed")
             ])

    # Refs-only active row (source_attribution: nil) has unknown watermark -> conflict returns stale_ignored.
    assert {:ok, %{"entries" => [%{"disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "refs_only_1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "无归因活跃行",
                   "value" => "仅引用初值",
                   "confidence" => "explicit",
                   "source_refs" => ["slack://T1/C1/ro1"]
                 }
               ]
             )

    assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "refs_only_2",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "无归因活跃行",
                   "value" => "试图覆盖无归因行",
                   "confidence" => "explicit",
                   "source_refs" => ["slack://T1/C1/ro2"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "slack://T1/C1/ro2",
                       "actor_id" => "U2",
                       "message_ts" => "999"
                     }
                   ]
                 }
               ]
             )
  end

  test "inferred never raises watermark, missing/invalid/tied timestamps never supersede, and timestamp units truncate to ms" do
    # 1. explicit A@10 -> inferred A@30 -> explicit B@20: inferred is rejected first
    # so watermark stays at 10s and B@20 supersedes A@10.
    explicit_a = %{
      "kind" => "project_fact",
      "subject" => "值班窗口",
      "value" => "A方案",
      "confidence" => "explicit",
      "source_refs" => ["slack://T1/C1/10"],
      "source_attribution" => [
        %{"source_ref" => "slack://T1/C1/10", "actor_id" => "U1", "message_ts" => 10}
      ]
    }

    inferred_a = %{
      "kind" => "project_fact",
      "subject" => "值班窗口",
      "value" => "A方案",
      "confidence" => "inferred",
      "source_refs" => ["slack://T1/C1/30"],
      "source_attribution" => [
        %{"source_ref" => "slack://T1/C1/30", "actor_id" => "U2", "message_ts" => 30}
      ]
    }

    explicit_b = %{
      "kind" => "project_fact",
      "subject" => "值班窗口",
      "value" => "B方案",
      "confidence" => "explicit",
      "source_refs" => ["slack://T1/C1/20"],
      "source_attribution" => [
        %{"source_ref" => "slack://T1/C1/20", "actor_id" => "U3", "message_ts" => 20}
      ]
    }

    assert {:ok, %{"entries" => [%{"disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "b1", [
               explicit_a
             ])

    assert {:ok, %{"entries" => [%{"disposition" => "not_retained"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "b2", [
               inferred_a
             ])

    assert {:ok, %{"entries" => [%{"disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "b3", [
               explicit_b
             ])

    # 2. Missing timestamp, decimal-millis string, or exact millisecond tie never supersede.
    for {tag, ts} <- [
          {"missing", nil},
          {"decimal_millis", "1700000000000.5"},
          {"exact_tie_ms", "1970-01-01T00:00:20.000Z"}
        ] do
      cand =
        %{
          "kind" => "project_fact",
          "subject" => "值班窗口",
          "value" => "非法覆盖-#{tag}",
          "confidence" => "explicit",
          "source_refs" => ["slack://T1/C1/#{tag}"]
        }
        |> then(fn m ->
          if is_nil(ts) do
            m
          else
            Map.put(m, "source_attribution", [
              %{"source_ref" => "slack://T1/C1/#{tag}", "actor_id" => "U9", "message_ts" => ts}
            ])
          end
        end)

      assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
               TriageProductRuntime.record_group_triage_context(
                 "project-1",
                 "agent-1",
                 "b_reject_#{tag}",
                 [cand]
               )
    end

    # 3. Slack decimal seconds truncates to ms (1700000000.123999 -> 1700000000123, NOT 124),
    # and microsecond integer 1700000000123999 also truncates to 1700000000123 (tie -> stale_ignored).
    slack_ts = %{
      "kind" => "project_fact",
      "subject" => "值班窗口",
      "value" => "C方案",
      "confidence" => "explicit",
      "source_refs" => ["slack://T1/C1/slack-trunc"],
      "source_attribution" => [
        %{
          "source_ref" => "slack://T1/C1/slack-trunc",
          "actor_id" => "U4",
          "message_ts" => "1700000000.123999"
        }
      ]
    }

    assert {:ok, %{"entries" => [%{"disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "b_slack", [
               slack_ts
             ])

    micro_tie = %{
      "kind" => "project_fact",
      "subject" => "值班窗口",
      "value" => "D方案",
      "confidence" => "explicit",
      "source_refs" => ["slack://T1/C1/micro-tie"],
      "source_attribution" => [
        %{
          "source_ref" => "slack://T1/C1/micro-tie",
          "actor_id" => "U5",
          "message_ts" => 1_700_000_000_123_999
        }
      ]
    }

    assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "b_micro", [
               micro_tie
             ])

    # 4. Legacy row without evidence_at_ms falls back to payload["source_attribution"].
    legacy_subject_key =
      Crypto.hex([
        "triage-context-subject-v1",
        <<0>>,
        "project_fact",
        <<0>>,
        "project",
        <<0>>,
        "project-1",
        <<0>>,
        "legacy topic"
      ])

    Repo.query!(
      """
      INSERT INTO triage_context_entries
        (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
         state, payload, next_check_at, inserted_at, updated_at)
      VALUES ($1, 'project-1', 'agent-1', 'project_fact', $2, $3, $4, 'active', $5, NULL, now(), now())
      """,
      [
        "legacy-entry",
        legacy_subject_key,
        Crypto.hex(["triage-context-value-v1", <<0>>, "legacy-v1"]),
        Crypto.hex(["triage-context-evidence-v1", <<0>>, "1:r;"]),
        %{
          "subject" => "legacy topic",
          "value" => "legacy-v1",
          "confidence" => "explicit",
          "knowledge_scope" => "project",
          "source_refs" => ["slack://T1/C1/1"],
          "source_attribution" => [
            %{"source_ref" => "slack://T1/C1/1", "actor_id" => "U1", "message_ts" => "500"}
          ]
        }
      ]
    )

    older_vs_legacy = %{
      "kind" => "project_fact",
      "subject" => "legacy topic",
      "value" => "older-v0",
      "confidence" => "explicit",
      "source_refs" => ["slack://T1/C1/0"],
      "source_attribution" => [
        %{"source_ref" => "slack://T1/C1/0", "actor_id" => "U1", "message_ts" => "400"}
      ]
    }

    assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "b_leg", [
               older_vs_legacy
             ])
  end

  test "concurrent dual-connection inserts, corrections, reversed multi-subject batches, and N-1 mixed-version races serialize cleanly" do
    # 1. Real production advisory-lock contention across two distinct pg_backend_pid() connections:
    # t1 runs the real record_group_triage_context inside an outer transaction and pauses before
    # commit; t2 calls record_group_triage_context on a second PG backend and genuinely blocks on
    # the production advisory lock (verified via pg_locks + pg_blocking_pids, zero manual locks!).
    c1 = %{
      "kind" => "decision",
      "subject" => "并发主题",
      "value" => "较早值",
      "confidence" => "explicit",
      "source_refs" => ["slack://T1/C1/conc-1"],
      "source_attribution" => [
        %{"source_ref" => "slack://T1/C1/conc-1", "actor_id" => "U1", "message_ts" => "100"}
      ]
    }

    c2 = %{
      "kind" => "decision",
      "subject" => "并发主题",
      "value" => "较新值",
      "confidence" => "explicit",
      "source_refs" => ["slack://T1/C1/conc-2"],
      "source_attribution" => [
        %{"source_ref" => "slack://T1/C1/conc-2", "actor_id" => "U2", "message_ts" => "200"}
      ]
    }

    parent = self()

    t1 =
      Task.async(fn ->
        Repo.transaction(fn ->
          %{rows: [[pg_pid]]} = Repo.query!("SELECT pg_backend_pid()")

          {:ok, res} =
            TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "conc_b1", [
              c1
            ])

          send(parent, {:t1_holding_lock, pg_pid})
          receive do: (:release_t1 -> :ok)
          {pg_pid, res}
        end)
      end)

    pg_pid_1 = receive do: ({:t1_holding_lock, pid} -> pid)

    t2 =
      Task.async(fn ->
        Repo.transaction(fn ->
          %{rows: [[pg_pid]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:t2_started, pg_pid})

          {:ok, res} =
            TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "conc_b2", [
              c2
            ])

          {pg_pid, res}
        end)
      end)

    pg_pid_2 = receive do: ({:t2_started, pid} -> pid)
    assert pg_pid_1 != pg_pid_2

    assert :blocked == wait_for_pg_blocker(pg_pid_2, pg_pid_1, "advisory", 2_000)

    send(t1.pid, :release_t1)

    assert {:ok, {^pg_pid_1, %{"entries" => [%{"disposition" => "created"}]}}} =
             Task.await(t1, :infinity)

    assert {:ok, {^pg_pid_2, %{"entries" => [%{"disposition" => "superseded"}]}}} =
             Task.await(t2, :infinity)

    assert {:ok, [winner]} =
             TriageProductRuntime.list_active_context("project-1", query: "并发主题")

    assert winner.payload["value"] == "较新值"

    # 2. Concurrent corrections A -> B vs A -> C without dropped batches.
    cb = %{
      c2
      | "value" => "改口B",
        "source_refs" => ["slack://T1/C1/conc-b"],
        "source_attribution" => [
          %{"source_ref" => "slack://T1/C1/conc-b", "actor_id" => "U3", "message_ts" => "300"}
        ]
    }

    cc = %{
      c2
      | "value" => "改口C",
        "source_refs" => ["slack://T1/C1/conc-c"],
        "source_attribution" => [
          %{"source_ref" => "slack://T1/C1/conc-c", "actor_id" => "U4", "message_ts" => "400"}
        ]
    }

    tb =
      Task.async(fn ->
        TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "conc_bb", [cb])
      end)

    tc =
      Task.async(fn ->
        TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "conc_bc", [cc])
      end)

    assert {:ok, _} = Task.await(tb, :infinity)
    assert {:ok, _} = Task.await(tc, :infinity)

    assert {:ok, [after_corr]} =
             TriageProductRuntime.list_active_context("project-1", query: "并发主题")

    assert after_corr.payload["value"] == "改口C"

    # 3. Reversed multi-subject batches [S1, S2] vs [S2, S1] complete with zero deadlock.
    s1 = %{
      "kind" => "project_fact",
      "subject" => "死锁测试甲",
      "value" => "甲值",
      "confidence" => "explicit",
      "source_refs" => ["slack://T1/C1/s1"]
    }

    s2 = %{
      "kind" => "project_fact",
      "subject" => "死锁测试乙",
      "value" => "乙值",
      "confidence" => "explicit",
      "source_refs" => ["slack://T1/C1/s2"]
    }

    td1 =
      Task.async(fn ->
        TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "dl_1", [s1, s2])
      end)

    td2 =
      Task.async(fn ->
        TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "dl_2", [s2, s1])
      end)

    assert {:ok, _} = Task.await(td1, :infinity)
    assert {:ok, _} = Task.await(td2, :infinity)

    # 4. Serial N-1 reinforcement (appends A@30 to source_attribution without bumping
    # cached evidence_at_ms=10): B@20 must return stale_ignored, then C@40 supersedes.
    assert {:ok, %{"entries" => [%{"entry_id" => n1_id, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "n1_seed", [
               %{
                 "kind" => "project_fact",
                 "subject" => "混版水位测试",
                 "value" => "A值",
                 "confidence" => "explicit",
                 "source_refs" => ["slack://T1/C1/n1-a10"],
                 "source_attribution" => [
                   %{
                     "source_ref" => "slack://T1/C1/n1-a10",
                     "actor_id" => "U1",
                     "message_ts" => "10"
                   }
                 ]
               }
             ])

    # Simulate N-1 node reinforcing A with A@30 without touching evidence_at_ms.
    Repo.query!(
      """
      UPDATE triage_context_entries
      SET payload = jsonb_set(
        jsonb_set(
          payload,
          '{source_refs}',
          (payload->'source_refs') || '["slack://T1/C1/n1-a30"]'::jsonb
        ),
        '{source_attribution}',
        (payload->'source_attribution') || '[{"source_ref":"slack://T1/C1/n1-a30","actor_id":"U2","message_ts":"30"}]'::jsonb
      )
      WHERE entry_id = $1
      """,
      [n1_id]
    )

    assert {:ok, %{"entries" => [%{"disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "n1_b20", [
               %{
                 "kind" => "project_fact",
                 "subject" => "混版水位测试",
                 "value" => "B值",
                 "confidence" => "explicit",
                 "source_refs" => ["slack://T1/C1/n1-b20"],
                 "source_attribution" => [
                   %{
                     "source_ref" => "slack://T1/C1/n1-b20",
                     "actor_id" => "U3",
                     "message_ts" => "20"
                   }
                 ]
               }
             ])

    assert {:ok, %{"entries" => [%{"disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "n1_c40", [
               %{
                 "kind" => "project_fact",
                 "subject" => "混版水位测试",
                 "value" => "C值",
                 "confidence" => "explicit",
                 "source_refs" => ["slack://T1/C1/n1-c40"],
                 "source_attribution" => [
                   %{
                     "source_ref" => "slack://T1/C1/n1-c40",
                     "actor_id" => "U4",
                     "message_ts" => "40"
                   }
                 ]
               }
             ])

    # 5. Concurrent N-1 uncommitted FOR UPDATE reinforcement:
    # conn1 holds row lock FOR UPDATE and appends A@30; conn2 calls record_group_triage_context(B@20)
    # and blocks on conn1's row lock; once conn1 commits, conn2 re-reads fresh payload and returns stale_ignored!
    assert {:ok, %{"entries" => [%{"entry_id" => race_id, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "n1_r0", [
               %{
                 "kind" => "project_fact",
                 "subject" => "并发混版行锁",
                 "value" => "A初值",
                 "confidence" => "explicit",
                 "source_refs" => ["slack://T1/C1/nr-a10"],
                 "source_attribution" => [
                   %{
                     "source_ref" => "slack://T1/C1/nr-a10",
                     "actor_id" => "U1",
                     "message_ts" => "10"
                   }
                 ]
               }
             ])

    n1_tx =
      Task.async(fn ->
        Repo.transaction(fn ->
          %{rows: [[pg_pid]]} = Repo.query!("SELECT pg_backend_pid()")

          Repo.query!(
            "SELECT entry_id FROM triage_context_entries WHERE entry_id = $1 AND state = 'active' FOR UPDATE",
            [race_id]
          )

          Repo.query!(
            """
            UPDATE triage_context_entries
            SET payload = jsonb_set(
              jsonb_set(
                payload,
                '{source_refs}',
                (payload->'source_refs') || '["slack://T1/C1/nr-a30"]'::jsonb
              ),
              '{source_attribution}',
              (payload->'source_attribution') || '[{"source_ref":"slack://T1/C1/nr-a30","actor_id":"U2","message_ts":"30"}]'::jsonb
            )
            WHERE entry_id = $1
            """,
            [race_id]
          )

          send(parent, {:n1_row_locked, pg_pid})
          receive do: (:commit_n1 -> :ok)
          pg_pid
        end)
      end)

    n1_pid = receive do: ({:n1_row_locked, pid} -> pid)

    n_tx =
      Task.async(fn ->
        Repo.transaction(fn ->
          %{rows: [[pg_pid]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:n_started, pg_pid})

          {:ok, res} =
            TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "n1_r_b20", [
              %{
                "kind" => "project_fact",
                "subject" => "并发混版行锁",
                "value" => "B覆盖值",
                "confidence" => "explicit",
                "source_refs" => ["slack://T1/C1/nr-b20"],
                "source_attribution" => [
                  %{
                    "source_ref" => "slack://T1/C1/nr-b20",
                    "actor_id" => "U3",
                    "message_ts" => "20"
                  }
                ]
              }
            ])

          {pg_pid, res}
        end)
      end)

    n_pid = receive do: ({:n_started, pid} -> pid)
    assert n1_pid != n_pid

    assert :blocked == wait_for_pg_blocker(n_pid, n1_pid, nil, 2_000)

    send(n1_tx.pid, :commit_n1)

    assert {:ok, ^n1_pid} = Task.await(n1_tx, :infinity)

    assert {:ok, {^n_pid, %{"entries" => [%{"disposition" => "stale_ignored"}]}}} =
             Task.await(n_tx, :infinity)

    assert {:ok, [preserved]} =
             TriageProductRuntime.list_active_context("project-1", query: "并发混版行锁")

    assert preserved.payload["value"] == "A初值"
    assert "slack://T1/C1/nr-a30" in preserved.payload["source_refs"]

    # 6. Non-Slack ts_verified persistence & N-1 synthetic-timestamp contrast tests:
    # (a) N-1 persisted Feishu active row (no ts_verified) cannot be superseded by verified B@20.
    assert {:ok, %{"entries" => [%{"entry_id" => fs_n1_id, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "fs_n1_0", [
               %{
                 "kind" => "project_fact",
                 "subject" => "飞书旧行未验证",
                 "value" => "N1飞书旧值",
                 "confidence" => "explicit",
                 "source_refs" => ["feishu://con_fs/oc_1/om_10"],
                 "source_attribution" => [
                   %{
                     "source_ref" => "feishu://con_fs/oc_1/om_10",
                     "actor_id" => "feishu:ou_1",
                     "message_ts" => "10"
                   }
                 ]
               }
             ])

    assert {:ok, %{"entries" => [%{"entry_id" => ^fs_n1_id, "disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "fs_n1_1", [
               %{
                 "kind" => "project_fact",
                 "subject" => "飞书旧行未验证",
                 "value" => "N验证新值",
                 "confidence" => "explicit",
                 "source_refs" => ["feishu://con_fs/oc_1/om_20"],
                 "source_attribution" => [
                   %{
                     "source_ref" => "feishu://con_fs/oc_1/om_20",
                     "actor_id" => "feishu:ou_2",
                     "message_ts" => "20",
                     "ts_verified" => true
                   }
                 ]
               }
             ])

    # (b) N-1 appends an unverified Feishu attribution onto N's verified active row -> B@20 stale_ignored.
    assert {:ok, %{"entries" => [%{"entry_id" => fs_mix_id, "disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "fs_mix_0",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "飞书混版追加",
                   "value" => "已验证初值",
                   "confidence" => "explicit",
                   "source_refs" => ["feishu://con_fs/oc_2/om_10"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "feishu://con_fs/oc_2/om_10",
                       "actor_id" => "feishu:ou_1",
                       "message_ts" => "10",
                       "ts_verified" => true
                     }
                   ]
                 }
               ]
             )

    Repo.query!(
      """
      UPDATE triage_context_entries
      SET payload = jsonb_set(
        jsonb_set(
          payload,
          '{source_refs}',
          (payload->'source_refs') || '["feishu://con_fs/oc_2/om_15"]'::jsonb
        ),
        '{source_attribution}',
        (payload->'source_attribution') || '[{"source_ref":"feishu://con_fs/oc_2/om_15","actor_id":"feishu:ou_n1","message_ts":"15"}]'::jsonb
      )
      WHERE entry_id = $1
      """,
      [fs_mix_id]
    )

    assert {:ok, %{"entries" => [%{"entry_id" => ^fs_mix_id, "disposition" => "stale_ignored"}]}} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "fs_mix_1",
               [
                 %{
                   "kind" => "project_fact",
                   "subject" => "飞书混版追加",
                   "value" => "被未验证追加阻断",
                   "confidence" => "explicit",
                   "source_refs" => ["feishu://con_fs/oc_2/om_20"],
                   "source_attribution" => [
                     %{
                       "source_ref" => "feishu://con_fs/oc_2/om_20",
                       "actor_id" => "feishu:ou_2",
                       "message_ts" => "20",
                       "ts_verified" => true
                     }
                   ]
                 }
               ]
             )

    # (c) Positive contrast: both Feishu active row and incoming B@20 carry ts_verified: true -> superseded!
    assert {:ok, %{"entries" => [%{"disposition" => "created"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "fs_ok_0", [
               %{
                 "kind" => "project_fact",
                 "subject" => "飞书双向已验证",
                 "value" => "初值10",
                 "confidence" => "explicit",
                 "source_refs" => ["feishu://con_fs/oc_3/om_10"],
                 "source_attribution" => [
                   %{
                     "source_ref" => "feishu://con_fs/oc_3/om_10",
                     "actor_id" => "feishu:ou_1",
                     "message_ts" => "10",
                     "ts_verified" => true
                   }
                 ]
               }
             ])

    assert {:ok, %{"entries" => [%{"disposition" => "superseded"}]}} =
             TriageProductRuntime.record_group_triage_context("project-1", "agent-1", "fs_ok_1", [
               %{
                 "kind" => "project_fact",
                 "subject" => "飞书双向已验证",
                 "value" => "新值20",
                 "confidence" => "explicit",
                 "source_refs" => ["feishu://con_fs/oc_3/om_20"],
                 "source_attribution" => [
                   %{
                     "source_ref" => "feishu://con_fs/oc_3/om_20",
                     "actor_id" => "feishu:ou_2",
                     "message_ts" => "20",
                     "ts_verified" => true
                   }
                 ]
               }
             ])
  end

  defp wait_for_pg_blocker(_waiter_pid, _blocker_pid, _locktype, 0), do: :not_blocked

  defp wait_for_pg_blocker(waiter_pid, blocker_pid, locktype, attempts) do
    %{rows: [[blocked?]]} =
      Repo.query!(
        """
        SELECT ($2 = ANY(pg_blocking_pids($1)))
           AND ($3::text IS NULL OR EXISTS (
             SELECT 1 FROM pg_locks
             WHERE pid = $1 AND NOT granted AND locktype = $3
           ))
        """,
        [waiter_pid, blocker_pid, locktype]
      )

    if blocked? do
      :blocked
    else
      :erlang.yield()
      wait_for_pg_blocker(waiter_pid, blocker_pid, locktype, attempts - 1)
    end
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
