defmodule Salix.Control.GroupProjectKindTest do
  @moduledoc """
  A Group's `project_kind`: set only when the owning Project creates its
  preallocated Group, one of the known kinds, and never changed afterwards.
  A `"cxo"` Group's inbound whitelist is on from its creation and cannot be
  turned off.
  """
  use SystemsClock.Case, async: false

  alias Salix.Control.{Groups, Tenants}
  alias SalixStore.Ids

  setup do
    prev_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    on_exit(fn -> SystemsRuntime.put_env(:salix_store, :s3_backend, prev_store) end)

    {:ok, tenant} = Tenants.create(%{"name" => "Default"})
    %{tenant_id: tenant["tenant_id"]}
  end

  defp preallocate(tenant_id, attrs),
    do: Groups.create_preallocated(attrs, tenant_id, Ids.new_group_id(tenant_id))

  test "the Project's kind is stored once and cannot be changed", %{tenant_id: tenant_id} do
    for kind <- ~w(standard privacy cxo) do
      assert {:ok, %{"group_id" => group_id, "project_kind" => ^kind}} =
               preallocate(tenant_id, %{"name" => kind, "project_kind" => kind})

      assert {:ok, %{"project_kind" => ^kind}} = Groups.get(group_id, tenant_id)

      assert {:error, {:bad_request, "project_kind is immutable"}} =
               Groups.update(group_id, %{"project_kind" => "standard"}, tenant_id)

      assert {:error, {:bad_request, "unsupported group update fields: " <> _}} =
               Groups.update(group_id, %{"project_kind" => "cxo", "bogus" => 1}, tenant_id)

      assert {:ok, %{"project_kind" => ^kind}} = Groups.get(group_id, tenant_id)
    end
  end

  test "a Group created without a kind holds none", %{tenant_id: tenant_id} do
    assert {:ok, group} = preallocate(tenant_id, %{"name" => "Legacy"})
    refute Map.has_key?(group, "project_kind")
  end

  test "an unknown kind, and a kind on a Group no Project owns, are refused", %{
    tenant_id: tenant_id
  } do
    assert {:error, {:bad_request, "project_kind must be one of: " <> _}} =
             preallocate(tenant_id, %{"name" => "Odd", "project_kind" => "secret"})

    assert {:error, {:bad_request, "project_kind is set by the group's project"}} =
             Groups.create(%{"name" => "Direct", "project_kind" => "cxo"}, tenant_id)
  end

  test "a cxo Group is created with its inbound whitelist on and it stays on", %{
    tenant_id: tenant_id
  } do
    assert {:ok, %{"group_id" => group_id, "inbound_whitelist" => whitelist}} =
             preallocate(tenant_id, %{"name" => "Board", "project_kind" => "cxo"})

    assert whitelist == %{"restricted" => true, "members" => []}

    # It cannot be created unlocked.
    assert {:error, {:bad_request, "inbound_whitelist of a cxo group is always restricted"}} =
             preallocate(tenant_id, %{
               "name" => "Board 2",
               "project_kind" => "cxo",
               "inbound_whitelist" => %{"restricted" => false, "members" => []}
             })

    owner = "provider_user|imc_f|ou_owner"

    assert {:error, {:bad_request, "inbound_whitelist of a cxo group is always restricted"}} =
             Groups.update(
               group_id,
               %{"inbound_whitelist" => %{"restricted" => false, "members" => [owner]}},
               tenant_id
             )

    assert {:ok, _} =
             Groups.update(
               group_id,
               %{
                 "inbound_whitelist" => %{"restricted" => true, "members" => [owner]},
                 "lead_principals" => [owner]
               },
               tenant_id
             )

    assert {:ok, %{"inbound_whitelist" => %{"restricted" => true, "members" => [^owner]}}} =
             Groups.get(group_id, tenant_id)
  end

  test "a standard Group's inbound whitelist holds at most 500 provider users", %{
    tenant_id: tenant_id
  } do
    assert {:ok, %{"group_id" => group_id} = group} =
             preallocate(tenant_id, %{"name" => "Sales"})

    refute Map.has_key?(group, "inbound_whitelist")

    keys = for n <- 1..501, do: "provider_user|imc_f|ou_#{n}"

    assert {:ok, %{"inbound_whitelist" => %{"restricted" => false}}} =
             Groups.update(
               group_id,
               %{
                 "inbound_whitelist" => %{
                   "restricted" => false,
                   "members" => Enum.take(keys, 500)
                 }
               },
               tenant_id
             )

    for invalid <- [
          %{"inbound_whitelist" => %{"restricted" => true, "members" => keys}},
          %{"inbound_whitelist" => %{"restricted" => true, "members" => ["ou_bare"]}},
          %{"inbound_whitelist" => %{"restricted" => "yes", "members" => []}},
          %{
            "inbound_whitelist" => %{
              "restricted" => false,
              "members" => [],
              "deny_external" => "yes"
            }
          },
          %{"inbound_whitelist" => %{"restricted" => false, "members" => [], "extra" => true}},
          %{"lead_principals" => ["comma_user|u1"]}
        ] do
      assert {:error, {:bad_request, _message}} = Groups.update(group_id, invalid, tenant_id)
    end

    assert {:ok,
            %{
              "inbound_whitelist" => %{
                "restricted" => false,
                "members" => [],
                "deny_external" => true
              }
            }} =
             Groups.update(
               group_id,
               %{
                 "inbound_whitelist" => %{
                   "restricted" => false,
                   "members" => [],
                   "deny_external" => true
                 }
               },
               tenant_id
             )

    # Approving a whitelist join preserves deny_external and departments.
    dept_rule = %{
      "connect_id" => "imc_f",
      "department_id" => "od_eng",
      "include_children" => true
    }

    assert {:ok,
            %{
              "inbound_whitelist" => %{
                "restricted" => false,
                "members" => [],
                "deny_external" => true,
                "departments" => [^dept_rule]
              }
            }} =
             Groups.update(
               group_id,
               %{
                 "inbound_whitelist" => %{
                   "restricted" => false,
                   "members" => [],
                   "deny_external" => true,
                   "departments" => [dept_rule]
                 }
               },
               tenant_id
             )

    joined = "provider_user|imc_f|ou_joined"
    assert :ok = Groups.add_inbound_whitelist_member(group_id, joined)

    assert {:ok,
            %{
              "inbound_whitelist" => %{
                "restricted" => false,
                "members" => [^joined],
                "deny_external" => true,
                "departments" => [^dept_rule]
              }
            }} = Groups.get(group_id, tenant_id)

    # department_principals accepts up to 2,000 provider user keys and rejects invalid ones.
    dept_key = "provider_user|imc_f|ou_dept_1"

    assert {:ok, %{"department_principals" => [^dept_key]}} =
             Groups.update(group_id, %{"department_principals" => [dept_key]}, tenant_id)

    for invalid <- [
          %{"department_principals" => ["ou_bare"]},
          %{
            "inbound_whitelist" => %{
              "restricted" => true,
              "members" => [],
              "departments" => [%{"connect_id" => "imc_f", "department_id" => ""}]
            }
          }
        ] do
      assert {:error, {:bad_request, _}} = Groups.update(group_id, invalid, tenant_id)
    end
  end

  # Strict Swarm governance (`BridgeForTeams.SwarmGovernance`): a new Group
  # may start with memory writes locked and the switch on; only the CFT sync
  # changes the switch later.
  test "a governed Group starts with locked memory writes and holds the switch", %{
    tenant_id: tenant_id
  } do
    locked = %{"restricted" => true, "writers" => []}

    assert {:ok, %{"group_id" => group_id} = group} =
             preallocate(tenant_id, %{
               "name" => "Legal",
               "memory_writers" => locked,
               "strict_governance" => true
             })

    assert %{"memory_writers" => ^locked, "strict_governance" => true} = group

    assert {:ok, %{"strict_governance" => false}} =
             Groups.update(group_id, %{"strict_governance" => false}, tenant_id)

    assert {:error, {:bad_request, _}} =
             Groups.update(group_id, %{"strict_governance" => "on"}, tenant_id)

    assert {:error, {:bad_request, _}} =
             preallocate(tenant_id, %{"name" => "Bad", "memory_writers" => %{"restricted" => 1}})

    assert {:ok, group} = preallocate(tenant_id, %{"name" => "Plain"})
    refute Map.has_key?(group, "strict_governance")
    refute Map.has_key?(group, "memory_writers")
  end

  test "an approved join adds one member, once, and only to a standard Group", %{
    tenant_id: tenant_id
  } do
    {:ok, %{"group_id" => group_id}} = preallocate(tenant_id, %{"name" => "Sales"})
    key = "provider_user|imc_f|ou_new"

    assert :ok = Groups.add_inbound_whitelist_member(group_id, key)
    assert :ok = Groups.add_inbound_whitelist_member(group_id, key)

    assert {:ok, %{"inbound_whitelist" => %{"restricted" => false, "members" => [^key]}}} =
             Groups.get(group_id, tenant_id)

    full = for n <- 1..500, do: "provider_user|imc_f|ou_#{n}"

    {:ok, _group} =
      Groups.update(
        group_id,
        %{"inbound_whitelist" => %{"restricted" => true, "members" => full}},
        tenant_id
      )

    assert {:error, :inbound_whitelist_full} =
             Groups.add_inbound_whitelist_member(group_id, key)

    assert {:ok, %{"inbound_whitelist" => %{"members" => ^full}}} =
             Groups.get(group_id, tenant_id)

    for kind <- ~w(cxo privacy) do
      {:ok, %{"group_id" => locked}} =
        preallocate(tenant_id, %{"name" => kind, "project_kind" => kind})

      assert {:error, :inbound_whitelist_locked} =
               Groups.add_inbound_whitelist_member(locked, key)
    end
  end

  test "patch_inbound_whitelist updates fields atomically without clobbering concurrent edits and prunes revoked department principals",
       %{tenant_id: tenant_id} do
    {:ok, %{"group_id" => group_id}} = preallocate(tenant_id, %{"name" => "Eng"})
    approved = "provider_user|imc_f|ou_approved"
    dept_f = %{"connect_id" => "imc_f", "department_id" => "od_eng", "include_children" => true}
    dept_l = %{"connect_id" => "imc_l", "department_id" => "od_ops", "include_children" => false}

    assert :ok = Groups.add_inbound_whitelist_member(group_id, approved)

    # Toggling deny_external alone preserves card-approved members.
    assert {:ok, %{"inbound_whitelist" => %{"deny_external" => true, "members" => [^approved]}}} =
             Groups.patch_inbound_whitelist(group_id, tenant_id, %{"deny_external" => true})

    # Adding departments preserves deny_external and members.
    assert {:ok, _} =
             Groups.patch_inbound_whitelist(group_id, tenant_id, %{"add_department" => dept_f})

    assert {:ok, _} =
             Groups.patch_inbound_whitelist(group_id, tenant_id, %{"add_department" => dept_l})

    {:ok, _} =
      Groups.update(
        group_id,
        %{
          "department_principals" => [
            "provider_user|imc_f|ou_dev1",
            "provider_user|imc_l|ou_ops1"
          ]
        },
        tenant_id
      )

    # Removing dept_f immediately prunes imc_f keys while keeping imc_l keys.
    assert {:ok,
            %{
              "inbound_whitelist" => %{
                "departments" => [^dept_l],
                "deny_external" => true,
                "members" => [^approved]
              },
              "department_principals" => ["provider_user|imc_l|ou_ops1"]
            }} =
             Groups.patch_inbound_whitelist(group_id, tenant_id, %{
               "remove_department" => %{"connect_id" => "imc_f", "department_id" => "od_eng"}
             })

    # Removing the last department clears department_principals immediately.
    assert {:ok, %{"department_principals" => []}} =
             Groups.patch_inbound_whitelist(group_id, tenant_id, %{
               "remove_department" => %{"connect_id" => "imc_l", "department_id" => "od_ops"}
             })
  end
end
