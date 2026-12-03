defmodule Comma.TeamWorkspaceOrgProjectionTest do
  use Comma.DataCase, async: false

  alias Comma.Data.Workspace
  alias Comma.{Repo, TeamWorkspaces, WorkspaceBootstrap}
  alias SalixStore.Ids

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, {:shared, self()})

    org_id = unique("org")
    org_tenant = Ids.new_tenant_id()
    alice = create_user!("alice")
    bob = create_user!("bob")

    alice_ws = provision!(alice, org_id, org_tenant, "Acme", "bft_alice")
    bob_ws = provision!(bob, org_id, org_tenant, "Acme", "bft_bob")

    other_org_ws =
      provision!(alice, unique("org_other"), Ids.new_tenant_id(), "Other Co", "bft_alice_other")

    %{
      org_id: org_id,
      org_tenant: org_tenant,
      alice: alice,
      alice_ws: alice_ws,
      bob_ws: bob_ws,
      other_org_ws: other_org_ws
    }
  end

  defp unique(prefix), do: "#{prefix}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

  defp create_user!(prefix) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{unique(prefix)}@comma.test"})
    user
  end

  defp provision!(user, org_id, org_tenant, org_name, bft_user_id, extra \\ %{}) do
    {:ok, ws} =
      TeamWorkspaces.provision_for_member(
        Map.merge(
          %{
            org_id: org_id,
            org_name: org_name,
            org_salix_tenant_id: org_tenant,
            bft_user_id: bft_user_id,
            comma_user_id: user["id"],
            binding_id: "bnd_#{bft_user_id}",
            binding_version: 1
          },
          extra
        )
      )

    ws["id"]
  end

  defp row(id), do: Repo.get!(Workspace, id)

  defp org_snapshot(name, extra \\ %{}) do
    Map.merge(
      %{
        "name" => name,
        "slug" => "acme",
        "icon_hash" => nil,
        "status" => "active",
        "model_policy" => %{
          "allowed_models" => [],
          "default_router_model" => nil,
          "default_task_model" => nil
        }
      },
      extra
    )
  end

  test "org snapshot reaches every team workspace of the org and nothing else", ctx do
    {:ok, std} = WorkspaceBootstrap.ensure_default(ctx.alice["id"])
    std_id = std["workspace"]["id"]
    std_before = row(std_id)

    # Bob renamed his workspace: the org rename keeps his name.
    from(w in Workspace, where: w.id == ^ctx.bob_ws) |> Repo.update_all(set: [name: "Bob's"])

    hash = String.duplicate("ab", 32)

    policy = %{
      "allowed_models" => [%{"kind" => "claude"}],
      "default_router_model" => %{"kind" => "claude"},
      "default_task_model" => nil
    }

    assert {:ok, %{org_rows: 2, member_rows: 0}} =
             TeamWorkspaces.apply_org_projection(%{
               org_id: ctx.org_id,
               version: 3,
               org:
                 org_snapshot("Acme Global", %{
                   "slug" => "acme-global",
                   "icon_hash" => hash,
                   "model_policy" => policy
                 })
             })

    alice_ws = row(ctx.alice_ws)
    assert alice_ws.org_name == "Acme Global"
    assert alice_ws.name == "Acme Global"
    assert alice_ws.org_slug == "acme-global"
    assert alice_ws.org_icon_hash == hash
    assert alice_ws.org_status == "active"
    assert alice_ws.org_model_policy == policy
    assert alice_ws.org_projection_version == 3

    bob_ws = row(ctx.bob_ws)
    assert bob_ws.org_name == "Acme Global"
    assert bob_ws.name == "Bob's"

    other = row(ctx.other_org_ws)
    assert other.org_name == "Other Co"
    assert other.org_projection_version == 0

    std_after = row(std_id)
    assert std_after.kind == "standard"
    assert std_after.name == std_before.name
    assert is_nil(std_after.org_name) and is_nil(std_after.org_slug)
    assert std_after.org_projection_version == 0 and std_after.org_role_version == 0
  end

  test "late, replayed or out-of-order snapshots never roll back a newer value", ctx do
    assert {:ok, %{org_rows: 2}} =
             TeamWorkspaces.apply_org_projection(%{
               org_id: ctx.org_id,
               version: 5,
               org: org_snapshot("New Name")
             })

    # Older snapshot delivered late.
    assert {:ok, %{org_rows: 0}} =
             TeamWorkspaces.apply_org_projection(%{
               org_id: ctx.org_id,
               version: 4,
               org: org_snapshot("Old Name")
             })

    # Replay of the same version.
    assert {:ok, %{org_rows: 0}} =
             TeamWorkspaces.apply_org_projection(%{
               org_id: ctx.org_id,
               version: 5,
               org: org_snapshot("New Name")
             })

    assert %{org_name: "New Name", name: "New Name", org_projection_version: 5} =
             row(ctx.alice_ws)

    member = fn role -> %{"bft_user_id" => "bft_alice", "role" => role} end

    assert {:ok, %{member_rows: 1}} =
             TeamWorkspaces.apply_org_projection(%{
               org_id: ctx.org_id,
               version: 7,
               member: member.("admin")
             })

    assert {:ok, %{member_rows: 0}} =
             TeamWorkspaces.apply_org_projection(%{
               org_id: ctx.org_id,
               version: 6,
               member: member.("member")
             })

    assert %{org_role: "admin", org_role_version: 7} = row(ctx.alice_ws)
    # Bob's role and the org fields have their own watermarks.
    assert %{org_role: nil, org_role_version: 0} = row(ctx.bob_ws)
    assert %{org_name: "New Name", org_projection_version: 5} = row(ctx.alice_ws)

    # A provision that carries an older snapshot keeps the newer projection.
    provision!(ctx.alice, ctx.org_id, ctx.org_tenant, "Old Name", "bft_alice", %{
      binding_version: 2,
      org_projection_version: 4,
      org_slug: "old",
      org_role: "member"
    })

    assert %{
             org_name: "New Name",
             name: "New Name",
             org_slug: "acme",
             org_role: "admin",
             org_projection_version: 5,
             org_role_version: 7
           } = row(ctx.alice_ws)

    # A newer provision snapshot applies.
    provision!(ctx.alice, ctx.org_id, ctx.org_tenant, "Newest", "bft_alice", %{
      binding_version: 3,
      org_projection_version: 8,
      org_slug: "newest",
      org_role: "owner"
    })

    assert %{
             org_name: "Newest",
             name: "Newest",
             org_slug: "newest",
             org_role: "owner",
             org_projection_version: 8,
             org_role_version: 8
           } = row(ctx.alice_ws)
  end

  test "rejects a projection without an org id, version, org name or member id", ctx do
    for params <- [
          %{version: 1, org: org_snapshot("X")},
          %{org_id: ctx.org_id, org: org_snapshot("X")},
          %{org_id: ctx.org_id, version: 1, org: %{"slug" => "x"}},
          %{org_id: ctx.org_id, version: 1, member: %{"role" => "admin"}}
        ] do
      assert {:error, :invalid_org_projection} = TeamWorkspaces.apply_org_projection(params)
    end
  end

  test "apply_org_projection broadcasts team_org_changed only when org rows advance", ctx do
    org_id = ctx.org_id
    assert :ok = TeamWorkspaces.subscribe_org(%{"kind" => "team", "org_id" => org_id})

    hash = String.duplicate("cd", 32)

    assert {:ok, %{org_rows: 2, member_rows: 0}} =
             TeamWorkspaces.apply_org_projection(%{
               org_id: org_id,
               version: 1,
               org: org_snapshot("Acme", %{"icon_hash" => hash})
             })

    assert_received {:team_org_changed, ^org_id}

    # Stale/same-version replay updates zero rows and must not broadcast.
    assert {:ok, %{org_rows: 0, member_rows: 0}} =
             TeamWorkspaces.apply_org_projection(%{
               org_id: org_id,
               version: 1,
               org: org_snapshot("Acme", %{"icon_hash" => hash})
             })

    refute_received {:team_org_changed, ^org_id}
  end
end
