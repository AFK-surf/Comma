defmodule BridgeForTeams.ProjectCreationRequestsConcurrencyTest do
  require SystemsRuntime.Proc

  @moduledoc """
  An owner's approval and the requester's cancellation of one request, on
  two real database connections at once: one of them wins, the other is
  told the request is no longer pending, and Postgres never reports a
  deadlock. Both take the organization row before the request row. The row
  locks only act across real transactions, so this test runs outside the SQL
  sandbox (`sandbox: false`, like `ProjectsQuotaConcurrencyTest`) and removes
  its rows itself.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.BridgeForTeams"]
  import Ecto.Query

  alias BridgeForTeams.{Accounts, Memberships, ProjectCreationRequests, Repo}

  alias BridgeForTeams.Schema.{
    Agent,
    AuditLog,
    Organization,
    OrgMembership,
    ObservabilityEvent,
    Project,
    ProjectCreationRequest,
    ProjectMembership,
    ReconcileOutbox,
    User
  }

  @rounds 6

  test "an approval and a cancellation at once never deadlock; one of them wins" do
    Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)
    Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    suffix = SystemsRuntime.Proc.unique_integer([:positive])

    org =
      %Organization{}
      |> Organization.changeset(%{
        name: "Request Race Org #{suffix}",
        slug: "request-race-org-#{suffix}",
        salix_tenant_id: SalixStore.Ids.new_tenant_id(),
        billing_account_id: "bridge-ba-request-race-#{suffix}"
      })
      |> Repo.insert!()
      |> Organization.governance_changeset(%{strict_swarm_governance: true})
      |> Repo.update!()

    :ok =
      BillingCore.Accounts.ensure_account(%{
        billing_account_id: org.billing_account_id,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org.id
      })

    try do
      {:ok, owner} = Accounts.create_user(%{email: "request-race-owner-#{suffix}@example.com"})
      {:ok, member} = Accounts.create_user(%{email: "request-race-member-#{suffix}@example.com"})
      {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")
      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")

      for round <- 1..@rounds do
        {:ok, request} =
          ProjectCreationRequests.submit(org, member.id, %{"name" => "Race #{round}"})

        results =
          race([
            fn -> ProjectCreationRequests.approve(org, owner.id, request.id) end,
            fn -> ProjectCreationRequests.cancel(org, member.id, request.id) end
          ])

        assert Enum.count(results, &match?({:ok, _}, &1)) == 1, inspect(results)
        assert Enum.count(results, &(&1 == {:error, :request_not_pending})) == 1

        %{status: status, created_project_id: project_id} =
          Repo.get!(ProjectCreationRequest, request.id)

        assert status in ["approved", "cancelled"]
        assert status == "approved" == is_binary(project_id)
      end
    after
      cleanup(org)
      Ecto.Adapters.SQL.Sandbox.checkin(BillingCore.Repo)
      Ecto.Adapters.SQL.Sandbox.checkin(Repo)
    end
  end

  # Runs each function on its own connection, released together.
  defp race(funs) do
    parent = SystemsRuntime.Proc.self()

    tasks =
      for fun <- funs do
        SystemsRuntime.Task.async(fn ->
          Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

          try do
            SystemsRuntime.Proc.send(parent, {:ready, SystemsRuntime.Proc.self()})

            SystemsRuntime.Proc.receive do
              :go -> :ok
            end

            # A raise (a deadlock, for one) is a result, so that the test
            # process lives on to remove its rows.
            try do
              fun.()
            rescue
              error -> {:raised, error}
            end
          after
            Ecto.Adapters.SQL.Sandbox.checkin(Repo)
          end
        end)
      end

    for _ <- tasks, do: settle_receive({:ready, _pid})
    for task <- tasks, do: SystemsRuntime.Proc.send(task.pid, :go)
    SystemsRuntime.Task.await_many(tasks, :infinity)
  end

  # sandbox: false writes are real: remove what the test committed, children
  # first.
  defp cleanup(org) do
    project_ids = Repo.all(from(p in Project, where: p.org_id == ^org.id, select: p.id))
    agent_ids = Repo.all(from(a in Agent, where: a.project_id in ^project_ids, select: a.id))

    member_ids =
      Repo.all(from(m in OrgMembership, where: m.org_id == ^org.id, select: m.user_id))

    Repo.delete_all(from(r in ProjectCreationRequest, where: r.org_id == ^org.id))
    Repo.delete_all(from(e in ObservabilityEvent, where: e.org_id == ^org.id))
    Repo.delete_all(from(l in AuditLog, where: l.org_id == ^org.id))

    Repo.delete_all(
      from(r in ReconcileOutbox, where: r.aggregate_id in ^[org.id | project_ids ++ agent_ids])
    )

    Repo.delete_all(from(m in ProjectMembership, where: m.project_id in ^project_ids))
    Repo.delete_all(from(a in Agent, where: a.project_id in ^project_ids))
    Repo.delete_all(from(p in Project, where: p.org_id == ^org.id))
    Repo.delete_all(from(m in OrgMembership, where: m.org_id == ^org.id))
    Repo.delete_all(from(o in Organization, where: o.id == ^org.id))
    Repo.delete_all(from(u in User, where: u.id in ^member_ids))
  end
end
