defmodule BridgeForTeams.RestrictedProjectKindTest do
  @moduledoc """
  A `"cxo"` or `"privacy"` Project exists only for the org owner: nobody else
  sees it in a list, reaches it by id or holds a role on it, whatever grant
  they have. Nobody reads a `"privacy"` Project's conversations, the owner
  included. Neither kind joins a department or is another Swarm's search
  target.
  """
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{
    Accounts,
    Analytics,
    BillingAudit,
    Conversations,
    DailyBrief,
    Departments,
    Memberships,
    Observability,
    Orgs,
    OwnerNotifications,
    Projects,
    StationMembers,
    TeamWorkspaceBridge,
    Triage
  }

  alias BridgeForTeams.Schema.{
    Agent,
    OrgMemberCommaBinding,
    OrgSsoConnection,
    Project,
    ProjectMembership
  }

  defmodule NoSalix do
    @moduledoc false
    # Defines no client function: a call that reaches Salix raises.
  end

  setup do
    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme"})

    users =
      for name <- ~w(owner admin member), into: %{} do
        {:ok, user} = Accounts.create_user(%{email: "#{name}@acme.test", name: name})
        {:ok, _} = Memberships.put_org_member(org.id, user.id, name)
        {String.to_atom(name), user}
      end

    create = fn slug, kind ->
      {:ok, project} =
        Projects.create_project(org.id, %{name: slug, slug: slug},
          kind: kind,
          creator_user_id: users.owner.id
        )

      project
    end

    %{
      org: org,
      users: users,
      standard: create.("ops", "standard"),
      cxo: create.("board", "cxo"),
      privacy: create.("private", "privacy")
    }
  end

  # A grant written straight to the table, as a row from before the refusal.
  defp stale_grant!(project, user, role) do
    %ProjectMembership{}
    |> ProjectMembership.changeset(%{project_id: project.id, user_id: user.id, role: role})
    |> Repo.insert!()
  end

  defp ids(projects), do: projects |> Enum.map(& &1.id) |> Enum.sort()

  describe "roles and lists" do
    test "only the org owner has a role on a cxo or privacy Project, whatever grants exist",
         %{users: users, standard: standard, cxo: cxo, privacy: privacy} do
      stale_grant!(cxo, users.admin, "admin")
      stale_grant!(privacy, users.member, "user")

      for project <- [cxo, privacy] do
        assert {:ok, "admin"} = Memberships.project_role(project.id, users.owner.id)
        assert {:error, :not_found} = Memberships.project_role(project.id, users.admin.id)
        assert {:error, :not_found} = Memberships.project_role(project.id, users.member.id)

        assert {:error, :forbidden} =
                 Memberships.authorize(users.admin.id, :read, %{project_id: project.id})
      end

      # A standard Project keeps the org-derived admin role.
      assert {:ok, "admin"} = Memberships.project_role(standard.id, users.admin.id)
    end

    test "lists show restricted Projects to the org owner alone", %{
      org: org,
      users: users,
      standard: standard,
      cxo: cxo,
      privacy: privacy
    } do
      stale_grant!(cxo, users.member, "user")
      {:ok, _} = Memberships.put_project_member(standard.id, users.member.id, "user")

      assert ids(Projects.list_projects_for_user(org.id, users.owner.id)) ==
               ids([standard, cxo, privacy])

      assert ids(Projects.list_projects_for_user(org.id, users.admin.id)) == [standard.id]
      assert ids(Projects.list_projects_for_user(org.id, users.member.id)) == [standard.id]

      page = Projects.page_projects_for_user(org.id, users.admin.id, query: "o")
      assert ids(page.entries) == [standard.id]

      # The org-wide list without a viewer is fail-closed.
      assert ids(Projects.list_projects(org.id)) == [standard.id]
      assert ids(Projects.list_projects(org.id, kinds: :all)) == ids([standard, cxo, privacy])

      assert Analytics.org_home_summary(org.id, users.admin.id).project_count == 1
      assert Analytics.org_home_summary(org.id, users.owner.id).project_count == 3
    end

    test "grants: none on privacy, a cxo one only for an org owner; helper reads explicit only",
         %{users: users, standard: standard, cxo: cxo, privacy: privacy} do
      for user <- Map.values(users) do
        assert {:error, :restricted_project_grant} =
                 Memberships.put_project_member(privacy.id, user.id, "user")
      end

      assert {:error, :restricted_project_grant} =
               Memberships.put_project_member(cxo.id, users.admin.id, "admin")

      assert {:ok, _} = Memberships.put_project_member(cxo.id, users.owner.id, "admin")

      # The creator gets no grant on a privacy Project.
      refute Repo.get_by(ProjectMembership, project_id: privacy.id)

      {:ok, _} = Memberships.put_project_member(standard.id, users.member.id, "admin")

      assert Enum.sort(Memberships.explicit_project_admin_ids(standard.id)) ==
               Enum.sort([users.owner.id, users.member.id])

      # The org admin's derived role is not an explicit assignment.
      refute users.admin.id in Memberships.explicit_project_admin_ids(standard.id)
    end

    test "only an org owner creates a restricted Project, and never in a department", %{
      org: org,
      users: users
    } do
      {:ok, _} = Projects.archive_project(Repo.get_by!(Project, org_id: org.id, kind: "cxo"))

      assert {:error, :restricted_project_forbidden} =
               Projects.create_project(org.id, %{name: "b2", slug: "b2"},
                 kind: "cxo",
                 creator_user_id: users.admin.id
               )

      {:ok, dept} = Departments.create_department(org.id, %{"name" => "Sales"})

      assert {:error, :restricted_project_department} =
               Projects.create_project(
                 org.id,
                 %{"name" => "b3", "slug" => "b3", "department_id" => dept.id},
                 kind: "cxo",
                 creator_user_id: users.owner.id
               )
    end
  end

  describe "departments and search grants" do
    test "a restricted Project is never in a department nor a search target", %{
      org: org,
      standard: standard,
      cxo: cxo,
      privacy: privacy
    } do
      {:ok, dept} =
        Departments.create_department(org.id, %{
          "name" => "Sales",
          "targets" => [%{"kind" => "all_departments"}]
        })

      for project <- [cxo, privacy] do
        assert {:error, :restricted_project_department} =
                 Departments.set_project_department(project, dept.id)

        assert {:error, :restricted_project_department} =
                 Departments.update_project_cross_search(project, %{"department_id" => dept.id})

        # Not even by a direct changeset.
        assert {:error, %Ecto.Changeset{}} =
                 project |> Project.department_changeset(dept.id) |> Repo.update()

        assert {:error, :invalid_targets} =
                 Departments.set_project_search_targets(standard, [
                   %{"kind" => "project", "id" => project.id}
                 ])
      end

      assert {:error, :restricted_project_search} =
               Departments.set_project_search_targets(privacy, [
                 %{"kind" => "project", "id" => standard.id}
               ])

      # A cxo Project may search a standard one.
      assert {:ok, _} =
               Departments.set_project_search_targets(cxo, [
                 %{"kind" => "project", "id" => standard.id}
               ])

      {:ok, _} = Departments.set_project_department(standard, dept.id)

      lists = Departments.effective_search_group_ids_by_project(org.id)
      assert lists[cxo.id] == [standard.salix_group_id]
      assert lists[privacy.id] == []

      for {_id, groups} <- lists do
        refute cxo.salix_group_id in groups
        refute privacy.salix_group_id in groups
      end

      assert ids(Departments.list_org_project_catalog(org.id)) == [standard.id]
    end
  end

  describe "conversations" do
    test "nobody reads or writes a privacy Project's conversations through CFT", %{
      org: org,
      users: users,
      privacy: privacy
    } do
      assert {:error, :project_not_found} =
               BridgeForTeams.PersonalBridge.personal_project_role(
                 org.id,
                 privacy.id,
                 users.owner.id
               )

      prior = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
      SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, NoSalix)
      on_exit(fn -> SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, prior) end)

      router = %Agent{role: "router", salix_agent_id: "agt_x"}

      for result <- [
            Conversations.list_project_conversations(privacy),
            Conversations.page_project_conversations(privacy, limit: 5),
            Conversations.get_project_conversation(privacy, "cnv1_x"),
            Conversations.get_project_conversation_with_messages(privacy, "cnv1_x"),
            Conversations.list_project_conversation_messages(privacy, "cnv1_x"),
            Conversations.list_project_conversation_participants(privacy, "cnv1_x"),
            Conversations.get_project_conversation_attachment(privacy, "cnv1_x", "m", 0),
            Conversations.create_project_conversation(privacy, router, %{"title" => "t"}),
            Conversations.create_project_task_conversation(privacy, router, %{"title" => "t"}),
            Conversations.send_project_conversation_message(privacy, "cnv1_x", "hi"),
            Conversations.put_project_task_schedule(privacy, "cnv1_x", %{}),
            Conversations.get_project_task_schedule(privacy, "cnv1_x", "sch1_x")
          ] do
        assert result == {:error, :not_found}
      end

      refute Memberships.conversations_readable?(privacy)

      # Nor its agent files, nor a personal handoff to or from it.
      assert {:error, :not_found} = BridgeForTeams.Workspace.read_file(privacy, "/notes.md")
      assert {:error, :not_found} = BridgeForTeams.Workspace.list_files(privacy)
    end
  end

  describe "other surfaces" do
    test "station roles follow the Project role; app availability admits nobody", %{
      org: org,
      users: users,
      standard: standard,
      cxo: cxo,
      privacy: privacy
    } do
      stale_grant!(cxo, users.member, "admin")
      role = &StationMembers.role(org.salix_tenant_id, &1.salix_group_id, &2.id)

      for project <- [cxo, privacy] do
        assert role.(project, users.owner) == {:ok, "owner"}
        assert role.(project, users.admin) == :none
        assert role.(project, users.member) == :none

        assert StationMembers.app_member_role(org.salix_tenant_id, project.salix_group_id) ==
                 :none

        refute StationMembers.open_enrollment?(org.salix_tenant_id, project.salix_group_id)
      end

      assert role.(standard, users.admin) == {:ok, "admin"}

      assert StationMembers.app_member_role(org.salix_tenant_id, standard.salix_group_id) ==
               {:ok, "user"}
    end

    test "Team Workspace swarms: a cxo one for the owner only, a privacy one for nobody", %{
      org: org,
      users: users,
      standard: standard,
      cxo: cxo
    } do
      for {user, n} <- [{users.owner, 1}, {users.admin, 2}] do
        %OrgMemberCommaBinding{}
        |> OrgMemberCommaBinding.changeset(%{
          org_id: org.id,
          user_id: user.id,
          comma_email: "cu#{n}@comma.test",
          comma_user_id: "cu_#{n}",
          team_workspace_id: "ws_#{n}",
          binding_version: 1,
          status: "active"
        })
        |> Repo.insert!()
      end

      swarm_ids = fn user ->
        {:ok, swarms} = TeamWorkspaceBridge.list_accessible_swarms(org.id, user.id)
        swarms |> Enum.map(& &1.swarm_id) |> Enum.sort()
      end

      assert swarm_ids.(users.owner) == Enum.sort([standard.id, cxo.id])
      assert swarm_ids.(users.admin) == [standard.id]
    end

    test "owner notices of a restricted Project go to org owners only", %{
      users: users,
      standard: standard,
      cxo: cxo
    } do
      assert OwnerNotifications.owner_emails(cxo) == [users.owner.email]
      assert users.admin.email in OwnerNotifications.owner_emails(standard)
    end

    test "audit trail, billing filters, Slack Triage and daily brief hide restricted Projects",
         %{org: org, cxo: cxo, privacy: privacy} do
      shown = fn kinds ->
        org.id
        |> Observability.list_audit_logs(action: "project.created", kinds: kinds)
        |> Enum.map(& &1.resource_id)
      end

      refute cxo.id in shown.(Memberships.visible_kinds("admin"))
      assert cxo.id in shown.(Memberships.visible_kinds("owner"))

      {:ok, _event} =
        Observability.create_event(%{
          org_id: org.id,
          project_id: cxo.id,
          resource_type: "project_conversation_index",
          resource_id: cxo.id,
          domain: "conversation",
          source: "salix.conversation",
          event_type: "project.conversations.unavailable",
          severity: "critical",
          status: "unavailable",
          summary: "Board conversations failed",
          occurred_at: SystemsClock.utc_now()
        })

      health = fn role ->
        Observability.org_health_summary_for_org(org.id, 1, [],
          kinds: Memberships.visible_kinds(role)
        ).reason_codes
      end

      refute :critical_events in health.("admin")
      assert :critical_events in health.("owner")

      assert {:error, :not_found} =
               BillingAudit.prepare(org, %{"project_id" => cxo.id}, "admin")

      assert {:ok, _query} = BillingAudit.prepare(org, %{"project_id" => cxo.id}, "owner")

      assert {:error, :project_not_found} = Triage.connect_posture_for_project(org, cxo.id)

      for project <- [cxo, privacy] do
        assert {:error, :project_not_found} =
                 DailyBrief.put_settings(org.id, %{project_id: project.id, provider: "feishu"})
      end
    end

    test "single sign-on never provisions an org owner" do
      changeset =
        &OrgSsoConnection.changeset(%OrgSsoConnection{}, %{
          org_id: SystemsRuntime.Proc.uuid(),
          provider: "generic_oidc",
          issuer: "https://idp.test",
          client_id: "cid",
          default_role: &1
        })

      assert %{default_role: ["is invalid"]} = errors_on(changeset.("owner"))
      assert changeset.("admin").valid?
      assert changeset.("member").valid?
    end
  end
end
