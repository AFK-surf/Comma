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
    refute Map.has_key?(attempt_b, "superseded_entry_id")

    found_a = WorkspaceKnowledge.search(%{"limit" => 10}, ctx_a) |> Jason.decode!()
    assert [%{"entry_id" => id_a, "value" => "Alice"}] = found_a["entries"]
    assert id_a == entry_a["entry_id"]

    found_b = WorkspaceKnowledge.search(%{"limit" => 10}, ctx_b) |> Jason.decode!()
    assert found_b["entries"] == []
  end

  test "cross-kind supersede between follow_up and decision via supersedes_entry_id", %{
    ctx_a: ctx_a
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
