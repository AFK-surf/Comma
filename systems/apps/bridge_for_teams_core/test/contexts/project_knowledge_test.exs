defmodule BridgeForTeams.ProjectKnowledgeTest do
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{Accounts, Memberships, Orgs, ProjectKnowledge, Projects, Repo}
  alias BridgeForTeams.TestSupport.KnowledgeFixtures
  alias BridgeForTeams.Schema.{Agent, ProjectKnowledgeAssertion}

  defmodule UsageClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient

    def list_project_knowledge_uses(_agent_id, _opts) do
      SystemsRuntime.fetch_env!(:bridge_for_teams_core, :project_knowledge_usage_result)
    end

    def triage_knowledge_context(_project_id, _group_id, _agent_id, _opts) do
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :project_knowledge_triage_result,
        {:ok, %{items: [], complete: true}}
      )
    end
  end

  setup do
    suffix = SystemsRuntime.Proc.unique_integer([:positive])

    {:ok, org} =
      Orgs.create_org(%{
        "name" => "Knowledge #{suffix}",
        "slug" => "knowledge-#{suffix}"
      })

    {:ok, owner} =
      Accounts.create_user(%{
        "email" => "knowledge-owner-#{suffix}@example.test",
        "name" => "Peng"
      })

    {:ok, lin} =
      Accounts.create_user(%{
        "email" => "knowledge-lin-#{suffix}@example.test",
        "name" => "Lin"
      })

    {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")
    {:ok, _} = Memberships.put_org_member(org.id, lin.id, "member")

    {:ok, project} =
      Projects.create_project(
        org.id,
        %{"name" => "Atlas", "slug" => "atlas-#{suffix}"},
        creator_user_id: owner.id
      )

    drain_all()
    agent = Repo.get_by!(Agent, project_id: project.id, role: "router")

    %{org: org, owner: owner, lin: lin, project: project, agent: agent}
  end

  defp drain_all do
    case BridgeForTeams.Salix.Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end

  test "the project read model joins product identities, sources, and accepted Agent use", ctx do
    source = %{type: :slack_receipt, ref: "s3://triage/receipts/read-model.json"}

    assert {:ok, _} =
             KnowledgeFixtures.register_alias(
               ctx.project.id,
               {:person, ctx.lin.id},
               "Lin",
               source
             )

    assert {:ok, assertion} =
             KnowledgeFixtures.append_assertion(
               ctx.project.id,
               :decision,
               "Lin owns the release review.",
               [{:person, ctx.lin.id}, {:project, ctx.project.id}],
               source
             )

    previous_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)

    previous_result =
      SystemsRuntime.get_env(:bridge_for_teams_core, :project_knowledge_usage_result)

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, UsageClient)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :project_knowledge_usage_result,
      {:ok,
       %{
         "uses" => [
           %{
             "session_id" => "ses1_knowledge",
             "retrieval_id" => "project-knowledge:accepted",
             "used_at" => 1_787_310_000,
             "assistant_message_id" => 4,
             "assistant_excerpt" => "Lin owns the release review.",
             "assertions" => [%{"id" => assertion.id, "sources" => []}]
           }
         ],
         "complete" => true,
         "history_truncated" => false,
         "sessions_scanned" => 1
       }}
    )

    on_exit(fn ->
      restore_env(:salix_client, previous_client)
      restore_env(:project_knowledge_usage_result, previous_result)
    end)

    assert {:ok, result} = ProjectKnowledge.list_for_agent(ctx.agent.id)
    assert result.project == %{id: ctx.project.id, name: "Atlas"}
    assert result.usage_status == :available
    assert result.usage_complete
    assert result.assertions_complete
    assert result.entities_complete

    assert [listed] = result.assertions
    assert listed.id == assertion.id
    assert listed.source == %{type: "slack_receipt", ref: source.ref}

    assert %{name: "Lin", aliases: ["Lin"]} =
             Enum.find(listed.subjects, &(&1.kind == :person))

    assert %{name: "Atlas"} = Enum.find(listed.subjects, &(&1.kind == :project))
    assert [%{"session_id" => "ses1_knowledge", "assistant_message_id" => 4}] = listed.uses
  end

  test "the project read model includes active Triage context through its canonical interface",
       ctx do
    previous_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)

    previous_triage =
      SystemsRuntime.get_env(:bridge_for_teams_core, :project_knowledge_triage_result)

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, UsageClient)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :project_knowledge_triage_result,
      {:ok,
       %{
         items: [
           %{
             context_ref: "triage-retained-decision",
             kind: "decision",
             state: :active,
             subject: "Staging rollout owner",
             value: "Peng owns the staging rollout decision",
             confidence: "explicit",
             source_count: 2,
             next_check_at_ms: nil,
             resolved_at_ms: nil,
             inserted_at_ms: 1_788_300_000_000,
             updated_at_ms: 1_788_300_001_000
           }
         ],
         complete: true
       }}
    )

    on_exit(fn ->
      restore_env(:salix_client, previous_client)
      restore_env(:project_knowledge_triage_result, previous_triage)
    end)

    assert {:ok, result} = ProjectKnowledge.list_for_agent(ctx.agent.id)

    assert result.retained_context == [
             %{
               id: "triage-retained-decision",
               kind: :decision,
               source_kind: :decision,
               name: "Staging rollout owner",
               content: "Peng owns the staging rollout decision",
               confidence: "explicit",
               knowledge_scope: nil,
               scope_owner: nil,
               source_attribution: [],
               source_count: 2,
               source: %{type: "triage_context", ref: "triage-retained-decision"},
               next_check_at_ms: nil,
               updated_at_ms: 1_788_300_001_000
             }
           ]

    assert result.retained_context_status == :available
    assert result.retained_context_complete
  end

  test "knowledge assertions are append-only at the database boundary", ctx do
    assert {:ok, assertion} =
             KnowledgeFixtures.append_assertion(
               ctx.project.id,
               :decision,
               "Ship after review.",
               [{:project, ctx.project.id}],
               %{type: :manual, ref: "manual://decision/ship"}
             )

    assert_raise Postgrex.Error, ~r/project knowledge records are append-only/, fn ->
      Repo.update!(Ecto.Changeset.change(assertion, content: "Mutated"))
    end

    assert %ProjectKnowledgeAssertion{id: id} = assertion
    assert is_binary(id)
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:bridge_for_teams_core, key)
  defp restore_env(key, value), do: SystemsRuntime.put_env(:bridge_for_teams_core, key, value)
end
