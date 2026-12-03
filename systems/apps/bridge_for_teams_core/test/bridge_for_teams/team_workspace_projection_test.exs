defmodule BridgeForTeams.TeamWorkspaceProjectionTest do
  # End to end through the real `TeamWorkspaceAdapter` into `Comma.TeamWorkspaces`
  # on this node, with both databases in the sandbox.
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{
    Accounts,
    Memberships,
    Orgs,
    TeamWorkspaceBindings,
    TeamWorkspaceBridge,
    TeamWorkspaceProjection
  }

  alias BridgeForTeams.Salix.Reconciler
  alias BridgeForTeams.Schema.{Organization, ReconcileOutbox}

  @comma_repo :"Elixir.Comma.Repo"
  @comma_workspace :"Elixir.Comma.Data.Workspace"
  @comma_accounts :"Elixir.Comma.Accounts"
  @icon "data:image/png;base64," <> String.duplicate("iVBORw0KGgo", 2_000)

  setup do
    comma_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(@comma_repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(comma_owner) end)

    n = SystemsRuntime.Proc.unique_integer([:positive])
    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme-#{n}"})
    {:ok, owner} = Accounts.create_user(%{email: "owner-#{n}@acme.test", name: "Owner"})
    {:ok, member} = Accounts.create_user(%{email: "alice-#{n}@acme.test", name: "Alice"})
    {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")

    comma_email = "alice-comma-#{n}@example.com"
    {:ok, comma_user} = apply(@comma_accounts, :create_user, [%{"email" => comma_email}])

    %{org: org, owner: owner, member: member, comma_user_id: comma_user["id"], email: comma_email}
  end

  defp accept!(ctx, org) do
    {:ok, binding, :bound} =
      TeamWorkspaceBindings.bind_member(org, ctx.member.id, ctx.email,
        actor_user_id: ctx.owner.id
      )

    {:ok, [_]} = TeamWorkspaceBridge.claim_pending_bindings(ctx.comma_user_id, ctx.email)

    {:ok, %{workspace: ws}} =
      TeamWorkspaceBridge.accept_member_binding(%{
        comma_user_id: ctx.comma_user_id,
        binding_id: binding.id,
        binding_version: binding.binding_version
      })

    ws["id"]
  end

  defp comma_row(ws_id), do: apply(@comma_repo, :get!, [@comma_workspace, ws_id])

  defp pending_projection_rows(org_id) do
    Repo.all(
      from(r in ReconcileOutbox,
        where:
          r.op == "team_workspace_projection" and r.aggregate_id == ^org_id and
            r.status == "pending"
      )
    )
  end

  test "org and member-role changes reach the member's Team Comma Workspace", ctx do
    # No Team Workspace yet: the version advances, nothing is enqueued.
    {:ok, org} = Orgs.update_org(ctx.org, %{"name" => "Acme Inc"})
    assert org.team_projection_version == 1
    assert pending_projection_rows(org.id) == []

    # Provisioning carries the current snapshot and version.
    ws_id = accept!(ctx, org)

    assert %{
             org_name: "Acme Inc",
             name: "Acme Inc",
             org_slug: slug,
             org_role: "member",
             org_projection_version: 1,
             org_role_version: 1
           } = comma_row(ws_id)

    assert slug == org.slug
    assert TeamWorkspaceBridge.get_org_icon(org.id) == {:ok, nil}

    assert TeamWorkspaceBridge.get_org_icon("00000000-0000-4000-8000-000000000000") ==
             {:error, :not_found}

    assert TeamWorkspaceBridge.get_org_icon("org_not_a_uuid") == {:error, :not_found}

    {:ok, org} =
      Orgs.update_org(org, %{
        "name" => "Acme Global",
        "slug" => org.slug <> "-global",
        "icon" => @icon,
        "allowed_models" => [%{"kind" => "claude"}]
      })

    assert org.team_projection_version == 2
    assert [_] = pending_projection_rows(org.id)
    assert {:ok, 1} = Reconciler.settle_aggregate("team_workspace_projection", org.id)

    row = comma_row(ws_id)
    assert row.org_name == "Acme Global"
    assert row.name == "Acme Global"
    assert row.org_slug == org.slug
    assert row.org_icon_hash == :crypto.hash(:sha256, @icon) |> Base.encode16(case: :lower)
    # Comma's org-icon endpoint reads the bytes this hash versions.
    assert TeamWorkspaceBridge.get_org_icon(org.id) == {:ok, @icon}
    assert row.org_model_policy["allowed_models"] == [%{"kind" => "claude"}]
    assert row.org_projection_version == 2

    {:ok, _} = Memberships.put_org_member(org.id, ctx.member.id, "admin")
    assert {:ok, 1} = Reconciler.settle_aggregate("team_workspace_projection", org.id)
    assert %{org_role: "admin", org_role_version: 3, org_projection_version: 2} = comma_row(ws_id)

    # A field outside the projection changes nothing.
    {:ok, _} = Orgs.update_org(org, %{"default_locale" => "zh_Hans"})
    assert Repo.get!(Organization, org.id).team_projection_version == 3
    assert pending_projection_rows(org.id) == []
  end

  test "update_org_general settles the org icon projection before returning", ctx do
    ws_id = accept!(ctx, ctx.org)
    assert comma_row(ws_id).org_icon_hash == nil

    {:ok, _} = Memberships.put_org_member(ctx.org.id, ctx.member.id, "owner")

    assert {:ok, dto} =
             BridgeForTeams.TeamWorkspaceAdminGeneral.update_org_general(
               %{
                 comma_user_id: ctx.comma_user_id,
                 kind: "registered",
                 email: ctx.email,
                 email_verified: true,
                 status: "active",
                 source: "comma_client",
                 name: "Alice"
               },
               %{workspace_id: ws_id},
               %{"icon" => @icon}
             )

    expected_hash = :crypto.hash(:sha256, @icon) |> Base.encode16(case: :lower)
    assert dto["icon_hash"] == expected_hash
    # Immediately visible in Comma's workspace row without waiting for a periodic reconciler tick.
    assert comma_row(ws_id).org_icon_hash == expected_hash
    assert pending_projection_rows(ctx.org.id) == []
  end

  test "a Comma outage keeps the projection pending until Comma applies it", ctx do
    ws_id = accept!(ctx, ctx.org)

    old_target = SystemsRuntime.get_env(:bridge_for_teams_core, :comma_team_workspace_target_mod)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :comma_team_workspace_target_mod,
      :"Elixir.NoComma"
    )

    on_exit(fn ->
      if is_nil(old_target),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :comma_team_workspace_target_mod),
        else:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            :comma_team_workspace_target_mod,
            old_target
          )
    end)

    {:ok, org} = Orgs.update_org(ctx.org, %{"name" => "Renamed While Down"})
    assert {:ok, 0} = Reconciler.settle_aggregate("team_workspace_projection", org.id)
    assert [%{attempts: 1}] = pending_projection_rows(org.id)
    assert comma_row(ws_id).org_name == "Acme"

    SystemsRuntime.delete_env(:bridge_for_teams_core, :comma_team_workspace_target_mod)
    assert {:ok, 1} = Reconciler.settle_aggregate("team_workspace_projection", org.id)
    assert pending_projection_rows(org.id) == []
    assert %{org_name: "Renamed While Down", org_projection_version: 1} = comma_row(ws_id)
  end

  test "backfill re-sends the projection of workspaces provisioned before it", ctx do
    ws_id = accept!(ctx, ctx.org)

    # A workspace from before the projection release: no projected values.
    apply(@comma_repo, :update_all, [
      from(w in @comma_workspace, where: w.id == ^ws_id),
      [set: [org_slug: nil, org_role: nil, org_projection_version: 0, org_role_version: 0]]
    ])

    assert %{orgs: 1, member_rows: 1} = TeamWorkspaceProjection.enqueue_backfill()
    assert {:ok, 2} = Reconciler.settle_aggregate("team_workspace_projection", ctx.org.id)

    expected = %{
      org_slug: ctx.org.slug,
      org_role: "member",
      org_projection_version: 1,
      org_role_version: 1
    }

    assert Map.take(comma_row(ws_id), Map.keys(expected)) == expected

    # A repeat run sends the same values at a newer version.
    assert %{orgs: 1, member_rows: 1} = TeamWorkspaceProjection.enqueue_backfill()
    assert {:ok, 2} = Reconciler.settle_aggregate("team_workspace_projection", ctx.org.id)

    assert Map.take(comma_row(ws_id), Map.keys(expected)) ==
             %{expected | org_projection_version: 2, org_role_version: 2}
  end
end
