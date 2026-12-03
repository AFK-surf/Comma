defmodule BridgeForTeams.TeamWorkspaceAdminSwarmsTest do
  @moduledoc """
  The CXO tools: only a live org `owner` reads every Agent Swarm's usage and
  changes its default Task model or Router model, and a `privacy` swarm shows
  token usage only.
  """
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{
    Accounts,
    Agents,
    Memberships,
    Observability,
    Orgs,
    Projects,
    TeamWorkspaceBridge
  }

  alias BridgeForTeams.Schema.{
    AuditLog,
    Organization,
    OrgMemberCommaBinding,
    ProjectDashboardSnapshot
  }

  alias BridgeForTeams.TestSupport.CanonicalAgentClient

  @gpt %{"kind" => "catalog", "model" => "gpt-5.5", "allow_paid" => false}
  @sol %{"kind" => "catalog", "model" => "gpt-6.1-sol", "allow_paid" => false}
  @secret_title "Board salary review"

  # The real Salix, except which models the org's accounts serve.
  defmodule ServedClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient

    @moduledoc false
    defdelegate get_group(group_id), to: BridgeForTeams.Salix.Erpc

    def servable_models(_tenant) do
      case SystemsRuntime.get_env(:bridge_for_teams_core, :test_servable_error) do
        nil -> served_models()
        reason -> {:error, reason}
      end
    end

    defp served_models do
      ids = SystemsRuntime.get_env(:bridge_for_teams_core, :test_served_model_ids, [])
      {:ok, %{"models" => Enum.map(ids, &%{"id" => &1, "served_by" => "subscription"})}}
    end
  end

  setup do
    SalixStore.S3.Fake.reset()
    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme-cxo-#{uniq()}"})

    users =
      for role <- ~w(owner co_owner admin member), into: %{} do
        {:ok, user} = Accounts.create_user(%{email: "#{role}-#{uniq()}@acme.test", name: role})
        org_role = if role == "co_owner", do: "owner", else: role
        {:ok, _} = Memberships.put_org_member(org.id, user.id, org_role)
        bind!(org, user, "cu_#{role}", "ws_#{role}")
        {String.to_atom(role), user}
      end

    create = fn slug, kind ->
      {:ok, project} =
        CanonicalAgentClient.create_provisioned_project(org.id, %{name: slug, slug: slug},
          kind: kind,
          creator_user_id: users.owner.id
        )

      project
    end

    standard = create.("ops", "standard")
    cxo = create.("board", "cxo")
    privacy = create.("private", "privacy")

    snapshot!(standard, 3, 100)
    snapshot!(cxo, 2, 40)
    snapshot!(privacy, 5, 7)

    prev = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, ServedClient)
    SystemsRuntime.put_env(:bridge_for_teams_core, :test_served_model_ids, ["gpt-5.5"])

    on_exit(fn ->
      case prev do
        nil -> SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
        value -> SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, value)
      end

      SystemsRuntime.delete_env(:bridge_for_teams_core, :test_served_model_ids)
      SystemsRuntime.delete_env(:bridge_for_teams_core, :test_servable_error)
    end)

    %{org: org, users: users, standard: standard, cxo: cxo, privacy: privacy}
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp bind!(org, user, comma_user_id, workspace_id) do
    %OrgMemberCommaBinding{}
    |> OrgMemberCommaBinding.changeset(%{
      org_id: org.id,
      user_id: user.id,
      comma_email: "#{comma_user_id}@comma.test",
      comma_user_id: comma_user_id,
      team_workspace_id: workspace_id,
      binding_version: 1,
      status: "active"
    })
    |> Repo.insert!()
  end

  defp snapshot!(project, conversations, tokens) do
    %ProjectDashboardSnapshot{}
    |> ProjectDashboardSnapshot.changeset(%{
      project_id: project.id,
      org_id: project.org_id,
      conversation_count: conversations,
      recent_conversations: [%{"id" => "cnv_#{project.slug}", "title" => @secret_title}],
      token_input: tokens,
      token_total: tokens,
      refreshed_at: SystemsClock.utc_now()
    })
    |> Repo.insert!()
  end

  defp principal(role) do
    %{
      comma_user_id: "cu_#{role}",
      kind: "registered",
      email: "cu_#{role}@comma.test",
      email_verified: true,
      status: "active",
      source: "comma_agent",
      name: role
    }
  end

  defp ref(role), do: %{workspace_id: "ws_#{role}"}

  defp usage(role, params \\ %{}),
    do: TeamWorkspaceBridge.get_team_swarm_usage(principal(role), ref(role), params, %{})

  defp models(role, swarm),
    do: TeamWorkspaceBridge.get_team_swarm_models(principal(role), ref(role), swarm.id, %{})

  defp task_model(role, swarm, params),
    do:
      TeamWorkspaceBridge.set_team_swarm_task_model(
        principal(role),
        ref(role),
        Map.put(params, "swarm_id", swarm.id),
        %{}
      )

  defp agent_model(role, swarm, params),
    do:
      TeamWorkspaceBridge.set_team_swarm_agent_model(
        principal(role),
        ref(role),
        Map.put(params, "swarm_id", swarm.id),
        %{}
      )

  defp router_model(project) do
    {:ok, router} = Agents.current_router(project)
    router.salix["model"]
  end

  test "admins and members are refused every CXO tool and nothing changes", %{
    org: org,
    cxo: cxo,
    standard: standard
  } do
    before_router = router_model(cxo)

    for role <- ~w(admin member), swarm <- [cxo, standard] do
      assert {:error, :org_owner_required} = usage(role)
      assert {:error, :org_owner_required} = models(role, swarm)
      assert {:error, :org_owner_required} = task_model(role, swarm, %{"model" => @gpt})
      assert {:error, :org_owner_required} = agent_model(role, swarm, %{"model" => @gpt})
    end

    assert {:ok, nil} = Projects.default_task_model(cxo)
    assert {:ok, nil} = Projects.default_task_model(standard)
    assert router_model(cxo) == before_router

    denied =
      Repo.all(
        from(a in AuditLog,
          where: a.org_id == ^org.id and a.result == "denied",
          select: {a.action, fragment("?->>'comma_user_id'", a.metadata)}
        )
      )

    # A refused write leaves a denied row; a refused read, like :read_org, none.
    assert {"team_workspace.manage_swarm_models", "cu_admin"} in denied
    assert {"team_workspace.manage_swarm_models", "cu_member"} in denied
    refute Enum.any?(denied, &match?({"team_workspace.read_swarm_usage", _}, &1))
  end

  test "the owner reads every swarm's usage, and a privacy swarm shows token usage only", %{
    standard: standard,
    cxo: cxo,
    privacy: privacy
  } do
    assert {:ok, result} = usage("owner")
    assert result["total_count"] == 3
    by_id = Map.new(result["swarms"], &{&1["swarm_id"], &1})

    assert %{"kind" => "standard", "conversation_count" => 3} = by_id[standard.id]
    assert %{"kind" => "cxo", "conversation_count" => 2} = by_id[cxo.id]
    assert by_id[standard.id]["token_usage"]["total"] == 100

    private_row = by_id[privacy.id]
    assert private_row["kind"] == "privacy"
    assert private_row["token_usage"]["total"] == 7
    refute Map.has_key?(private_row, "conversation_count")

    # The privacy swarm's conversations count toward no total; its tokens do.
    assert result["totals"]["conversation_count"] == 5
    assert result["totals"]["token_usage"]["total"] == 147

    # No conversation of any swarm is in the result.
    refute Jason.encode!(result) =~ @secret_title
    refute Jason.encode!(result) =~ "cnv_"

    # Pages are bounded.
    assert {:ok, %{"swarms" => [_], "total_count" => 3}} = usage("owner", %{"limit" => 1})
    assert {:error, :invalid_page} = usage("owner", %{"limit" => 101})
  end

  test "an owner demoted to admin is refused on the very next call", %{users: users, org: org} do
    assert {:ok, _} = usage("owner")
    assert {:ok, _} = Memberships.put_org_member(org.id, users.owner.id, "admin")
    assert {:error, :org_owner_required} = usage("owner")
  end

  test "the owner changes a swarm's default Task model and Router model, audited with the project",
       %{org: org, cxo: cxo, standard: standard} do
    assert {:ok, %{"default_task_model" => @gpt}} = task_model("owner", cxo, %{"model" => @gpt})
    assert {:ok, @gpt} = Projects.default_task_model(cxo)

    assert {:ok, %{"router" => %{"model" => @gpt}}} =
             agent_model("owner", cxo, %{"model" => @gpt})

    assert router_model(cxo) == @gpt

    assert {:ok, %{"default_task_model" => @gpt, "router" => %{"model" => @gpt}}} =
             models("owner", cxo)

    assert {:ok, %{"default_task_model" => nil}} = task_model("owner", cxo, %{"clear" => true})
    assert {:ok, nil} = Projects.default_task_model(cxo)

    rows =
      Repo.all(
        from(a in AuditLog,
          where: a.org_id == ^org.id and a.action == "team_workspace.manage_swarm_models"
        )
      )

    assert length(rows) == 3
    assert Enum.all?(rows, &(&1.metadata["project_id"] == cxo.id and &1.result == "ok"))
    assert Enum.all?(rows, &(&1.metadata["source"] == "comma_agent"))

    assert [%{resource_id: resource_id} | _] =
             Observability.list_audit_logs(org.id, action: "project.default_task_model_changed")

    assert resource_id == cxo.id

    # An admin's audit trail (standard kinds only) hides every row of the cxo swarm.
    visible = Observability.list_audit_logs(org.id, kinds: Memberships.visible_kinds("admin"))

    refute Enum.any?(visible, fn a ->
             a.resource_id == cxo.id or a.metadata["project_id"] == cxo.id
           end)

    # A standard swarm takes the same change.
    assert {:ok, _} = task_model("owner", standard, %{"model" => @gpt})
    assert {:ok, @gpt} = Projects.default_task_model(standard)
  end

  test "a model the org does not allow or no account serves is refused and nothing changes", %{
    org: org,
    cxo: cxo
  } do
    before_router = router_model(cxo)

    # gpt-6.1-sol is in the catalog, but no account of the org serves it.
    assert {:error, :model_not_served} = task_model("owner", cxo, %{"model" => @sol})
    assert {:error, :model_not_served} = agent_model("owner", cxo, %{"model" => @sol})

    # Served, but outside the org's allowed list.
    SystemsRuntime.put_env(:bridge_for_teams_core, :test_served_model_ids, [
      "gpt-5.5",
      "gpt-6.1-sol"
    ])

    Organization
    |> Repo.get!(org.id)
    |> Ecto.Changeset.change(allowed_models: [@gpt])
    |> Repo.update!()

    assert {:error, :model_not_allowed} = task_model("owner", cxo, %{"model" => @sol})
    assert {:error, :model_not_allowed} = agent_model("owner", cxo, %{"model" => @sol})

    # What serves each model cannot be read in full: refused, not guessed.
    SystemsRuntime.put_env(:bridge_for_teams_core, :test_servable_error, :truncated)
    assert {:error, :models_unavailable} = task_model("owner", cxo, %{"model" => @gpt})
    assert {:error, :models_unavailable} = agent_model("owner", cxo, %{"model" => @gpt})
    SystemsRuntime.delete_env(:bridge_for_teams_core, :test_servable_error)

    for bad <- [%{}, %{"model" => @gpt, "clear" => true}, %{"model" => "gpt-5.5"}] do
      assert {:error, :invalid_model} = task_model("owner", cxo, bad)
    end

    assert {:ok, nil} = Projects.default_task_model(cxo)
    assert router_model(cxo) == before_router

    unknown = %{id: "00000000-0000-4000-8000-000000000000"}
    assert {:error, :swarm_not_found} = task_model("owner", unknown, %{"model" => @gpt})
  end

  test "the owner changes a privacy swarm's models; its audit rows stay hidden from admins", %{
    org: org,
    privacy: privacy
  } do
    assert {:ok, %{"default_task_model" => @gpt}} =
             task_model("owner", privacy, %{"model" => @gpt})

    assert {:ok, @gpt} = Projects.default_task_model(privacy)

    # A privacy swarm keeps its (delegating) Router, and the owner keeps its settings.
    assert {:ok, %{"router" => %{"model" => @gpt}}} =
             agent_model("owner", privacy, %{"model" => @gpt})

    assert router_model(privacy) == @gpt

    visible = Observability.list_audit_logs(org.id, kinds: Memberships.visible_kinds("admin"))

    refute Enum.any?(visible, fn a ->
             a.resource_id == privacy.id or a.metadata["project_id"] == privacy.id
           end)

    owner_view = Observability.list_audit_logs(org.id, kinds: Memberships.visible_kinds("owner"))

    assert Enum.any?(owner_view, fn a ->
             a.action == "team_workspace.manage_swarm_models" and
               a.metadata["project_id"] == privacy.id
           end)
  end
end
