defmodule BridgeForTeams.TeamWorkspaceLeaveRaceTest do
  require SystemsRuntime.Proc

  @moduledoc """
  Two owners of the same org leave at once: exactly one may go. The guard
  holds the org row `FOR UPDATE` before it counts owners, which only takes
  effect across real database transactions, so this test runs outside the SQL
  sandbox (`sandbox: false`) and deletes what it committed.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.BridgeForTeams"]
  import Ecto.Query

  alias BridgeForTeams.{Accounts, Memberships, Repo, TeamWorkspaceBridge}

  alias BridgeForTeams.Schema.{
    AuditLog,
    ObservabilityEvent,
    Organization,
    OrgMemberCommaBinding,
    OrgMembership,
    ReconcileOutbox,
    User
  }

  defmodule StubComma do
    def suspend_member_workspace(_params), do: :ok
  end

  setup do
    old = SystemsRuntime.get_env(:bridge_for_teams_core, :comma_team_workspace_adapter)
    SystemsRuntime.put_env(:bridge_for_teams_core, :comma_team_workspace_adapter, StubComma)

    on_exit(fn ->
      if old,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :comma_team_workspace_adapter, old),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :comma_team_workspace_adapter)
    end)
  end

  test "a second owner's leave waits for the first and then is refused as the sole owner" do
    Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)
    Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    suffix = SystemsRuntime.Proc.unique_integer([:positive])

    org =
      %Organization{}
      |> Organization.changeset(%{
        name: "Leave Race Org #{suffix}",
        slug: "leave-race-org-#{suffix}",
        salix_tenant_id: SalixStore.Ids.new_tenant_id(),
        billing_account_id: "bridge-ba-leave-race-#{suffix}"
      })
      |> Repo.insert!()

    :ok =
      BillingCore.Accounts.ensure_account(%{
        billing_account_id: org.billing_account_id,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org.id
      })

    try do
      [a, b] =
        for name <- ~w(a b) do
          {:ok, user} = Accounts.create_user(%{email: "leave-race-#{name}-#{suffix}@example.com"})
          {:ok, _} = Memberships.put_org_member(org.id, user.id, "owner")
          bind!(org, user, "cu_race_#{name}_#{suffix}", "ws_race_#{name}_#{suffix}")
          user
        end

      parent = SystemsRuntime.Proc.self()

      # Owner A leaves inside a transaction it keeps open until told to commit.
      holder =
        SystemsRuntime.Task.async(fn ->
          Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

          try do
            Repo.transaction(fn ->
              left =
                TeamWorkspaceBridge.leave_org(principal("cu_race_a_#{suffix}"), ref(org), %{})

              SystemsRuntime.Proc.send(parent, {:a_left_uncommitted, left})

              SystemsRuntime.Proc.receive do
                :commit -> left
              end
            end)
          after
            Ecto.Adapters.SQL.Sandbox.checkin(Repo)
          end
        end)

      settle_receive({:a_left_uncommitted, {:ok, %{status: "left"}}})

      # Owner B cannot get past A's org lock while A's leave is uncommitted.
      leave_b = fn lock_timeout ->
        SystemsRuntime.Task.async(fn ->
          Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

          try do
            Repo.query!("SET lock_timeout = '#{lock_timeout}'")
            TeamWorkspaceBridge.leave_org(principal("cu_race_b_#{suffix}"), ref(org), %{})
          rescue
            e in Postgrex.Error -> {:blocked, e.postgres.code}
          after
            Repo.query!("RESET lock_timeout")
            Ecto.Adapters.SQL.Sandbox.checkin(Repo)
          end
        end)
      end

      assert {:blocked, :lock_not_available} =
               SystemsRuntime.Task.await(leave_b.("300ms"), :infinity)

      SystemsRuntime.Proc.send(holder.pid, :commit)
      assert {:ok, {:ok, _}} = SystemsRuntime.Task.await(holder, :infinity)

      assert {:error, :sole_owner_must_transfer} =
               SystemsRuntime.Task.await(leave_b.("0"), :infinity)

      assert {:error, :not_found} = Memberships.org_role(org.id, a.id)
      assert {:ok, "owner"} = Memberships.org_role(org.id, b.id)
      assert Memberships.count_org_owners(org.id) == 1
      assert binding_status(b) == "active"
    after
      cleanup(org, suffix)
      Ecto.Adapters.SQL.Sandbox.checkin(BillingCore.Repo)
      Ecto.Adapters.SQL.Sandbox.checkin(Repo)
    end
  end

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

  defp principal(comma_user_id) do
    %{
      comma_user_id: comma_user_id,
      kind: "registered",
      email: "#{comma_user_id}@comma.test",
      email_verified: true,
      status: "active",
      source: "comma_client"
    }
  end

  defp ref(org), do: %{org_id: org.id}

  defp binding_status(user) do
    Repo.one(from(b in OrgMemberCommaBinding, where: b.user_id == ^user.id, select: b.status))
  end

  # sandbox: false writes are real: remove everything the test committed.
  defp cleanup(org, suffix) do
    binding_ids =
      Repo.all(from(b in OrgMemberCommaBinding, where: b.org_id == ^org.id, select: b.id))

    Repo.delete_all(from(r in ReconcileOutbox, where: r.aggregate_id in ^[org.id | binding_ids]))
    Repo.delete_all(from(e in ObservabilityEvent, where: e.org_id == ^org.id))
    Repo.delete_all(from(l in AuditLog, where: l.org_id == ^org.id))
    Repo.delete_all(from(b in OrgMemberCommaBinding, where: b.org_id == ^org.id))
    Repo.delete_all(from(m in OrgMembership, where: m.org_id == ^org.id))
    Repo.delete_all(from(o in Organization, where: o.id == ^org.id))
    Repo.delete_all(from(u in User, where: like(u.email, ^"leave-race-%-#{suffix}@example.com")))
  end
end
