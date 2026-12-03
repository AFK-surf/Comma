defmodule Salix.Control.CxoGlobalReadTest do
  @moduledoc """
  Salix's side of CXO global read: only the CFT sync sets `cxo_global_read`,
  only on a `"cxo"` Group; the target projection holds only existing visible
  Groups of the tenant that are no `"cxo"` or `"privacy"` Group, replaced
  whole on each sync and cleared when the switch is off.
  """
  use SystemsClock.Case, async: false

  alias Salix.Control.{CxoGlobalRead, Groups, Tenants}
  alias SalixStore.{CxoReadTargets, Ids}

  @at ~U[2026-12-01 09:00:00.000000Z]

  setup do
    prev_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    on_exit(fn -> SystemsRuntime.put_env(:salix_store, :s3_backend, prev_store) end)

    {:ok, tenant} = Tenants.create(%{"name" => "Acme"})
    tenant_id = tenant["tenant_id"]
    on_exit(fn -> CxoReadTargets.clear(tenant_id) end)
    %{tenant_id: tenant_id, cxo: group!(tenant_id, %{"project_kind" => "cxo"})}
  end

  defp group!(tenant_id, attrs) do
    {:ok, %{"group_id" => id}} =
      Groups.create_preallocated(
        Map.put(attrs, "name", "G"),
        tenant_id,
        Ids.new_group_id(tenant_id)
      )

    id
  end

  defp target(group_id, kind \\ "standard_swarm", at \\ @at),
    do: %{"group_id" => group_id, "target_kind" => kind, "visible_from" => at}

  defp rows(tenant_id) do
    {:ok, rows} = CxoReadTargets.list(tenant_id)
    Map.new(rows, &{&1.group_id, {&1.target_kind, &1.visible_from}})
  end

  defp flag(group_id) do
    {:ok, group} = Groups.get(group_id)
    group["cxo_global_read"]
  end

  test "only a cxo Group takes cxo_global_read, and no Group write can set it", %{
    tenant_id: tenant_id,
    cxo: cxo
  } do
    standard = group!(tenant_id, %{})

    assert {:error, {:bad_request, "cxo_global_read is only for a cxo group"}} =
             Groups.set_cxo_global_read(standard, tenant_id, true)

    refute flag(standard)

    assert {:error, {:bad_request, "unsupported group update fields: cxo_global_read"}} =
             Groups.update(cxo, %{"cxo_global_read" => true}, tenant_id)

    assert {:error, {:bad_request, "unsupported group create fields: cxo_global_read"}} =
             Groups.create(%{"name" => "X", "cxo_global_read" => true}, tenant_id)

    refute flag(cxo)
    assert {:ok, %{"cxo_global_read" => true}} = Groups.set_cxo_global_read(cxo, tenant_id, true)
    assert flag(cxo) == true
  end

  test "a sync keeps only readable Groups and replaces the tenant's set whole", %{
    tenant_id: tenant_id,
    cxo: cxo
  } do
    swarm = group!(tenant_id, %{})
    team = group!(tenant_id, %{})
    privacy = group!(tenant_id, %{"project_kind" => "privacy"})
    hidden = group!(tenant_id, %{"purpose" => "collaboration", "hidden" => true})
    not_yet = Ids.new_group_id(tenant_id)
    later = DateTime.add(@at, 60, :second)

    assert {:ok, result} =
             CxoGlobalRead.apply(tenant_id, %{
               "enabled" => true,
               "cxo_groups" => [%{"group_id" => cxo, "enabled" => true}],
               "targets" => [
                 target(swarm),
                 target(team, "team_workspace", later),
                 target(privacy),
                 target(cxo),
                 target(hidden),
                 target(not_yet)
               ]
             })

    assert result["targets"] == 2
    assert result["missing"] == [not_yet]
    assert result["rejected"] == Enum.sort([privacy, cxo, hidden])

    assert rows(tenant_id) == %{
             swarm => {"standard_swarm", @at},
             team => {"team_workspace", later}
           }

    assert flag(cxo) == true

    # The next sync's set replaces this one: a Group not named is gone.
    assert {:ok, %{"targets" => 1, "missing" => []}} =
             CxoGlobalRead.apply(tenant_id, %{
               "enabled" => true,
               "cxo_groups" => [%{"group_id" => cxo, "enabled" => true}],
               "targets" => [target(team, "team_workspace", later)]
             })

    assert rows(tenant_id) == %{team => {"team_workspace", later}}

    # Off: the flag first, then every row of the tenant.
    assert {:ok, %{"targets" => 0}} =
             CxoGlobalRead.apply(tenant_id, %{
               "enabled" => false,
               "cxo_groups" => [%{"group_id" => cxo, "enabled" => false}],
               "targets" => []
             })

    assert rows(tenant_id) == %{}
    assert flag(cxo) == false
  end

  test "a sync reads only the Groups that become targets", %{tenant_id: tenant_id, cxo: cxo} do
    [a, b, c] = for _ <- 1..3, do: group!(tenant_id, %{})

    counted = fn group_id ->
      Process.put(:reads, [group_id | Process.get(:reads, [])])
      Groups.get(group_id)
    end

    sync = fn ids ->
      Process.put(:reads, [])

      {:ok, %{"missing" => []}} =
        CxoGlobalRead.apply(
          tenant_id,
          %{
            "enabled" => true,
            "cxo_groups" => [%{"group_id" => cxo, "enabled" => true}],
            "targets" => Enum.map(ids, &target/1)
          },
          get_group: counted
        )

      Process.get(:reads)
    end

    assert Enum.sort(sync.([a, b])) == Enum.sort([a, b])
    # The same set again reads nothing.
    assert sync.([a, b]) == []
    # One new target is the one read; a dropped one is deleted.
    assert sync.([b, c]) == [c]
    assert Map.keys(rows(tenant_id)) |> Enum.sort() == Enum.sort([b, c])
  end

  test "a Group of another tenant refuses the whole sync", %{tenant_id: tenant_id, cxo: cxo} do
    swarm = group!(tenant_id, %{})
    {:ok, other} = Tenants.create(%{"name" => "Other"})
    foreign = group!(other["tenant_id"], %{})

    assert {:error, {:bad_request, "target group must belong to the tenant"}} =
             CxoGlobalRead.apply(tenant_id, %{
               "enabled" => true,
               "cxo_groups" => [%{"group_id" => cxo, "enabled" => true}],
               "targets" => [target(swarm), target(foreign)]
             })

    assert rows(tenant_id) == %{}
    refute flag(cxo)
  end
end
