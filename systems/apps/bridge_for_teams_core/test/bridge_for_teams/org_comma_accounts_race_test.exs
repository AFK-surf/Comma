defmodule BridgeForTeams.OrgCommaAccountsRaceTest do
  require SystemsRuntime.Proc

  @moduledoc """
  Two members of one organization claim the same Comma account at once, one
  by a Team binding and one by a personal link: exactly one gets it. Both
  writes take the organization row `FOR UPDATE` before they read the other
  table (`BridgeForTeams.OrgCommaAccounts`), which only takes effect across
  real database transactions, so this test runs outside the SQL sandbox
  (`sandbox: false`) and deletes what it committed.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.BridgeForTeams"]
  import Ecto.Query

  alias BridgeForTeams.{
    Accounts,
    Memberships,
    OrgCommaAccounts,
    PersonalBridge,
    Repo,
    TeamWorkspaceBindings
  }

  alias BridgeForTeams.Schema.{
    AuditLog,
    ObservabilityEvent,
    Organization,
    OrgMemberCommaBinding,
    OrgMembership,
    ReconcileOutbox,
    User
  }

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)
    Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    suffix = SystemsRuntime.Proc.unique_integer([:positive])

    org =
      %Organization{}
      |> Organization.changeset(%{
        name: "Account Race Org #{suffix}",
        slug: "account-race-org-#{suffix}",
        salix_tenant_id: SalixStore.Ids.new_tenant_id(),
        billing_account_id: "bridge-ba-account-race-#{suffix}"
      })
      |> Repo.insert!()

    :ok =
      BillingCore.Accounts.ensure_account(%{
        billing_account_id: org.billing_account_id,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org.id
      })

    [team_member, personal_member] =
      for name <- ~w(team personal) do
        {:ok, user} =
          Accounts.create_user(%{email: "account-race-#{name}-#{suffix}@example.com"})

        {:ok, _} = Memberships.put_org_member(org.id, user.id, "member")
        user
      end

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)
      cleanup(org, suffix)
      Ecto.Adapters.SQL.Sandbox.checkin(Repo)
    end)

    %{
      org: org,
      team_member: team_member,
      personal_member: personal_member,
      account: "cu_race_#{suffix}",
      suffix: suffix
    }
  end

  test "a Team binding holding the org lock wins; the personal link waits, then is refused",
       ctx do
    grant = grant(ctx.org, ctx.personal_member, ctx.account)

    holder =
      hold_open(fn ->
        TeamWorkspaceBindings.bind_member(ctx.org, ctx.team_member.id, "team@comma.test",
          comma_user_id: ctx.account
        )
      end)

    assert {:ok, _binding, :bound} = settle_receive_result(holder)

    assert {:blocked, :lock_not_available} = await(attempt("300ms", fn -> complete(grant) end))

    commit(holder)
    assert {:error, :comma_account_in_use} = await(attempt("0", fn -> complete(grant) end))
    assert personal_account(ctx.personal_member) == nil
  end

  test "a personal link holding the org lock wins; the Team binding waits, then is refused",
       ctx do
    grant = grant(ctx.org, ctx.personal_member, ctx.account)
    holder = hold_open(fn -> complete(grant) end)
    assert {:ok, %{personal_link_version: 2}} = settle_receive_result(holder)

    bind = fn ->
      TeamWorkspaceBindings.bind_member(ctx.org, ctx.team_member.id, "team@comma.test",
        comma_user_id: ctx.account
      )
    end

    assert {:blocked, :lock_not_available} = await(attempt("300ms", bind))

    commit(holder)
    assert {:error, :comma_account_in_use} = await(attempt("0", bind))
    assert personal_account(ctx.personal_member) == ctx.account

    assert Repo.one(
             from(b in OrgMemberCommaBinding,
               where: b.user_id == ^ctx.team_member.id,
               select: count()
             )
           ) == 0
  end

  test "a removal holding the org lock wins; the waiting Team binding finds no member", ctx do
    holder =
      hold_open(fn -> Memberships.remove_org_member_in_tx(ctx.org.id, ctx.team_member.id) end)

    assert {:ok, _removal} = settle_receive_result(holder)

    bind = fn ->
      TeamWorkspaceBindings.bind_member(ctx.org, ctx.team_member.id, "team@comma.test",
        comma_user_id: ctx.account
      )
    end

    assert {:blocked, :lock_not_available} = await(attempt("300ms", bind))

    commit(holder)
    assert {:error, :member_not_found} = await(attempt("0", bind))

    assert Repo.all(from(b in OrgMemberCommaBinding, where: b.org_id == ^ctx.org.id)) == []

    refute Repo.exists?(
             from(r in ReconcileOutbox,
               where:
                 r.aggregate == "team_workspace_binding" and
                   fragment("?->>'org_id'", r.payload) == ^ctx.org.id
             )
           )
  end

  test "a demotion holding the org lock wins; the admin's waiting switch write is refused",
       ctx do
    {:ok, admin} =
      Accounts.create_user(%{email: "account-race-admin-#{ctx.suffix}@example.com"})

    {:ok, _} = Memberships.put_org_member(ctx.org.id, admin.id, "admin")

    holder =
      hold_open(fn -> Memberships.put_org_member(ctx.org.id, admin.id, "member") end)

    assert {:ok, _membership} = settle_receive_result(holder)

    write = fn ->
      PersonalBridge.set_handoff_policy(ctx.org, %{"allow_cft_to_personal" => true},
        actor_user_id: admin.id
      )
    end

    assert {:blocked, :lock_not_available} = await(attempt("300ms", write))

    commit(holder)
    assert {:error, :forbidden} = await(attempt("0", write))
    refute Repo.get!(Organization, ctx.org.id).allow_cft_to_personal
  end

  test "a grant that expires while waiting for the org lock is refused", ctx do
    # The case runs on the manual clock (`SalixAgent.TestSupport.Settle`).
    grant = grant(ctx.org, ctx.personal_member, ctx.account)
    holder = hold_open(fn -> OrgCommaAccounts.lock_org(ctx.org.id) end)
    assert :ok = settle_receive_result(holder)

    waiting = attempt("0", fn -> complete(grant) end)
    await_lock_waiter()
    SystemsClock.advance(601_000)

    commit(holder)
    assert {:error, :expired_grant} = await(waiting)
    assert personal_account(ctx.personal_member) == nil
  end

  # Bounded: returns once a backend of this database waits for a lock.
  defp await_lock_waiter do
    Enum.find(1..100_000, fn _ ->
      %{rows: [[waiting]]} =
        Repo.query!(
          "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND datname = current_database()"
        )

      waiting > 0
    end) || flunk("no transaction waited for the organization lock")
  end

  # Runs `fun` in a transaction it keeps open until `commit/1`.
  defp hold_open(fun) do
    parent = SystemsRuntime.Proc.self()

    SystemsRuntime.Task.async(fn ->
      Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

      try do
        Repo.transaction(fn ->
          result = fun.()
          SystemsRuntime.Proc.send(parent, {:held, result})

          SystemsRuntime.Proc.receive do
            :commit -> result
          end
        end)
      after
        Ecto.Adapters.SQL.Sandbox.checkin(Repo)
      end
    end)
  end

  defp settle_receive_result(_holder) do
    settle_receive({:held, result})
    result
  end

  defp commit(holder) do
    SystemsRuntime.Proc.send(holder.pid, :commit)
    assert {:ok, _} = SystemsRuntime.Task.await(holder, :infinity)
  end

  defp attempt(lock_timeout, fun) do
    SystemsRuntime.Task.async(fn ->
      Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

      try do
        Repo.query!("SET lock_timeout = '#{lock_timeout}'")
        fun.()
      rescue
        e in Postgrex.Error -> {:blocked, e.postgres.code}
      after
        Repo.query!("RESET lock_timeout")
        Ecto.Adapters.SQL.Sandbox.checkin(Repo)
      end
    end)
  end

  defp await(task), do: SystemsRuntime.Task.await(task, :infinity)

  defp grant(org, user, account) do
    verifier = Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

    {:ok, %{request: request}} =
      PersonalBridge.start_personal_link(%{
        comma_user_id: account,
        comma_email: "#{account}@comma.test",
        code_challenge: Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)
      })

    {:ok, %{grant: grant}} = PersonalBridge.approve_personal_link(org, user, request)
    %{comma_user_id: account, grant: grant, code_verifier: verifier}
  end

  defp complete(grant), do: PersonalBridge.complete_personal_link(grant)

  defp personal_account(user) do
    Repo.one(
      from(m in OrgMembership, where: m.user_id == ^user.id, select: m.personal_comma_user_id)
    )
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

    Repo.delete_all(
      from(u in User, where: like(u.email, ^"account-race-%-#{suffix}@example.com"))
    )
  end
end
