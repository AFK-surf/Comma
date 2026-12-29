defmodule BridgeForTeamsWeb.OnboardingConcurrencyTest do
  @moduledoc """
  Real cross-transaction concurrency tests using separate PostgreSQL connections
  (`Sandbox.mode(:auto)`) and deterministic two-party synchronization barriers
  (zero real-time sleeps):

  1. Concurrent `DashboardTeamOnboarding.ensure_swarm/4` after both tasks
     complete their initial empty read -> same `project.id`, `created` flags
     `[false, true]`, exactly 1 standard project persisted.
  2. Concurrent `POST /v1/cli/orgs/invites` with the same explicit slug ->
     one `200`, one `409 org_slug_taken`, exactly 1 active invite persisted.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  import Ecto.Query

  alias BridgeForTeams.Auth.Sessions

  alias BridgeForTeams.{
    Accounts,
    CLI.Login,
    Memberships,
    Orgs,
    Repo
  }

  alias BridgeForTeams.Schema.{
    Organization,
    OrgCreationInvite,
    Project,
    User
  }

  alias BridgeForTeamsWeb.DashboardTeamOnboarding

  setup do
    # Only BridgeForTeams.Repo runs in :auto mode for real cross-transaction races;
    # BillingCore.Repo stays in DashboardCase's :manual sandbox transaction so all
    # setup billing rows roll back automatically with zero cross-DB residue.
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)

    prev_op_slug = SystemsRuntime.get_env(:bridge_for_teams_web, :impersonator_org_slug)

    on_exit(fn ->
      if prev_op_slug do
        SystemsRuntime.put_env(:bridge_for_teams_web, :impersonator_org_slug, prev_op_slug)
      else
        SystemsRuntime.delete_env(:bridge_for_teams_web, :impersonator_org_slug)
      end

      Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    end)

    :ok
  end

  defp start_barrier(parties) when parties >= 2 do
    spawn_link(fn -> barrier_loop(parties, []) end)
  end

  defp barrier_loop(0, waiters) do
    Enum.each(waiters, fn {pid, ref} -> send(pid, {:barrier_go, ref}) end)
  end

  defp barrier_loop(remaining, waiters) do
    receive do
      {:barrier_arrive, pid, ref} ->
        barrier_loop(remaining - 1, [{pid, ref} | waiters])
    end
  end

  defp await_barrier(barrier) do
    ref = make_ref()
    send(barrier, {:barrier_arrive, self(), ref})

    receive do
      {:barrier_go, ^ref} -> :ok
    end
  end

  defp run_two_concurrent(fun1, fun2) do
    parent = self()

    {pid1, ref1} =
      spawn_monitor(fn ->
        send(parent, {:conc_res, :first, fun1.()})
      end)

    {pid2, ref2} =
      spawn_monitor(fn ->
        send(parent, {:conc_res, :second, fun2.()})
      end)

    r1 =
      receive do
        {:conc_res, :first, res} -> res
      end

    r2 =
      receive do
        {:conc_res, :second, res} -> res
      end

    receive do
      {:DOWN, ^ref1, :process, ^pid1, _} -> :ok
    end

    receive do
      {:DOWN, ^ref2, :process, ^pid2, _} -> :ok
    end

    [r1, r2]
  end

  test "concurrent ensure-swarm across separate DB connections creates exactly one standard project" do
    uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    {:ok, org} = Orgs.create_org(%{"name" => "ConcSwarm #{uniq}", "slug" => "conc-swarm-#{uniq}"})

    {:ok, owner} =
      Accounts.create_user(%{"email" => "conc-owner-#{uniq}@example.com", "name" => "Owner"})

    {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
      Repo.delete_all(from(o in Organization, where: o.id == ^org.id))
      Repo.delete_all(from(u in User, where: u.id == ^owner.id))

      assert Repo.aggregate(from(p in Project, where: p.org_id == ^org.id), :count) == 0
      assert Repo.aggregate(from(o in Organization, where: o.id == ^org.id), :count) == 0
      assert Repo.aggregate(from(u in User, where: u.id == ^owner.id), :count) == 0
    end)

    barrier = start_barrier(2)
    hook = fn -> await_barrier(barrier) end

    results =
      run_two_concurrent(
        fn ->
          DashboardTeamOnboarding.ensure_swarm(org, owner, "owner", after_initial_read: hook)
        end,
        fn ->
          DashboardTeamOnboarding.ensure_swarm(org, owner, "owner", after_initial_read: hook)
        end
      )

    assert Enum.all?(results, &match?({:ok, %{"project" => %{"id" => _}}}, &1))

    ids = Enum.map(results, fn {:ok, %{"project" => %{"id" => id}}} -> id end) |> Enum.uniq()
    assert length(ids) == 1

    created_flags = Enum.map(results, fn {:ok, %{"created" => c}} -> c end) |> Enum.sort()
    assert created_flags == [false, true]

    assert Repo.aggregate(
             from(p in Project, where: p.org_id == ^org.id and p.kind == "standard"),
             :count
           ) == 1
  end

  test "concurrent POST /v1/cli/orgs/invites with same explicit slug returns one 200 and one 409" do
    uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    op_slug = "conc-op-#{uniq}"
    target_slug = "conc-target-#{uniq}"
    SystemsRuntime.put_env(:bridge_for_teams_web, :impersonator_org_slug, op_slug)

    {:ok, op_org} = Orgs.create_org(%{"name" => "ConcOp", "slug" => op_slug})

    {:ok, fde} =
      Accounts.create_user(%{"email" => "conc-fde-#{uniq}@example.com", "name" => "FDE"})

    {:ok, _} = Memberships.put_org_member(op_org.id, fde.id, "admin")
    {:ok, %{token: raw_token, session: session}} = Sessions.create(fde, device: "bft-cli")
    {:ok, _} = Login.grant_cli_session_orgs(session, [op_org.id], fde.id)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
      Repo.delete_all(from(i in OrgCreationInvite, where: i.org_slug == ^target_slug))
      Repo.delete_all(from(o in Organization, where: o.id == ^op_org.id))
      Repo.delete_all(from(u in User, where: u.id == ^fde.id))

      assert Repo.aggregate(
               from(i in OrgCreationInvite, where: i.org_slug == ^target_slug),
               :count
             ) == 0

      assert Repo.aggregate(from(o in Organization, where: o.id == ^op_org.id), :count) == 0
      assert Repo.aggregate(from(u in User, where: u.id == ^fde.id), :count) == 0
    end)

    barrier = start_barrier(2)

    do_post = fn ->
      await_barrier(barrier)

      Phoenix.ConnTest.build_conn()
      |> put_req_header("authorization", "Bearer " <> raw_token)
      |> post("/v1/cli/orgs/invites", %{"name" => "Race Co", "slug" => target_slug})
    end

    conns = run_two_concurrent(do_post, do_post)
    statuses = Enum.map(conns, & &1.status) |> Enum.sort()
    assert statuses == [200, 409]

    conflict_conn = Enum.find(conns, &(&1.status == 409))
    assert Jason.decode!(conflict_conn.resp_body)["error"]["code"] == "org_slug_taken"

    assert Repo.aggregate(
             from(i in OrgCreationInvite, where: i.org_slug == ^target_slug),
             :count
           ) == 1
  end
end
