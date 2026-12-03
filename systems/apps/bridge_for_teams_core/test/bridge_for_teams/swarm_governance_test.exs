defmodule BridgeForTeams.SwarmGovernanceTest do
  @moduledoc """
  The organization's strict Agent Swarm governance switch
  (`BridgeForTeams.SwarmGovernance`): off, every rule is as before; only an
  owner turns it on or off; on, a `"standard"` Swarm keeps one explicit lead,
  an org admin who is not an owner gets no role from the org role, a new Swarm
  starts with locked memory writes, and each Swarm's Group learns the switch
  from its inbound principal sync. The Salix seam is scripted.
  """
  use BridgeForTeams.DataCase, async: false

  import Ecto.Query

  alias BridgeForTeams.{
    Accounts,
    Memberships,
    Orgs,
    Projects,
    Repo,
    SwarmGovernance
  }

  alias BridgeForTeams.Salix.Reconciler
  alias BridgeForTeams.Schema.{Organization, ReconcileOutbox}

  defmodule Client do
    @moduledoc false

    def create_tenant(_attrs), do: {:ok, %{}}
    def get_tenant_config(_tenant_id, _name, default), do: {:ok, default}
    def update_tenant_config(_tenant_id, _name, value), do: {:ok, value}

    def memory_writers_overview(_tenant_id, group_id) do
      stored = Process.get({:group, group_id}, %{})

      {:ok,
       %{
         "connects" => [%{"connect_id" => "imc_f", "provider" => "feishu"}],
         "lead_principals" => stored["lead_principals"] || [],
         "strict_governance" => stored["strict_governance"] == true,
         "lead_user_ids" => stored["lead_user_ids"] || [],
         "inbound_whitelist" => %{"restricted" => false, "members" => []}
       }}
    end

    def meeting_preparation(_request), do: {:ok, :prepared}

    def data_policy_people(_tenant_id, _group_id, connect_id, email) do
      if Process.get(:directory_down), do: throw(:directory_down)

      case Map.get(Process.get(:directory, %{}), email) do
        nil -> {:ok, []}
        open_id -> {:ok, [%{"id" => "#{open_id}_#{connect_id}", "email" => email}]}
      end
    end

    def update_group(group_id, _tenant_id, attrs) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:update_group, group_id, attrs})
      Process.put({:group, group_id}, Map.merge(Process.get({:group, group_id}, %{}), attrs))
      {:ok, %{}}
    end

    def get_group(_group_id), do: {:ok, %{}}
  end

  setup do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, Client)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
    end)

    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme-#{uniq()}"})
    owner = user!("owner")
    admin = user!("admin")
    {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")
    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    {:ok, project} = Projects.create_project(org.id, %{name: "Sales"})
    %{org: org, owner: owner, admin: admin, project: project}
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp user!(name) do
    {:ok, user} = Accounts.create_user(%{email: "#{name}-#{uniq()}@acme.test", name: name})
    Process.put(:directory, Map.put(Process.get(:directory, %{}), user.email, "ou_#{name}"))
    user
  end

  defp member!(org, name, role \\ "member") do
    user = user!(name)
    {:ok, _} = Memberships.put_org_member(org.id, user.id, role)
    user
  end

  defp strict!(org, owner) do
    assert {:ok, %{strict_swarm_governance: true}} =
             SwarmGovernance.set(org, true, actor_user_id: owner.id)

    Repo.get!(Organization, org.id)
  end

  defp pending(project_id, op) do
    from(r in ReconcileOutbox,
      where:
        r.aggregate == "project" and r.aggregate_id == ^project_id and r.op == ^op and
          r.status == "pending"
    )
    |> Repo.all()
  end

  defp drain! do
    from(r in ReconcileOutbox,
      where: r.status == "pending" and r.op != "sync_inbound_principals"
    )
    |> Repo.update_all(set: [status: "done"])

    {:ok, _count} = Reconciler.drain_once()
  end

  defp visible?(org, project, user) do
    org.id
    |> Memberships.visible_projects_query(user.id)
    |> Repo.all()
    |> Enum.any?(&(&1.id == project.id))
  end

  test "off: two leads, an org admin's derived role and every Group are as before", ctx do
    %{org: org, admin: admin, project: project} = ctx
    [alice, bob] = for name <- ~w(alice bob), do: member!(org, name)

    refute SwarmGovernance.strict?(org)
    assert {:ok, _} = Memberships.put_project_member(project.id, alice.id, "admin")
    assert {:ok, _} = Memberships.put_project_member(project.id, bob.id, "admin")
    assert {:ok, "admin"} = Memberships.project_role(project.id, admin.id)
    assert visible?(org, project, admin)

    # The Group is made without governance, and the lead sync sends none.
    [create] = pending(project.id, "create_group")
    refute Map.has_key?(create.payload["attrs"], "memory_writers")
    refute Map.has_key?(create.payload["attrs"], "strict_governance")
    drain!()
    assert_received {:update_group, _group, attrs}
    refute Map.has_key?(attrs, "strict_governance")
  end

  test "only an owner turns the switch on or off", ctx do
    %{org: org, owner: owner, admin: admin} = ctx
    member = member!(org, "member")

    for user <- [admin, member],
        enabled <- [true, false],
        do:
          assert({:error, :forbidden} = SwarmGovernance.set(org, enabled, actor_user_id: user.id))

    refute SwarmGovernance.strict?(org.id)
    assert {:error, :invalid_policy} = SwarmGovernance.set(org, "yes", actor_user_id: owner.id)

    org = strict!(org, owner)
    assert SwarmGovernance.strict?(org.id)

    assert {:ok, %{strict_swarm_governance: false}} =
             SwarmGovernance.set(org, false, actor_user_id: owner.id)

    refute SwarmGovernance.strict?(org.id)
  end

  test "turning it on is refused while a Swarm has two leads", ctx do
    %{org: org, owner: owner, project: project} = ctx
    [alice, bob] = for name <- ~w(alice bob), do: member!(org, name)
    {:ok, _} = Memberships.put_project_member(project.id, alice.id, "admin")
    {:ok, _} = Memberships.put_project_member(project.id, bob.id, "admin")

    assert {:error, {:multiple_swarm_leads, [%{name: "Sales"}]}} =
             SwarmGovernance.set(org, true, actor_user_id: owner.id)

    refute SwarmGovernance.strict?(org.id)

    :ok = Memberships.remove_project_member(project.id, bob.id)
    strict!(org, owner)
  end

  test "on: one lead, and an org admin who is not an owner has no derived role", ctx do
    %{org: org, owner: owner, admin: admin, project: project} = ctx
    [alice, bob] = for name <- ~w(alice bob), do: member!(org, name)
    org = strict!(org, owner)

    assert {:ok, _} = Memberships.put_project_member(project.id, alice.id, "admin")
    # The lead's own grant may be written again; a second lead may not.
    assert {:ok, _} = Memberships.put_project_member(project.id, alice.id, "admin")

    assert {:error, :swarm_lead_exists} =
             Memberships.put_project_member(project.id, bob.id, "admin")

    assert {:ok, _} = Memberships.put_project_member(project.id, bob.id, "user")

    assert {:error, :swarm_lead_exists} =
             Memberships.put_project_member(project.id, bob.id, "admin")

    assert {:ok, "user"} = Memberships.project_grant(project.id, bob.id)

    # The lead hands over: the old lead goes first.
    :ok = Memberships.remove_project_member(project.id, alice.id)
    assert {:ok, _} = Memberships.put_project_member(project.id, bob.id, "admin")

    assert {:error, :not_found} = Memberships.project_role(project.id, admin.id)
    refute visible?(org, project, admin)

    assert :ok =
             Memberships.authorize(owner.id, :manage, %{project_id: project.id})

    assert {:error, :forbidden} =
             Memberships.authorize(admin.id, :manage, %{project_id: project.id})

    assert {:ok, "admin"} = Memberships.project_role(project.id, owner.id)
    assert {:ok, "admin"} = Memberships.project_role(project.id, bob.id)
    assert visible?(org, project, owner)

    # An org admin with a grant keeps the grant's role.
    {:ok, _} = Memberships.put_project_member(project.id, admin.id, "user")
    assert {:ok, "user"} = Memberships.project_role(project.id, admin.id)

    # Turning it off gives the org admin the derived role back.
    {:ok, _} = SwarmGovernance.set(org, false, actor_user_id: owner.id)
    assert {:ok, "admin"} = Memberships.project_role(project.id, admin.id)
  end

  test "on: each Swarm's Group learns the switch and its lead; a new Swarm starts locked",
       ctx do
    %{org: org, owner: owner, project: project} = ctx
    group = project.salix_group_id
    alice = member!(org, "alice")
    {:ok, _} = Memberships.put_project_member(project.id, alice.id, "user")
    drain!()

    org = strict!(org, owner)
    assert [_row] = pending(project.id, "sync_inbound_principals")
    drain!()
    # The switch is written first on its own, then the leads.
    assert_received {:update_group, ^group, %{"strict_governance" => true, "lead_user_ids" => []}}

    {:ok, _} = Memberships.put_project_member(project.id, alice.id, "admin")
    drain!()

    assert_received {:update_group, ^group,
                     %{
                       "strict_governance" => true,
                       "lead_principals" => ["provider_user|imc_f|ou_alice_imc_f"]
                     }}

    {:ok, created} = Projects.create_project(org.id, %{name: "Legal"}, creator_user_id: owner.id)
    [create] = pending(created.id, "create_group")

    assert %{
             "memory_writers" => %{"restricted" => true, "writers" => []},
             "strict_governance" => true
           } = create.payload["attrs"]

    assert [_row] = pending(created.id, "sync_inbound_principals")

    # Off again: the Group that holds `true` is told `false`.
    {:ok, _} = SwarmGovernance.set(org, false, actor_user_id: owner.id)
    drain!()
    assert_received {:update_group, ^group, %{"strict_governance" => false}}
  end

  test "the switch: setting the value it has writes nothing; a former member's grant leads nothing",
       ctx do
    %{org: org, owner: owner, project: project} = ctx
    [alice, bob, carol] = for name <- ~w(alice bob carol), do: member!(org, name)
    {:ok, _} = Memberships.put_project_member(project.id, alice.id, "admin")
    {:ok, _} = Memberships.put_project_member(project.id, bob.id, "admin")

    assert {:error, {:multiple_swarm_leads, [%{id: id, name: "Sales"}]}} =
             SwarmGovernance.set(org, true, actor_user_id: owner.id)

    assert id == project.id

    # Bob leaves the organization; his leftover grant no longer counts.
    :ok = Memberships.remove_org_member(org.id, bob.id)
    org = strict!(org, owner)

    assert {:error, :swarm_lead_exists} =
             Memberships.put_project_member(project.id, carol.id, "admin")

    :ok = Memberships.remove_project_member(project.id, alice.id)
    assert {:ok, _} = Memberships.put_project_member(project.id, carol.id, "admin")

    audits = fn ->
      BridgeForTeams.Observability.list_audit_logs(org.id, action: "org.swarm_governance.updated")
    end

    count = length(audits.())

    assert {:ok, %{strict_swarm_governance: true}} =
             SwarmGovernance.set(org, true, actor_user_id: owner.id)

    assert length(audits.()) == count
  end

  test "on: organization-level pages give a non-owner admin only Swarms granted to them", ctx do
    %{org: org, owner: owner, admin: admin, project: project} = ctx
    user = fn u -> %{id: u.id} end

    role = fn u ->
      BridgeForTeams.StationMembers.role(org.salix_tenant_id, project.salix_group_id, u.id)
    end

    assert {:ok, "admin"} = role.(admin)

    assert {:ok, :prepared} =
             BridgeForTeams.MeetingPreparation.run(org, user.(admin), project.id, "overview")

    assert BridgeForTeams.GroupCoverage.details_allowed?(org, user.(admin), "admin")
    assert %{} = Projects.default_project_for_user(org.id, admin.id)

    org = strict!(org, owner)

    assert role.(admin) == :none
    assert {:ok, "owner"} = role.(owner)

    assert {:error, _} =
             BridgeForTeams.MeetingPreparation.run(org, user.(admin), project.id, "overview")

    refute BridgeForTeams.GroupCoverage.details_allowed?(org, user.(admin), "admin")
    assert Projects.default_project_for_user(org.id, admin.id) == nil

    assert {:ok, :prepared} =
             BridgeForTeams.MeetingPreparation.run(org, user.(owner), project.id, "overview")

    # With a grant the admin manages that Swarm again.
    {:ok, _} = Memberships.put_project_member(project.id, admin.id, "admin")
    assert {:ok, _role} = role.(admin)

    assert {:ok, :prepared} =
             BridgeForTeams.MeetingPreparation.run(org, user.(admin), project.id, "overview")
  end

  test "on: the switch and the lead's user id reach the Group even while a directory is down",
       ctx do
    %{org: org, owner: owner, project: project} = ctx
    group = project.salix_group_id
    alice = member!(org, "alice")
    {:ok, _} = Memberships.put_project_member(project.id, alice.id, "admin")
    drain!()
    assert_received {:update_group, ^group, _attrs}

    Process.put(:directory_down, true)
    strict!(org, owner)
    catch_throw(drain!())

    assert_received {:update_group, ^group,
                     %{"strict_governance" => true, "lead_user_ids" => ids}}

    assert ids == [alice.id]
  end
end
