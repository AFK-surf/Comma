defmodule BridgeForTeams.CxoGlobalReadTest do
  @moduledoc """
  An Organization's CXO global read (`BridgeForTeams.CxoGlobalRead`): only an
  owner turns it on or off, and the sync leaves Salix with exactly the
  active `"standard"` Swarms and active Team Workspaces of the org as the
  `"cxo"` Group's targets, each visible from no earlier than the switch.

  Salix is the real one (erpc to the in-process apps, `SalixStore.CxoReadTargets`
  read back); Comma's answer for Team Workspaces is scripted.
  """
  use BridgeForTeams.DataCase, async: false

  import Ecto.Query

  alias BridgeForTeams.{Accounts, CxoGlobalRead, Memberships, Orgs, Projects, Repo}
  alias BridgeForTeams.Salix.Reconciler
  alias BridgeForTeams.Schema.{Organization, OrgMemberCommaBinding, Project, ReconcileOutbox}
  alias BridgeForTeams.TestSupport.CanonicalAgentClient
  alias SalixStore.CxoReadTargets

  @epoch ~U[2026-12-01 09:00:00.000000Z]

  defmodule Comma do
    @moduledoc false

    # `:workspaces` maps a Team Workspace id to `{group_id, status}`; any
    # other id is not a team Workspace of this org.
    def cxo_read_workspace_groups(_org_id, _tenant_id, ids) do
      known = Map.take(Process.get(:workspaces, %{}), ids)

      {:ok,
       %{
         "active" => for({id, {group, "active"}} <- known, into: %{}, do: {id, group}),
         "provisioning" => for({id, {_group, "provisioning"}} <- known, do: id)
       }}
    end
  end

  # The real Salix; `:on_write`, once, is a write that lands while a run is
  # under way.
  defmodule HookedClient do
    @moduledoc false
    def apply_cxo_global_read(tenant_id, request) do
      with fun when is_function(fun, 0) <- Process.delete(:on_write), do: fun.()
      BridgeForTeams.Salix.Erpc.apply_cxo_global_read(tenant_id, request)
    end
  end

  setup do
    :ok = SystemsClock.manual(epoch: @epoch)
    on_exit(&SystemsClock.reset/0)
    SalixStore.S3.Fake.reset()

    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :comma_team_workspace_adapter)
    SystemsRuntime.put_env(:bridge_for_teams_core, :comma_team_workspace_adapter, Comma)

    on_exit(fn ->
      SystemsRuntime.put_env(:bridge_for_teams_core, :comma_team_workspace_adapter, previous)
    end)

    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme-cxo-read-#{uniq()}"})

    users =
      for role <- ~w(owner admin member), into: %{} do
        {:ok, user} = Accounts.create_user(%{email: "#{role}-#{uniq()}@acme.test", name: role})
        {:ok, _} = Memberships.put_org_member(org.id, user.id, role)
        {String.to_atom(role), user}
      end

    cxo = project!(org, users.owner, "board", "cxo")
    %{org: Repo.get!(Organization, org.id), users: users, cxo: cxo}
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp project!(org, owner, slug, kind) do
    {:ok, project} =
      CanonicalAgentClient.create_provisioned_project(org.id, %{name: slug, slug: slug},
        kind: kind,
        creator_user_id: owner.id
      )

    project
  end

  # A Team Workspace's Group in the org's tenant, as Comma made it.
  defp workspace_group!(org) do
    group_id = SalixStore.Ids.new_group_id(org.salix_tenant_id)

    {:ok, _} =
      BridgeForTeams.Salix.Erpc.create_group(%{
        "tenant_id" => org.salix_tenant_id,
        "group_id" => group_id,
        "name" => "Team"
      })

    group_id
  end

  defp bind!(org, user, workspace_id, status) do
    %OrgMemberCommaBinding{}
    |> OrgMemberCommaBinding.changeset(%{
      org_id: org.id,
      user_id: user.id,
      comma_email: "#{workspace_id}@comma.test",
      comma_user_id: "cu_#{workspace_id}",
      team_workspace_id: workspace_id,
      binding_version: 1,
      status: status
    })
    |> Repo.insert!()
  end

  defp workspace!(id, group, status),
    do: Process.put(:workspaces, Map.put(Process.get(:workspaces, %{}), id, {group, status}))

  defp set!(org, user, enabled) do
    {:ok, status} =
      CxoGlobalRead.set_enabled(Repo.get!(Organization, org.id), enabled, actor_user_id: user.id)

    status
  end

  # Every pending row runs now, its backoff waited out.
  defp drain! do
    SystemsClock.advance(300_000)
    CanonicalAgentClient.drain()
  end

  defp targets(org) do
    {:ok, rows} = CxoReadTargets.list(org.salix_tenant_id)
    Map.new(rows, &{&1.group_id, {&1.target_kind, &1.visible_from}})
  end

  defp cxo_flag(project) do
    {:ok, group} = BridgeForTeams.Salix.Erpc.get_group(project.salix_group_id)
    group["cxo_global_read"]
  end

  defp pending_syncs(org) do
    from(r in ReconcileOutbox,
      where:
        r.op == "sync_cxo_global_read" and r.aggregate_id == ^org.id and r.status == "pending"
    )
    |> Repo.aggregate(:count)
  end

  test "only an owner turns it on or off; on again starts a later visible_from", %{
    org: org,
    users: users,
    cxo: cxo
  } do
    swarm = project!(org, users.owner, "sales", "standard")

    for role <- [:admin, :member] do
      assert {:error, :forbidden} =
               CxoGlobalRead.set_enabled(org, true, actor_user_id: users[role].id)
    end

    assert Repo.get!(Organization, org.id).cxo_global_read_enabled_at == nil
    assert pending_syncs(org) == 0

    SystemsClock.advance(60_000)
    first = set!(org, users.owner, true)
    assert first.enabled
    assert pending_syncs(org) == 1
    # On while on keeps the time.
    assert set!(org, users.owner, true) == first

    drain!()
    assert targets(org) == %{swarm.salix_group_id => {"standard_swarm", first.effective_at}}
    assert cxo_flag(cxo) == true

    SystemsClock.advance(60_000)
    assert set!(org, users.owner, false) == %{enabled: false, effective_at: nil}
    drain!()
    assert targets(org) == %{}
    assert cxo_flag(cxo) == false

    SystemsClock.advance(60_000)
    second = set!(org, users.owner, true)
    assert DateTime.compare(second.effective_at, first.effective_at) == :gt
    drain!()
    assert targets(org) == %{swarm.salix_group_id => {"standard_swarm", second.effective_at}}
    assert cxo_flag(cxo) == true

    assert [_ | _] =
             BridgeForTeams.Observability.list_audit_logs(org.id,
               action: "org.cxo_global_read.updated"
             )
  end

  test "targets are exactly the active standard Swarms and active Team Workspaces", %{
    org: org,
    users: users,
    cxo: cxo
  } do
    swarm = project!(org, users.owner, "sales", "standard")
    gone = project!(org, users.owner, "old", "standard")
    {:ok, _} = Projects.archive_project(gone)
    private = project!(org, users.owner, "private", "privacy")

    {:ok, other} = Accounts.create_user(%{email: "other-#{uniq()}@acme.test", name: "other"})
    {:ok, _} = Memberships.put_org_member(org.id, other.id, "member")

    team = workspace_group!(org)
    suspended = workspace_group!(org)
    workspace!("ws_team", team, "active")
    workspace!("ws_suspended", suspended, "active")
    active_binding = bind!(org, users.member, "ws_team", "active")
    bind!(org, users.admin, "ws_suspended", "suspended")
    # Comma does not answer for a Workspace that is no team Workspace of the
    # org (a personal one): it is left out.
    bind!(org, other, "ws_personal", "active")

    on = set!(org, users.owner, true)
    drain!()

    assert targets(org) == %{
             swarm.salix_group_id => {"standard_swarm", on.effective_at},
             team => {"team_workspace", on.effective_at}
           }

    for project <- [gone, private, cxo],
        do: refute(Map.has_key?(targets(org), project.salix_group_id))

    # Archiving the Swarm or ending the binding takes the target out at once.
    {:ok, _} = Projects.archive_project(swarm)

    {:ok, _} =
      active_binding
      |> OrgMemberCommaBinding.changeset(%{status: "suspended"})
      |> Repo.update()

    drain!()
    assert targets(org) == %{}
    assert cxo_flag(cxo) == true
  end

  test "visible_from is the later of the switch and the target's own start", %{
    org: org,
    users: users
  } do
    before = project!(org, users.owner, "before", "standard")
    SystemsClock.advance(60_000)
    on = set!(org, users.owner, true)
    drain!()

    SystemsClock.advance(60_000)
    later = project!(org, users.owner, "later", "standard")

    SystemsClock.advance(60_000)
    team = workspace_group!(org)
    workspace!("ws_late", team, "active")
    binding = bind!(org, users.member, "ws_late", "active")

    drain!()

    assert targets(org) == %{
             before.salix_group_id => {"standard_swarm", on.effective_at},
             later.salix_group_id => {"standard_swarm", later.created_at},
             team => {"team_workspace", binding.activated_at}
           }

    assert DateTime.compare(later.created_at, on.effective_at) == :gt
    assert DateTime.compare(binding.activated_at, later.created_at) == :gt
  end

  test "a Team Workspace still being made is added once it is active", %{
    org: org,
    users: users
  } do
    team = workspace_group!(org)
    workspace!("ws_new", team, "provisioning")
    bind!(org, users.member, "ws_new", "active")
    on = set!(org, users.owner, true)

    drain!()
    assert targets(org) == %{}
    assert pending_syncs(org) > 0

    workspace!("ws_new", team, "active")
    drain!()
    assert targets(org) == %{team => {"team_workspace", on.effective_at}}
    assert pending_syncs(org) == 0
  end

  test "while the switch is off, Swarm and binding changes enqueue nothing", %{
    org: org,
    users: users
  } do
    swarm = project!(org, users.owner, "sales", "standard")
    {:ok, _} = Projects.archive_project(swarm)
    team = workspace_group!(org)
    workspace!("ws_off", team, "active")
    binding = bind!(org, users.member, "ws_off", "active")

    {:ok, _} =
      binding |> OrgMemberCommaBinding.changeset(%{status: "suspended"}) |> Repo.update()

    # The new binding row is synced (a running sync cannot see it); the
    # rest is not.
    assert pending_syncs(org) == 1
  end

  test "a write enqueued while a run is under way makes that run go again", %{
    org: org,
    users: users
  } do
    swarm = project!(org, users.owner, "sales", "standard")
    set!(org, users.owner, true)
    drain!()
    assert Map.has_key?(targets(org), swarm.salix_group_id)

    # Two pending rows; the newer one runs first (the older one waits out a
    # backoff it was given).
    :ok = CxoGlobalRead.enqueue(org.id)
    :ok = CxoGlobalRead.enqueue(org.id)

    [older, newer] =
      from(r in ReconcileOutbox,
        where: r.op == "sync_cxo_global_read" and r.status == "pending",
        order_by: [asc: r.created_at, asc: r.id]
      )
      |> Repo.all()

    far = SystemsClock.system_time(:millisecond) + 3_600_000

    older
    |> ReconcileOutbox.changeset(%{payload: Map.put(older.payload, "last_tried_at_ms", far)})
    |> Repo.update!()

    # While the newer row runs, a write enqueues: with two rows pending it
    # only makes the newer one due again. That write's effect is not yet
    # visible to the run (it lands after the run's last read).
    Process.put(:on_write, fn -> :ok = CxoGlobalRead.enqueue(org.id) end)
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, HookedClient)

    try do
      {:ok, _} = Reconciler.drain_once(limit: 1)
    after
      SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous)
    end

    # The run did not settle its row: it runs again.
    assert %{status: "pending", payload: %{"gen" => 1}} = Repo.get!(ReconcileOutbox, newer.id)

    from(p in Project, where: p.id == ^swarm.id)
    |> Repo.update_all(set: [archived_at: SystemsClock.utc_now(), status: "archived"])

    drain!()
    assert targets(org) == %{}
    assert pending_syncs(org) == 0
  end
end
