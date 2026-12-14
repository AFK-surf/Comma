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

  test "group triage auto-activates explicit new entries, preserves provenance, rejects conflicts/inferred, and filters SQL reads before LIMIT" do
    # 1. Seed a project-scoped decision via group triage and a person-scoped row in the table.
    initial_decision = %{
      "kind" => "decision",
      "subject" => "发布日期",
      "value" => "每周一上午发布",
      "confidence" => "explicit",
      "source_refs" => ["slack://T1/C1/1/2"],
      "source_attribution" => [
        %{"source_ref" => "slack://T1/C1/1/2", "actor_id" => "U_LEAD", "message_ts" => "2"}
      ]
    }

    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [%{"state" => "active", "disposition" => "created"}]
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

    # 2. A conflicting Telegram candidate for the same topic hashes to the exact
    # same project subject_key; it would never take effect, so nothing is written
    # and the 1 active project row stays.
    tg_conflict = %{
      "kind" => "decision",
      "subject" => "发布日期",
      "value" => "每周五下午发布",
      "confidence" => "explicit",
      "source_refs" => ["telegram://con_tg/-1001/42"],
      "source_attribution" => [
        %{
          "source_ref" => "telegram://con_tg/-1001/42",
          "actor_id" => "telegram:u42",
          "message_ts" => "42"
        }
      ]
    }

    assert {:ok,
            %{
              "active_count" => 0,
              "entries" => [%{"state" => "ignored", "disposition" => "not_retained"}]
            }} =
             TriageProductRuntime.record_group_triage_context(
               "project-1",
               "agent-1",
               "gtb_conflict",
               [tg_conflict]
             )

    %{rows: active_project_rows} =
      Repo.query!("""
      SELECT subject_key, payload->>'value'
      FROM triage_context_entries
      WHERE project_id = 'project-1' AND kind = 'decision'
        AND state = 'active' AND payload->>'knowledge_scope' = 'project'
      """)

    assert [[_slack_subject_key, "每周一上午发布"]] = active_project_rows

    assert %{rows: []} =
             Repo.query!("""
             SELECT 1 FROM triage_context_entries
             WHERE project_id = 'project-1' AND state = 'proposed'
             """)

    # 3. Twenty matching Feishu reinforcements keep the entry active and NEVER
    # evict the original establishing Slack source_ref or its author attribution.
    for i <- 1..20 do
      feishu_match = %{
        "kind" => "decision",
        "subject" => "发布日期",
        "value" => "每周一上午发布",
        "confidence" => "explicit",
        "source_refs" => ["feishu://con_fs/oc_rd/om_#{i}"],
        "source_attribution" => [
          %{
            "source_ref" => "feishu://con_fs/oc_rd/om_#{i}",
            "actor_id" => "feishu:ou_#{i}",
            "message_ts" =>
              "2026-12-02T10:00:#{String.pad_leading(Integer.to_string(i), 2, "0")}Z"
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
    assert only_project.payload["value"] == "每周一上午发布"
    assert length(only_project.payload["source_refs"]) == 20
    assert hd(only_project.payload["source_refs"]) == "slack://T1/C1/1/2"
    assert "feishu://con_fs/oc_rd/om_9" in only_project.payload["source_refs"]

    assert Enum.any?(
             only_project.payload["source_attribution"] || [],
             &(&1["source_ref"] == "slack://T1/C1/1/2")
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
