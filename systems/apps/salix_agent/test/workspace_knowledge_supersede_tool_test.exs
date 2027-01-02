defmodule SalixAgent.WorkspaceKnowledgeSupersedeToolTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.Tools.WorkspaceKnowledge
  alias SalixStore.{Ids, Repo}

  defmodule StubScope do
    @behaviour SalixAgent.Ports.WorkspaceKnowledgeScope

    @impl true
    def resolve_workspace_knowledge_scope(tenant_id, group_id, agent_id) do
      case SystemsRuntime.get_env(:salix_agent, :wk_sup_test_scopes, %{}) do
        %{{^tenant_id, ^group_id, ^agent_id} => result} -> result
        _ -> :none
      end
    end
  end

  defmodule StubGroupContext do
    def get(group_id, tenant_id) do
      case SystemsRuntime.get_env(:salix_agent, :wk_sup_test_groups, %{}) do
        %{{^tenant_id, ^group_id} => record} -> {:ok, record}
        _ -> {:error, :not_found}
      end
    end
  end

  @envs [
    :workspace_knowledge_scope,
    :wk_sup_test_scopes,
    :wk_sup_test_groups,
    :group_context_mod
  ]

  setup do
    Repo.query!("TRUNCATE triage_context_entries")
    saved = Map.new(@envs, &{&1, SystemsRuntime.get_env(:salix_agent, &1)})

    {ctx_a, proj_a, _} = make_actor("a")
    {ctx_b, proj_b, _} = make_actor("b")

    SystemsRuntime.put_env(:salix_agent, :workspace_knowledge_scope, StubScope)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, StubGroupContext)

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> SystemsRuntime.delete_env(:salix_agent, k)
        {k, v} -> SystemsRuntime.put_env(:salix_agent, k, v)
      end)
    end)

    %{ctx_a: ctx_a, proj_a: proj_a, ctx_b: ctx_b, proj_b: proj_b}
  end

  test "record/2 exposes superseded_entry_id and cross-subject/kind supersede leaves one active entry in search",
       %{ctx_a: ctx_a} do
    base_ms = SystemsClock.system_time(:millisecond) - 60_000

    created =
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "Acme pending approval",
          "value" => "Waiting on legal review",
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_1", "timestamp" => base_ms}]
        },
        ctx_a
      )
      |> Jason.decode!()

    assert created["disposition"] == "created"
    refute Map.has_key?(created, "superseded_entry_id")

    found_before =
      WorkspaceKnowledge.search(%{"query" => "Acme", "limit" => 10}, ctx_a) |> Jason.decode!()

    assert [%{"entry_id" => old_id, "kind" => "project_fact"}] = found_before["entries"]

    superseded =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "Acme",
          "value" => "Archived after legal sign-off",
          "supersedes_entry_id" => old_id,
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_2", "timestamp" => base_ms + 5_000}]
        },
        ctx_a
      )
      |> Jason.decode!()

    assert superseded["disposition"] == "superseded"
    assert superseded["state"] == "active"
    assert superseded["superseded_entry_id"] == old_id
    assert superseded["superseded_entry_ids"] == [old_id]

    # Dual supersede into an occupied slot surfaces both IDs in superseded_entry_ids
    other =
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "Northwind rollout",
          "value" => "Stage 1",
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_3", "timestamp" => base_ms + 6_000}]
        },
        ctx_a
      )
      |> Jason.decode!()

    dual =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "Acme",
          "value" => "Consolidated with Northwind",
          "supersedes_entry_id" => other["entry_id"],
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_4", "timestamp" => base_ms + 10_000}]
        },
        ctx_a
      )
      |> Jason.decode!()

    assert dual["disposition"] == "superseded"
    assert dual["superseded_entry_id"] == other["entry_id"]
    assert dual["superseded_entry_ids"] == [other["entry_id"], superseded["entry_id"]]

    found_after =
      WorkspaceKnowledge.search(%{"query" => "Acme", "limit" => 10}, ctx_a) |> Jason.decode!()

    assert [
             %{
               "entry_id" => new_id,
               "kind" => "decision",
               "subject" => "Acme",
               "value" => "Consolidated with Northwind"
             }
           ] = found_after["entries"]

    assert new_id == dual["entry_id"]
    assert new_id != old_id
  end

  test "cross-project supersedes_entry_id is isolated and ignored", %{ctx_a: ctx_a, ctx_b: ctx_b} do
    base_ms = SystemsClock.system_time(:millisecond) - 60_000

    entry_a =
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "Release owner",
          "value" => "Alice",
          "sources" => [%{"ref" => "feishu://imc1/oc_a/om_1", "timestamp" => base_ms}]
        },
        ctx_a
      )
      |> Jason.decode!()

    attempt_b =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "Release owner",
          "value" => "Bob",
          "supersedes_entry_id" => entry_a["entry_id"],
          "sources" => [%{"ref" => "feishu://imc1/oc_b/om_2", "timestamp" => base_ms + 5_000}]
        },
        ctx_b
      )
      |> Jason.decode!()

    assert attempt_b["disposition"] == "stale_ignored"
    assert attempt_b["state"] == "ignored"
    assert attempt_b["reason"] == "target_not_found"
    refute Map.has_key?(attempt_b, "active_entry_id")
    refute Map.has_key?(attempt_b, "superseded_by")
    refute Map.has_key?(attempt_b, "superseded_entry_id")

    found_a = WorkspaceKnowledge.search(%{"limit" => 10}, ctx_a) |> Jason.decode!()
    assert [%{"entry_id" => id_a, "value" => "Alice"}] = found_a["entries"]
    assert id_a == entry_a["entry_id"]

    found_b = WorkspaceKnowledge.search(%{"limit" => 10}, ctx_b) |> Jason.decode!()
    assert found_b["entries"] == []
  end

  test "cross-kind supersede between follow_up and decision via supersedes_entry_id", %{
    ctx_a: ctx_a,
    ctx_b: ctx_b
  } do
    now_ms = SystemsClock.system_time(:millisecond)
    base_ms = now_ms - 60_000
    next_ms = now_ms + 3_600_000

    fu =
      WorkspaceKnowledge.record(
        %{
          "kind" => "follow_up",
          "subject" => "Beta rollout",
          "value" => "Wait for QA sign-off",
          "next_check_at" => next_ms,
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_fu1", "timestamp" => base_ms}]
        },
        ctx_a
      )
      |> Jason.decode!()

    assert fu["disposition"] == "created"

    dec =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "Beta rollout",
          "value" => "Shipped to 100% after QA sign-off",
          "supersedes_entry_id" => fu["entry_id"],
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_fu2", "timestamp" => base_ms + 5_000}]
        },
        ctx_a
      )
      |> Jason.decode!()

    assert dec["disposition"] == "superseded"
    assert dec["superseded_entry_id"] == fu["entry_id"]
    refute Map.has_key?(dec, "next_check_at")

    fu2 =
      WorkspaceKnowledge.record(
        %{
          "kind" => "follow_up",
          "subject" => "Beta rollout",
          "value" => "Verify 24h error budget",
          "next_check_at" => next_ms + 86_400_000,
          "supersedes_entry_id" => dec["entry_id"],
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_fu3", "timestamp" => base_ms + 10_000}]
        },
        ctx_a
      )
      |> Jason.decode!()

    assert fu2["disposition"] == "superseded"
    assert fu2["superseded_entry_id"] == dec["entry_id"]
    assert is_binary(fu2["next_check_at"])

    found = WorkspaceKnowledge.search(%{"query" => "Beta rollout"}, ctx_a) |> Jason.decode!()
    assert [%{"entry_id" => id, "kind" => "follow_up", "next_check_at" => _}] = found["entries"]
    assert id == fu2["entry_id"]

    old = fu["entry_id"]
    direct = dec["entry_id"]
    args = %{"entry_id" => old, "next_check_at" => next_ms}

    correction = %{
      "kind" => "follow_up",
      "subject" => "Beta rollout",
      "value" => "Check logs",
      "next_check_at" => next_ms,
      "supersedes_entry_id" => old,
      "sources" => [%{"ref" => "feishu://imc1/oc_1/om_fu4", "timestamp" => base_ms + 15_000}]
    }

    record = WorkspaceKnowledge.record(correction, ctx_a) |> Jason.decode!()
    defer = WorkspaceKnowledge.defer(args, ctx_a) |> Jason.decode!()
    assert record["entry_id"] == id
    assert defer["entry_id"] == old

    for receipt <- [record, defer] do
      assert %{
               "disposition" => "stale_ignored",
               "state" => "ignored",
               "reason" => "target_superseded",
               "superseded_by" => ^direct,
               "active_entry_id" => ^id
             } = receipt
    end

    for receipt <- [
          WorkspaceKnowledge.record(correction, ctx_b),
          WorkspaceKnowledge.defer(args, ctx_b)
        ] do
      assert Jason.decode!(receipt) |> Map.drop(["subject"]) ==
               %{
                 "disposition" => "stale_ignored",
                 "state" => "ignored",
                 "reason" => "target_not_found",
                 "entry_id" => old
               }
    end

    WorkspaceKnowledge.resolve(%{"entry_id" => id}, ctx_a)
    resolved = WorkspaceKnowledge.defer(%{args | "entry_id" => id}, ctx_a) |> Jason.decode!()
    assert resolved["reason"] == "target_resolved"
    refute Map.has_key?(resolved, "active_entry_id")

    reopened =
      WorkspaceKnowledge.record(Map.delete(correction, "supersedes_entry_id"), ctx_a)
      |> Jason.decode!()

    assert reopened["disposition"] == "created"

    for previous <- [id, old] do
      receipt =
        WorkspaceKnowledge.defer(%{args | "entry_id" => previous}, ctx_a) |> Jason.decode!()

      assert receipt["active_entry_id"] == reopened["entry_id"]
    end
  end

  test "record/2 merge_entry_ids atomically deduplicates without sources, supports appending a new source, validates bounds/mutual-exclusion, and isolates projects",
       %{ctx_a: ctx_a, ctx_b: ctx_b} do
    base_ms = SystemsClock.system_time(:millisecond) - 120_000

    e1 =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "客户周报模板 A",
          "value" => "周五三段结构",
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_m1", "timestamp" => base_ms}]
        },
        ctx_a
      )
      |> Jason.decode!()

    e2 =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "客户周报模板 B",
          "value" => "禁贴原始日志",
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_m2", "timestamp" => base_ms + 5_000}]
        },
        ctx_a
      )
      |> Jason.decode!()

    e3 =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "客户周报模板 C",
          "value" => "外发前人工确认",
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_m3", "timestamp" => base_ms + 10_000}]
        },
        ctx_a
      )
      |> Jason.decode!()

    # Pure dedup omitting sources preserves all 3 original sources
    merged =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "客户周报规范",
          "value" => "周五三段结构，禁贴原始日志，外发前人工确认",
          "merge_entry_ids" => [e1["entry_id"], e2["entry_id"], e3["entry_id"]]
        },
        ctx_a
      )
      |> Jason.decode!()

    assert merged["disposition"] == "superseded"
    assert merged["state"] == "active"
    assert merged["superseded_entry_ids"] == [e1["entry_id"], e2["entry_id"], e3["entry_id"]]

    found = WorkspaceKnowledge.search(%{"limit" => 10}, ctx_a) |> Jason.decode!()
    assert [entry] = found["entries"]
    assert entry["entry_id"] == merged["entry_id"]

    assert Enum.sort(entry["source_refs"]) == [
             "feishu://imc1/oc_1/om_m1",
             "feishu://imc1/oc_1/om_m2",
             "feishu://imc1/oc_1/om_m3"
           ]

    # Mutual exclusion, <2 IDs, duplicate IDs raise
    assert_raise RuntimeError, ~r/mutually exclusive/, fn ->
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "X",
          "value" => "Y",
          "supersedes_entry_id" => merged["entry_id"],
          "merge_entry_ids" => [merged["entry_id"], e1["entry_id"]]
        },
        ctx_a
      )
    end

    assert_raise RuntimeError, ~r/2\.\.10/, fn ->
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "X",
          "value" => "Y",
          "merge_entry_ids" => [merged["entry_id"]]
        },
        ctx_a
      )
    end

    assert_raise RuntimeError, ~r/2\.\.10/, fn ->
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "X",
          "value" => "Y",
          "merge_entry_ids" => [merged["entry_id"], merged["entry_id"]]
        },
        ctx_a
      )
    end

    # Cross-project merge_entry_ids returns stale_ignored and preserves ctx_a's entry
    other_b =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "项目 B 规则",
          "value" => "B",
          "sources" => [%{"ref" => "feishu://imc1/oc_b/om_b1", "timestamp" => base_ms}]
        },
        ctx_b
      )
      |> Jason.decode!()

    cross =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "跨项目尝试",
          "value" => "不应生效",
          "merge_entry_ids" => [other_b["entry_id"], merged["entry_id"]]
        },
        ctx_b
      )
      |> Jason.decode!()

    assert cross["disposition"] == "stale_ignored"
    assert cross["state"] == "ignored"
    merged_id = merged["entry_id"]

    assert %{"entries" => [%{"entry_id" => ^merged_id}]} =
             WorkspaceKnowledge.search(%{"limit" => 10}, ctx_a) |> Jason.decode!()

    # Cross-kind merge promotion raises
    pf =
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "单仓事实",
          "value" => "事实值",
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_pf1", "timestamp" => base_ms}]
        },
        ctx_a
      )
      |> Jason.decode!()

    assert_raise RuntimeError, ~r/same kind/, fn ->
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "试图跨类型合并",
          "value" => "不应通过",
          "merge_entry_ids" => [merged_id, pf["entry_id"]]
        },
        ctx_a
      )
    end

    # P2-3: Exact subset-collision receipt subject casing matches persisted subject ("API" vs "api")
    api_keep =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "API",
          "value" => "Use JSON",
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_api1", "timestamp" => base_ms}]
        },
        ctx_a
      )
      |> Jason.decode!()

    api_dup =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "API dup",
          "value" => "Use JSON",
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_api1", "timestamp" => base_ms}]
        },
        ctx_a
      )
      |> Jason.decode!()

    exact_receipt =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "api",
          "value" => "Use JSON",
          "merge_entry_ids" => [api_keep["entry_id"], api_dup["entry_id"]]
        },
        ctx_a
      )
      |> Jason.decode!()

    assert exact_receipt["entry_id"] == api_keep["entry_id"]
    assert exact_receipt["subject"] == "API"

    # P1-1: Source timestamp conflict on existing ref raises via WorkspaceKnowledge.record/2
    assert_raise RuntimeError, ~r/timestamp conflicts/, fn ->
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "API",
          "value" => "Use JSON v2",
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_api1", "timestamp" => base_ms + 9_000}],
          "merge_entry_ids" => [api_keep["entry_id"], merged_id]
        },
        ctx_a
      )
    end
  end

  test "record/2 reclassifies decision -> project_fact without newer sources, removes it from WorkspaceDecisionsContext.cmft_render/1, and enforces negative gates",
       %{ctx_a: ctx_a, proj_a: proj_a} do
    base_ms = SystemsClock.system_time(:millisecond) - 120_000
    empty_render = SalixAgent.WorkspaceDecisionsContext.cmft_render(proj_a)
    assert is_binary(empty_render) and empty_render != ""

    dec =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "HarmonyOS build target",
          "value" => "Target API 12 for Q1 milestone",
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_hm1", "timestamp" => base_ms}]
        },
        ctx_a
      )
      |> Jason.decode!()

    assert dec["disposition"] == "created"
    assert SalixAgent.WorkspaceDecisionsContext.cmft_render(proj_a) =~ "HarmonyOS build target"

    # Rewriting value while omitting sources is rejected (stale_ignored) and keeps original decision active.
    rejected_rewrite =
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "HarmonyOS build target",
          "value" => "Fabricated new value without evidence",
          "supersedes_entry_id" => dec["entry_id"]
        },
        ctx_a
      )
      |> Jason.decode!()

    assert rejected_rewrite["disposition"] == "stale_ignored"
    assert SalixAgent.WorkspaceDecisionsContext.cmft_render(proj_a) =~ "HarmonyOS build target"

    # Changing subject (even with identical value) while omitting sources is also rejected.
    rejected_subject_change =
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "HarmonyOS renamed target",
          "value" => "Target API 12 for Q1 milestone",
          "supersedes_entry_id" => dec["entry_id"]
        },
        ctx_a
      )
      |> Jason.decode!()

    assert rejected_subject_change["disposition"] == "stale_ignored"
    assert SalixAgent.WorkspaceDecisionsContext.cmft_render(proj_a) =~ "HarmonyOS build target"

    assert %{"entries" => []} =
             WorkspaceKnowledge.search(
               %{"query" => "HarmonyOS renamed target", "kinds" => ["project_fact"]},
               ctx_a
             )
             |> Jason.decode!()

    # Demote omitting sources: inherits original provenance and removes from always-on decisions render.
    demoted =
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "HarmonyOS build target",
          "value" => "Target API 12 for Q1 milestone",
          "supersedes_entry_id" => dec["entry_id"]
        },
        ctx_a
      )
      |> Jason.decode!()

    assert demoted["disposition"] == "superseded"
    assert demoted["state"] == "active"
    assert demoted["superseded_entry_id"] == dec["entry_id"]
    cleared_render = SalixAgent.WorkspaceDecisionsContext.cmft_render(proj_a)
    assert cleared_render == empty_render
    refute cleared_render =~ "HarmonyOS build target"
    refute cleared_render =~ "Target API 12"

    found =
      WorkspaceKnowledge.search(%{"query" => "HarmonyOS", "kinds" => ["project_fact"]}, ctx_a)
      |> Jason.decode!()

    assert [%{"entry_id" => id, "source_refs" => ["feishu://imc1/oc_1/om_hm1"]}] =
             found["entries"]

    assert id == demoted["entry_id"]

    # Non-decision target with omitted sources raises clear error.
    assert_raise RuntimeError, ~r/reclassifying an active decision to project_fact/, fn ->
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "HarmonyOS build target",
          "value" => "Updated without sources",
          "supersedes_entry_id" => demoted["entry_id"]
        },
        ctx_a
      )
    end

    # project_fact -> decision still requires sources.
    assert_raise RuntimeError, ~r/'sources'/, fn ->
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "HarmonyOS build target",
          "value" => "Re-promote without sources",
          "supersedes_entry_id" => demoted["entry_id"]
        },
        ctx_a
      )
    end
  end

  defp make_actor(tag) do
    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    router_id = Ids.new_agent_id(group_id)
    project_id = "proj-wk-sup-#{tag}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    bft_agent_uuid = "bft-agent-sup-#{tag}-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    scopes = SystemsRuntime.get_env(:salix_agent, :wk_sup_test_scopes, %{})

    SystemsRuntime.put_env(
      :salix_agent,
      :wk_sup_test_scopes,
      Map.put(
        scopes,
        {tenant_id, group_id, router_id},
        {:ok, %{project_id: project_id, agent_id: bft_agent_uuid}}
      )
    )

    groups = SystemsRuntime.get_env(:salix_agent, :wk_sup_test_groups, %{})

    SystemsRuntime.put_env(
      :salix_agent,
      :wk_sup_test_groups,
      Map.put(groups, {tenant_id, group_id}, %{"group_id" => group_id, "tenant_id" => tenant_id})
    )

    ctx = %{agent_id: router_id, tenant_id: tenant_id, group_id: group_id, role: "router"}
    {ctx, project_id, bft_agent_uuid}
  end
end
