defmodule BridgeForTeams.ProjectCreationRequestsTest do
  @moduledoc """
  Agent Swarm creation under strict Swarm governance: with the switch off a
  member or an org admin creates a Swarm as before; with it on only an owner
  does, and anyone else asks (`BridgeForTeams.ProjectCreationRequests`). Only
  a current owner decides; an approval creates one `"standard"` Swarm with
  the requested lead as its only lead and its Group locked, in the same
  transaction that marks the request approved. The Salix seam is scripted.
  """
  use BridgeForTeams.DataCase, async: false

  import Ecto.Query

  alias BridgeForTeams.{
    Accounts,
    Memberships,
    Observability,
    Orgs,
    ProjectCreationRequests,
    Projects,
    Repo,
    SwarmGovernance
  }

  alias BridgeForTeams.Schema.{
    Organization,
    OrgMembership,
    Project,
    ProjectCreationRequest,
    ProjectMembership,
    ReconcileOutbox
  }

  defmodule Client do
    @moduledoc false

    def create_tenant(_attrs), do: {:ok, %{}}
    def get_tenant_config(_tenant_id, _name, default), do: {:ok, default}
    def update_tenant_config(_tenant_id, _name, value), do: {:ok, value}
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
    owner = member!(org, "owner", "owner")
    admin = member!(org, "admin", "admin")
    member = member!(org, "member")
    %{org: org, owner: owner, admin: admin, member: member}
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp member!(org, name, role \\ "member") do
    {:ok, user} = Accounts.create_user(%{email: "#{name}-#{uniq()}@acme.test", name: name})
    {:ok, _} = Memberships.put_org_member(org.id, user.id, role)
    user
  end

  defp strict!(org, owner) do
    {:ok, _} = SwarmGovernance.set(org, true, actor_user_id: owner.id)
    Repo.get!(Organization, org.id)
  end

  defp submit!(org, user, params \\ %{}) do
    {:ok, request} =
      ProjectCreationRequests.submit(org, user.id, Map.merge(%{"name" => "Legal"}, params))

    request
  end

  defp projects(org), do: Repo.all(from(p in Project, where: p.org_id == ^org.id))

  defp denied(org, action),
    do: Observability.list_audit_logs(org.id, action: action, result: "denied")

  test "off: members and org admins create directly as before; nothing is asked", ctx do
    %{org: org, admin: admin, member: member} = ctx

    assert Projects.can_create_project?(org.id, member.id)
    assert {:ok, _} = Projects.create_project(org.id, %{name: "Ops"}, creator_user_id: member.id)
    assert {:ok, _} = Projects.create_project(org.id, %{name: "HR"}, creator_user_id: admin.id)

    assert {:ok, %Project{}} = Projects.ensure_owned_project(org.id, admin.id, "Mine")

    assert {:error, :swarm_governance_off} =
             ProjectCreationRequests.submit(org, member.id, %{"name" => "Legal"})

    assert Repo.aggregate(ProjectCreationRequest, :count) == 0
  end

  test "on: only an owner creates directly; anyone else is refused and audited", ctx do
    %{org: org, owner: owner, admin: admin, member: member} = ctx
    org = strict!(org, owner)
    before = length(projects(org))

    for user <- [admin, member] do
      refute Projects.can_create_project?(org.id, user.id)

      for kind <- ~w(standard cxo privacy) do
        assert {:error, :swarm_creation_approval_required} =
                 Projects.create_project(org.id, %{name: "X #{kind}"},
                   creator_user_id: user.id,
                   kind: kind
                 )
      end

      # Onboarding does not try (or audit) a create for them.
      assert {:error, :swarm_creation_approval_required} =
               Projects.ensure_owned_project(org.id, user.id, "Mine")
    end

    assert length(projects(org)) == before
    assert length(denied(org, "project.created")) == 6

    assert Projects.can_create_project?(org.id, owner.id)

    assert {:ok, %Project{kind: "standard"}} =
             Projects.create_project(org.id, %{name: "Board"}, creator_user_id: owner.id)

    assert {:ok, %Project{kind: "cxo"}} =
             Projects.create_project(org.id, %{name: "CXO"},
               creator_user_id: owner.id,
               kind: "cxo"
             )
  end

  test "on: an owner approves; one standard Swarm with the lead alone and a locked Group", ctx do
    %{org: org, owner: owner, member: member} = ctx
    org = strict!(org, owner)
    request = submit!(org, member, %{"name" => "  Legal  ", "reason" => "Contracts"})

    assert %{status: "pending", requested_name: "Legal", requested_lead_user_id: lead_id} =
             request

    assert lead_id == member.id

    assert {:ok, %{request: approved, project: project}} =
             ProjectCreationRequests.approve(org, owner.id, request.id, note: "OK")

    assert %{status: "approved", decided_by_user_id: decider, created_project_id: created} =
             approved

    assert decider == owner.id and created == project.id
    assert %Project{kind: "standard", name: "Legal", created_by_user_id: creator} = project
    assert creator == member.id

    # The lead is the only explicit grant; the approving owner gets none.
    assert [%{user_id: ^lead_id, role: "admin"}] =
             Repo.all(from(m in ProjectMembership, where: m.project_id == ^project.id))

    [create] =
      Repo.all(
        from(r in ReconcileOutbox,
          where: r.aggregate_id == ^project.id and r.op == "create_group"
        )
      )

    assert %{
             "inbound_whitelist" => %{"restricted" => true, "members" => []},
             "memory_writers" => %{"restricted" => true, "writers" => []},
             "strict_governance" => true
           } = create.payload["attrs"]

    assert Repo.exists?(
             from(r in ReconcileOutbox,
               where: r.aggregate_id == ^project.id and r.op == "sync_inbound_principals"
             )
           )

    assert [audit] =
             Observability.list_audit_logs(org.id,
               action: "project_creation_request.approved",
               result: "ok"
             )

    assert audit.metadata["created_project_id"] == project.id
    refute inspect(audit.metadata) =~ "Contracts"

    # A second approval, or a rejection after it, changes nothing.
    assert {:error, :request_not_pending} =
             ProjectCreationRequests.approve(org, owner.id, request.id)

    assert {:error, :request_not_pending} =
             ProjectCreationRequests.reject(org, owner.id, request.id)

    assert Repo.aggregate(from(p in Project, where: p.name == "Legal"), :count) == 1
  end

  test "a request left from before the switch was turned off is only rejected or cancelled",
       ctx do
    %{org: org, owner: owner, member: member} = ctx
    org = strict!(org, owner)
    first = submit!(org, member)
    second = submit!(org, member, %{"name" => "Finance"})
    {:ok, _} = SwarmGovernance.set(org, false, actor_user_id: owner.id)

    assert {:error, :swarm_governance_off} =
             ProjectCreationRequests.approve(org, owner.id, first.id)

    assert projects(org) == []
    assert {:ok, %{status: "rejected"}} = ProjectCreationRequests.reject(org, owner.id, first.id)

    assert {:ok, %{status: "cancelled"}} =
             ProjectCreationRequests.cancel(org, member.id, second.id)
  end

  test "inputs from outside: a lead id that is not a string, a forged cursor, approved_by",
       ctx do
    %{org: org, owner: owner, member: member} = ctx
    org = strict!(org, owner)

    for lead <- [123, ["x"], %{"id" => owner.id}, true] do
      assert {:error, :invalid_lead} =
               ProjectCreationRequests.submit(org, member.id, %{
                 "name" => "Legal",
                 "lead_user_id" => lead
               })
    end

    request = submit!(org, member, %{"lead_user_id" => ""})
    assert request.requested_lead_user_id == member.id

    for decoded <- [[1, request.id], [nil, request.id], ["not a time", request.id], %{}] do
      cursor = Base.url_encode64(Jason.encode!(decoded), padding: false)

      assert {:ok, %{entries: [_]}} =
               ProjectCreationRequests.list(org, owner.id, after: cursor)
    end

    # Only an approval creates through the approval path.
    assert {:error, :swarm_creation_approval_required} =
             Projects.create_project(org.id, %{name: "Sneak"},
               creator_user_id: member.id,
               approved_by: owner.id
             )
  end

  test "only a current owner decides; others are refused and audited", ctx do
    %{org: org, owner: owner, admin: admin, member: member} = ctx
    org = strict!(org, owner)
    former = member!(org, "former_owner", "owner")
    {:ok, _} = Memberships.put_org_member(org.id, former.id, "admin")
    request = submit!(org, member)

    for user <- [admin, member, former] do
      assert {:error, :forbidden} = ProjectCreationRequests.approve(org, user.id, request.id)
      assert {:error, :forbidden} = ProjectCreationRequests.reject(org, user.id, request.id)
    end

    assert length(denied(org, "project_creation_request.approved")) == 3
    assert length(denied(org, "project_creation_request.rejected")) == 3
    assert %{status: "pending"} = Repo.get!(ProjectCreationRequest, request.id)

    assert {:ok, %{status: "rejected", decision_note: "Not now"}} =
             ProjectCreationRequests.reject(org, owner.id, request.id, note: " Not now ")

    assert {:error, :request_not_pending} =
             ProjectCreationRequests.approve(org, owner.id, request.id)

    assert projects(org) == []
  end

  test "a requester sees and cancels only their own; the owner sees all", ctx do
    %{org: org, owner: owner, admin: admin, member: member} = ctx
    org = strict!(org, owner)
    mine = submit!(org, member)
    theirs = submit!(org, admin, %{"name" => "Finance"})

    assert {:ok, %{entries: [%{id: id}]}} = ProjectCreationRequests.list(org, member.id)
    assert id == mine.id
    assert {:ok, %{entries: all}} = ProjectCreationRequests.list(org, owner.id)
    assert Enum.sort(Enum.map(all, & &1.id)) == Enum.sort([mine.id, theirs.id])

    assert {:error, :not_found} = ProjectCreationRequests.fetch(org, member.id, theirs.id)
    assert [_] = denied(org, "project_creation_request.viewed")
    assert {:ok, _} = ProjectCreationRequests.fetch(org, owner.id, theirs.id)

    assert {:error, :not_found} = ProjectCreationRequests.cancel(org, member.id, theirs.id)
    assert {:error, :not_found} = ProjectCreationRequests.cancel(org, owner.id, mine.id)
    assert {:ok, %{status: "cancelled"}} = ProjectCreationRequests.cancel(org, member.id, mine.id)

    assert {:error, :request_not_pending} =
             ProjectCreationRequests.cancel(org, member.id, mine.id)

    assert {:error, :request_not_pending} =
             ProjectCreationRequests.approve(org, owner.id, mine.id)

    # Another organization's request is not found.
    {:ok, other} = Orgs.create_org(%{name: "Other", slug: "other-#{uniq()}"})
    {:ok, _} = Memberships.put_org_member(other.id, owner.id, "owner")
    other = strict!(other, owner)
    assert {:error, :not_found} = ProjectCreationRequests.approve(other, owner.id, theirs.id)
  end

  test "a lead who left: the approval fails and no Swarm is made", ctx do
    %{org: org, owner: owner, member: member} = ctx
    org = strict!(org, owner)
    colleague = member!(org, "colleague")
    request = submit!(org, member, %{"lead_user_id" => colleague.id})
    assert request.requested_lead_user_id == colleague.id

    Repo.delete_all(
      from(m in OrgMembership, where: m.org_id == ^org.id and m.user_id == ^colleague.id)
    )

    assert {:error, :lead_not_member} = ProjectCreationRequests.approve(org, owner.id, request.id)
    assert projects(org) == []
    assert %{status: "pending"} = Repo.get!(ProjectCreationRequest, request.id)

    assert {:ok, %{status: "rejected"}} =
             ProjectCreationRequests.reject(org, owner.id, request.id)
  end

  test "submission: name, lead and the pending caps", ctx do
    %{org: org, owner: owner, admin: admin, member: member} = ctx
    org = strict!(org, owner)

    assert {:error, %Ecto.Changeset{errors: [requested_name: _]}} =
             ProjectCreationRequests.submit(org, member.id, %{"name" => "   "})

    assert {:error, %Ecto.Changeset{}} =
             ProjectCreationRequests.submit(org, member.id, %{
               "name" => String.duplicate("a", 81)
             })

    {:ok, elsewhere} = Orgs.create_org(%{name: "Else", slug: "else-#{uniq()}"})
    outsider = member!(elsewhere, "outsider")

    assert {:error, :invalid_lead} =
             ProjectCreationRequests.submit(org, member.id, %{
               "name" => "Legal",
               "lead_user_id" => outsider.id
             })

    assert {:error, :forbidden} =
             ProjectCreationRequests.submit(org, outsider.id, %{"name" => "Legal"})

    for i <- 1..ProjectCreationRequests.max_pending_per_member(),
        do: submit!(org, member, %{"name" => "M#{i}"})

    assert {:error, :too_many_pending} =
             ProjectCreationRequests.submit(org, member.id, %{"name" => "One more"})

    # 5 each from four people fill the Organization's 20.
    for user <- [admin, member!(org, "m1"), member!(org, "m2")],
        i <- 1..ProjectCreationRequests.max_pending_per_member(),
        do: submit!(org, user, %{"name" => "N#{i}"})

    last = member!(org, "last")

    assert {:error, :org_pending_full} =
             ProjectCreationRequests.submit(org, last.id, %{"name" => "Full"})
  end

  test "two owners approving one request at once create one Swarm", ctx do
    %{org: org, owner: owner, member: member} = ctx
    org = strict!(org, owner)
    second_owner = member!(org, "owner2", "owner")
    request = submit!(org, member)

    tasks =
      for approver <- [owner, second_owner] do
        SystemsRuntime.Task.async(fn ->
          ProjectCreationRequests.approve(org, approver.id, request.id)
        end)
      end

    results = SystemsRuntime.Task.await_many(tasks, :infinity)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :request_not_pending})) == 1
    assert length(projects(org)) == 1
  end
end
