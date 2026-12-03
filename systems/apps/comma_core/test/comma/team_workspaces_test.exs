defmodule Comma.TeamWorkspacesTest do
  use Comma.DataCase, async: false

  alias Comma.AccountDeletion

  alias Comma.Data.{
    TaskCollaborator,
    TaskRequestGrant,
    TeamBindingWatermark,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.{MiniApps, Ports.CftBridge, Repo, Synchronicity, TaskRequests, TeamWorkspaces}

  alias Comma.{
    TelegramLinks,
    LineLinks,
    IMessageLinks,
    WeChatLinks,
    WorkspaceBootstrap,
    Workspaces
  }

  alias SalixStore.Ids

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, {:shared, self()})

    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)

    on_exit(fn ->
      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    end)

    :ok
  end

  defp unique(prefix), do: "#{prefix}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

  defp activate_workspace!(ws_id) do
    from(w in Workspace, where: w.id == ^ws_id)
    |> Repo.update_all(set: [status: "active"])

    {:ok, ws} = Workspaces.get(ws_id)
    ws
  end

  defp create_user!(prefix) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{unique(prefix)}@comma.test"})
    user
  end

  test "CftBridge fails closed without raising when unconfigured" do
    SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    assert {:error, :bft_subsystem_unavailable} = CftBridge.list_pending_invitations("usr_1")

    assert {:error, :bft_subsystem_unavailable} =
             CftBridge.claim_pending_bindings("usr_1", "a@b.c")

    assert {:error, :bft_subsystem_unavailable} = CftBridge.list_active_org_bindings("org_1")
  end

  test "provision_for_member, list_for_user ordering (standard always first), and bootstrap isolation" do
    user = create_user!("team_order")
    org_b = unique("org_b")
    org_b_tenant = Ids.new_tenant_id()
    org_a = unique("org_a")
    org_a_tenant = Ids.new_tenant_id()

    # Provision Team B BEFORE personal standard workspace to verify bootstrap & ordering
    assert {:ok, team_b} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_b,
               org_name: "Zeta Corp",
               org_salix_tenant_id: org_b_tenant,
               bft_user_id: "bft_#{user["id"]}",
               comma_user_id: user["id"],
               binding_id: "bnd_b",
               binding_version: 1
             })

    assert team_b["kind"] == "team"
    assert team_b["org_id"] == org_b
    assert team_b["org_name"] == "Zeta Corp"
    assert team_b["cft_connected"] == true
    assert String.starts_with?(team_b["billing_account_id"], "ba_team_ws_")

    # Verify BillingCore member cap was created
    assert {:ok, summary} =
             BillingCore.TeamWorkspacePools.get_member_summary(
               team_b["billing_account_id"],
               SystemsClock.utc_now()
             )

    assert summary.org_id == org_b
    assert summary.status == "active"

    # Bootstrap must ignore team workspaces and create the personal standard workspace
    assert {:ok, boot} = WorkspaceBootstrap.ensure_default(user["id"])
    std_id = boot["workspace"]["id"]
    assert boot["workspace"]["kind"] == "standard"

    # Provision Team A with alphabetically earlier org_name
    assert {:ok, team_a} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_a,
               org_name: "Alpha Inc",
               org_salix_tenant_id: org_a_tenant,
               bft_user_id: "bft_#{user["id"]}",
               comma_user_id: user["id"],
               binding_id: "bnd_a",
               binding_version: 1
             })

    activate_workspace!(team_b["id"])
    activate_workspace!(std_id)
    activate_workspace!(team_a["id"])

    assert {:ok, list} = Workspaces.list_for_user(user["id"])
    assert Enum.map(list, & &1["id"]) == [std_id, team_a["id"], team_b["id"]]
    assert Enum.map(list, & &1["kind"]) == ["standard", "team", "team"]

    pub_b = Workspaces.public(team_b)
    assert pub_b["kind"] == "team"
    assert pub_b["org_id"] == org_b
    assert pub_b["org_name"] == "Zeta Corp"
    assert pub_b["cft_connected"] == true
    refute Map.has_key?(pub_b, "bft_user_id")
  end

  test "pre-provision suspension watermark prevents stale replay resurrection" do
    user = create_user!("watermark")
    org_id = unique("org_wm")
    org_tenant_id = Ids.new_tenant_id()
    bft_uid = unique("bft_wm")

    # Suspension at version 2 arrives BEFORE any provision
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               comma_user_id: user["id"],
               binding_id: "bnd_wm",
               binding_version: 2
             })

    assert %TeamBindingWatermark{last_version: 2, last_op: "suspend"} =
             Repo.get_by!(TeamBindingWatermark, org_id: org_id, bft_user_id: bft_uid)

    # Stale provision at version 1 or 2 must be rejected
    assert {:error, :stale_binding_version} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "Acme",
               org_salix_tenant_id: org_tenant_id,
               bft_user_id: bft_uid,
               comma_user_id: user["id"],
               binding_id: "bnd_wm",
               binding_version: 1
             })

    assert {:error, :stale_binding_version} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "Acme",
               org_salix_tenant_id: org_tenant_id,
               bft_user_id: bft_uid,
               comma_user_id: user["id"],
               binding_id: "bnd_wm",
               binding_version: 2
             })

    # Newer version 3 succeeds
    assert {:ok, ws} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "Acme",
               org_salix_tenant_id: org_tenant_id,
               bft_user_id: bft_uid,
               comma_user_id: user["id"],
               binding_id: "bnd_wm",
               binding_version: 3
             })

    assert ws["kind"] == "team"
  end

  test "suspend_for_member revokes ONLY member's org grants (leaves B<->C untouched), removes org collaborations, and suspends billing cap" do
    alice = create_user!("alice")
    bob = create_user!("bob")
    carol = create_user!("carol")
    org_id = unique("org_susp")
    org_tenant_id = Ids.new_tenant_id()

    {:ok, ws_a} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: "bft_alice",
        comma_user_id: alice["id"],
        binding_id: "bnd_a",
        binding_version: 1
      })

    {:ok, ws_b} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: "bft_bob",
        comma_user_id: bob["id"],
        binding_id: "bnd_b",
        binding_version: 1
      })

    {:ok, ws_c} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: "bft_carol",
        comma_user_id: carol["id"],
        binding_id: "bnd_c",
        binding_version: 1
      })

    activate_workspace!(ws_a["id"])
    activate_workspace!(ws_b["id"])
    activate_workspace!(ws_c["id"])

    ws_a_rec = Repo.get!(Workspace, ws_a["id"])
    ws_b_rec = Repo.get!(Workspace, ws_b["id"])
    ws_c_rec = Repo.get!(Workspace, ws_c["id"])

    {:ok, g_ab} = TaskRequests.ensure_org_colleague_grant(ws_a_rec, bob["id"])
    {:ok, g_ba} = TaskRequests.ensure_org_colleague_grant(ws_b_rec, alice["id"])
    {:ok, g_bc} = TaskRequests.ensure_org_colleague_grant(ws_b_rec, carol["id"])
    {:ok, g_cb} = TaskRequests.ensure_org_colleague_grant(ws_c_rec, bob["id"])

    # Alice is an active collaborator in Bob's team workspace
    now = SystemsClock.timestamp(:utc_datetime_usec)

    collab_id = "tcb_" <> unique("c")

    Repo.insert!(%TaskCollaborator{
      id: collab_id,
      workspace_id: ws_b["id"],
      group_id: ws_b["default_group_id"],
      conversation_id: "cnv_" <> unique("t"),
      title: "Team sync",
      host_user_id: bob["id"],
      user_id: alice["id"],
      status: "active",
      inserted_at: now,
      updated_at: now
    })

    # Suspend Alice at version 2
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: "bft_alice",
               comma_user_id: alice["id"],
               workspace_id: ws_a["id"],
               binding_id: "bnd_a",
               binding_version: 2
             })

    assert Repo.get!(Workspace, ws_a["id"]).status == "suspended"

    assert Repo.get_by!(WorkspaceMembership, workspace_id: ws_a["id"], user_id: alice["id"]).status ==
             "removed"

    # Alice's grants (outgoing & incoming) are revoked
    assert Repo.get!(TaskRequestGrant, g_ab["id"]).status == "revoked"
    assert Repo.get!(TaskRequestGrant, g_ba["id"]).status == "revoked"

    # Bob <-> Carol grants are completely untouched!
    assert Repo.get!(TaskRequestGrant, g_bc["id"]).status == "active"
    assert Repo.get!(TaskRequestGrant, g_cb["id"]).status == "active"

    # Alice's collaborator seat in Bob's workspace is removed
    assert Repo.get!(TaskCollaborator, collab_id).status == "removed"

    # Oban TeamWorkspaceSuspension job was enqueued
    assert Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.worker == "Comma.Workers.TeamWorkspaceSuspension" and
                   fragment("?->>'workspace_id'", j.args) == ^ws_a["id"]
             )
           )

    # BillingCore member cap is suspended
    assert {:ok, cap_summary} =
             BillingCore.TeamWorkspacePools.get_member_summary(
               ws_a["billing_account_id"],
               SystemsClock.utc_now()
             )

    assert cap_summary.status == "suspended"
  end

  test "AccountDeletion preserves team workspace and company-domain records while deleting personal workspace" do
    user = create_user!("acct_del")
    colleague = create_user!("acct_colleague")
    org_id = unique("org_del")
    org_tenant_id = Ids.new_tenant_id()

    {:ok, boot} = WorkspaceBootstrap.ensure_default(user["id"])
    personal_ws_id = boot["workspace"]["id"]
    activate_workspace!(personal_ws_id)

    {:ok, team_ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Safe Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: "bft_del",
        comma_user_id: user["id"],
        binding_id: "bnd_del",
        binding_version: 1
      })

    activate_workspace!(team_ws["id"])

    team_ws_rec = Repo.get!(Workspace, team_ws["id"])
    {:ok, org_grant} = TaskRequests.ensure_org_colleague_grant(team_ws_rec, colleague["id"])

    # Schedule deletion in the past and run delete_due
    past = DateTime.add(SystemsClock.timestamp(:utc_datetime_usec), -60, :second)

    from(u in Comma.Accounts.User, where: u.id == ^user["id"])
    |> Repo.update_all(set: [deletion_scheduled_at: past])

    AccountDeletion.delete_due(SystemsClock.timestamp(:utc_datetime_usec))

    # Personal workspace deleted; Team workspace preserved as suspended!
    assert Repo.get!(Workspace, personal_ws_id).status == "deleted"
    assert Repo.get!(Workspace, team_ws["id"]).status == "suspended"

    # Company-domain grant preserved (revoked, not hard-deleted)
    assert Repo.get!(TaskRequestGrant, org_grant["id"]).status == "revoked"

    # NotifyBftAccountDeleted and TeamWorkspaceSuspension enqueued
    assert Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.worker == "Comma.Workers.NotifyBftAccountDeleted" and
                   fragment("?->>'workspace_id'", j.args) == ^team_ws["id"]
             )
           )

    # Re-registering with the same email creates a brand new user who does NOT inherit the old team workspace
    {:ok, new_user} = Comma.Accounts.create_user(%{"email" => user["email"]})
    assert new_user["id"] != user["id"]
    assert {:ok, []} = Workspaces.list_for_user(new_user["id"])
  end

  test "team workspace enforces domain isolation for TaskRequests, MiniApps, IM channels, and Synchronicity" do
    alice = create_user!("iso_alice")
    bob = create_user!("iso_bob")
    org_id = unique("org_iso")
    org_tenant_id = Ids.new_tenant_id()

    {:ok, boot_a} = WorkspaceBootstrap.ensure_default(alice["id"])
    personal_a = activate_workspace!(boot_a["workspace"]["id"])

    {:ok, team_a} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Iso Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: "bft_iso_a",
        comma_user_id: alice["id"],
        binding_id: "bnd_iso_a",
        binding_version: 1
      })

    {:ok, team_b} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Iso Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: "bft_iso_b",
        comma_user_id: bob["id"],
        binding_id: "bnd_iso_b",
        binding_version: 1
      })

    activate_workspace!(team_a["id"])
    activate_workspace!(team_b["id"])

    # Public invite creation forbidden on team workspace
    assert {:error, :forbidden} = TaskRequests.create_invite(alice, %{}, team_a["id"], %{})

    # Colleague grant is org-scoped; personal list_targets must NOT see it, team list_targets DOES
    {:ok, org_grant} =
      TaskRequests.ensure_org_colleague_grant(Repo.get!(Workspace, team_b["id"]), alice["id"])

    assert {:ok, []} = TaskRequests.list_targets(alice, %{})
    assert {:ok, [target]} = TaskRequests.list_targets(alice, %{}, workspace_id: team_a["id"])
    assert target["grant_id"] == org_grant["id"]

    # Cross-domain send from personal workspace using org grant is refused
    assert {:error, :not_found} =
             TaskRequests.send_request(
               alice,
               %{},
               org_grant["id"],
               %{
                 "content" => "hi",
                 "client_request_id" => unique("req"),
                 "sender_workspace_id" => personal_a["id"]
               }
             )

    # All 4 personal IM channels reject team workspace
    assert {:error, :forbidden} = TelegramLinks.get(alice, %{}, team_a["id"])
    assert {:error, :forbidden} = LineLinks.get(alice, %{}, team_a["id"])
    assert {:error, :forbidden} = IMessageLinks.get(alice, %{}, team_a["id"])

    assert {:error, :forbidden} =
             WeChatLinks.with_lock(alice, %{}, team_a["id"], fn _, _ -> :ok end)

    # MiniApps forbids visibility: "link" on team workspace
    team_a_rec = Repo.get!(Workspace, team_a["id"])

    assert {:error, :forbidden} =
             MiniApps.insert_app(team_a_rec, alice["id"], %{visibility: "link"})

    # Synchronicity skips enqueue for team workspace
    assert {:ok, :skipped} = Synchronicity.enqueue(team_a["id"])
  end

  test "rebinding (org_id, bft_user_id) to a new comma_user_id auto-suspends old workspace and late explicit suspend still enforces it" do
    old_user = create_user!("rebind_old")
    new_user = create_user!("rebind_new")
    org_id = unique("org_rebind")
    org_tenant_id = Ids.new_tenant_id()
    bft_uid = unique("bft_rebind")

    {:ok, old_ws} =
      TeamWorkspaces.provision_member_workspace(%{
        org_id: org_id,
        org_name: "Rebind Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: old_user["id"],
        binding_id: "bnd_rebind_1",
        binding_version: 1
      })

    activate_workspace!(old_ws["id"])

    # Rebind same (org_id, bft_user_id) to new_user at version 2 WITHOUT prior suspend
    {:ok, new_ws} =
      TeamWorkspaces.provision_member_workspace(%{
        org_id: org_id,
        org_name: "Rebind Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: new_user["id"],
        binding_id: "bnd_rebind_2",
        binding_version: 2
      })

    activate_workspace!(new_ws["id"])

    # Old workspace must be automatically suspended and membership removed!
    assert Repo.get!(Workspace, old_ws["id"]).status == "suspended"

    assert Repo.get_by!(WorkspaceMembership, workspace_id: old_ws["id"], user_id: old_user["id"]).status ==
             "removed"

    # New workspace remains active and watermark is at v2
    assert Repo.get!(Workspace, new_ws["id"]).status == "active"

    assert %TeamBindingWatermark{last_version: 2, target_workspace_id: target_ws_id} =
             Repo.get_by!(TeamBindingWatermark, org_id: org_id, bft_user_id: bft_uid)

    assert target_ws_id == new_ws["id"]

    # Even if an old workspace somehow stayed active, a late suspend naming that explicit old workspace_id still suspends it without touching v2 or regressing watermark
    from(w in Workspace, where: w.id == ^old_ws["id"]) |> Repo.update_all(set: [status: "active"])

    assert :ok =
             TeamWorkspaces.suspend_member_workspace(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               comma_user_id: old_user["id"],
               workspace_id: old_ws["id"],
               binding_id: "bnd_rebind_1",
               binding_version: 1
             })

    assert Repo.get!(Workspace, old_ws["id"]).status == "suspended"
    assert Repo.get!(Workspace, new_ws["id"]).status == "active"

    assert Repo.get_by!(TeamBindingWatermark, org_id: org_id, bft_user_id: bft_uid).last_version ==
             2

    # Ownership guard: explicit suspend with mismatched bft_user_id must NOT suspend another colleague's workspace
    assert {:error, :stale_binding_version} =
             TeamWorkspaces.suspend_member_workspace(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               workspace_id: new_ws["id"],
               binding_id: "bnd_rebind_1",
               binding_version: 1
             })

    assert Repo.get!(Workspace, new_ws["id"]).status == "active"
  end

  test "concurrent first-write suspend(v3) vs provision(v2) converges to v3 suspend without resurrecting workspace" do
    user = create_user!("concurrent_wm")
    org_id = unique("org_conc")
    org_tenant_id = Ids.new_tenant_id()
    bft_uid = unique("bft_conc")

    t_suspend =
      Task.async(fn ->
        TeamWorkspaces.suspend_member_workspace(%{
          org_id: org_id,
          bft_user_id: bft_uid,
          comma_user_id: user["id"],
          binding_id: "bnd_conc_3",
          binding_version: 3
        })
      end)

    t_provision =
      Task.async(fn ->
        TeamWorkspaces.provision_member_workspace(%{
          org_id: org_id,
          org_name: "Conc Corp",
          org_salix_tenant_id: org_tenant_id,
          bft_user_id: bft_uid,
          comma_user_id: user["id"],
          binding_id: "bnd_conc_2",
          binding_version: 2
        })
      end)

    res_suspend = Task.await(t_suspend, :infinity)
    res_provision = Task.await(t_provision, :infinity)

    assert res_suspend == :ok

    assert match?({:error, :stale_binding_version}, res_provision) or
             match?({:ok, _}, res_provision)

    wm = Repo.get_by!(TeamBindingWatermark, org_id: org_id, bft_user_id: bft_uid)
    assert wm.last_version == 3
    assert wm.last_op == "suspend"

    active_ws =
      Repo.all(
        from(w in Workspace,
          where:
            w.kind == "team" and w.org_id == ^org_id and w.bft_user_id == ^bft_uid and
              w.status == "active"
        )
      )

    assert active_ws == []
  end

  test "same Comma user bound to different bft_user_id in same org gets independent workspace without mutating old seat" do
    user = create_user!("multi_bft")
    org_id = unique("org_multi_bft")
    org_tenant_id = Ids.new_tenant_id()

    {:ok, ws1} =
      TeamWorkspaces.provision_member_workspace(%{
        org_id: org_id,
        org_name: "Multi BFT Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: "bft_first",
        comma_user_id: user["id"],
        binding_id: "bnd_mb_1",
        binding_version: 1
      })

    assert :ok =
             TeamWorkspaces.suspend_member_workspace(%{
               org_id: org_id,
               bft_user_id: "bft_first",
               workspace_id: ws1["id"],
               binding_id: "bnd_mb_1",
               binding_version: 2
             })

    {:ok, ws2} =
      TeamWorkspaces.provision_member_workspace(%{
        org_id: org_id,
        org_name: "Multi BFT Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: "bft_second",
        comma_user_id: user["id"],
        binding_id: "bnd_mb_2",
        binding_version: 1
      })

    assert ws2["id"] != ws1["id"]
    assert Repo.get!(Workspace, ws1["id"]).bft_user_id == "bft_first"
    assert Repo.get!(Workspace, ws2["id"]).bft_user_id == "bft_second"
  end

  test "NotifyBftAccountDeleted fails closed when CftBridge is unconfigured and suspends Billing cap on confirmation" do
    user = create_user!("del_cap")
    org_id = unique("org_del_cap")
    org_tenant_id = Ids.new_tenant_id()
    bft_uid = unique("bft_del_cap")

    {:ok, ws} =
      TeamWorkspaces.provision_member_workspace(%{
        org_id: org_id,
        org_name: "Del Cap Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: user["id"],
        binding_id: "bnd_dc_1",
        binding_version: 1
      })

    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)

    on_exit(fn ->
      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    end)

    job = %Oban.Job{
      args: %{
        "org_id" => org_id,
        "bft_user_id" => bft_uid,
        "comma_user_id" => user["id"],
        "workspace_id" => ws["id"],
        "binding_id" => "bnd_dc_1",
        "binding_version" => 1
      }
    }

    # Unconfigured bridge MUST NOT return :ok
    SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)

    assert {:error, :bft_subsystem_unavailable} =
             Comma.Workers.NotifyBftAccountDeleted.perform(job)

    # Configured bridge returning advanced version suspends Billing cap
    defmodule FakeDeleteBridge do
      def notify_member_account_deleted(%{binding_version: v}),
        do: {:ok, %{binding_version: v + 1}}
    end

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeDeleteBridge)
    assert :ok = Comma.Workers.NotifyBftAccountDeleted.perform(job)

    member_ba_id = BillingCore.TeamWorkspacePools.member_billing_account_id(ws["id"])

    assert {:ok, %{status: "suspended"}} =
             BillingCore.TeamWorkspacePools.get_member_summary(member_ba_id)
  end

  test "a deleted account's personal links to organizations are erased through CFT, retried while it is away" do
    user = create_user!("del_personal_link")
    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)

    on_exit(fn ->
      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    end)

    defmodule FakeEraseBridge do
      def erase_personal_links(comma_user_id) do
        SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:erased, comma_user_id})
        {:ok, %{cleared: 2}}
      end
    end

    # A CFT without the function (an older peer) is unavailable: try later.
    defmodule OldBridge do
    end

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeEraseBridge)

    past = DateTime.add(SystemsClock.timestamp(:utc_datetime_usec), -60, :second)

    from(u in Comma.Accounts.User, where: u.id == ^user["id"])
    |> Repo.update_all(set: [deletion_scheduled_at: past])

    AccountDeletion.delete_due(SystemsClock.timestamp(:utc_datetime_usec))

    assert [%Oban.Job{} = job] =
             Repo.all(
               from(j in Oban.Job,
                 where:
                   j.worker == "Comma.Workers.EraseCftPersonalLinks" and
                     fragment("?->>'comma_user_id'", j.args) == ^user["id"]
               )
             )

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, OldBridge)
    assert {:snooze, 30} = Comma.Workers.EraseCftPersonalLinks.perform(job)

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeEraseBridge)
    assert :ok = Comma.Workers.EraseCftPersonalLinks.perform(job)
    assert_received {:erased, erased}
    assert erased == user["id"]
  end

  test "team workspace forbids external email collaborations, org grant auto_accept, and cross-domain withdraw" do
    alice = create_user!("iso_a")
    bob = create_user!("iso_b")
    org_id = unique("org_iso")
    org_tenant_id = Ids.new_tenant_id()

    {:ok, team_a} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Iso Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: "bft_iso_a",
        comma_user_id: alice["id"],
        binding_id: "bnd_iso_a",
        binding_version: 1
      })

    {:ok, team_b} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Iso Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: "bft_iso_b",
        comma_user_id: bob["id"],
        binding_id: "bnd_iso_b",
        binding_version: 1
      })

    activate_workspace!(team_a["id"])
    activate_workspace!(team_b["id"])

    # External email guest collaboration forbidden on team workspace
    assert {:error, :forbidden} =
             Comma.Collaborations.start(alice, %{}, team_a["id"], %{
               "emails" => ["outsider@example.com"],
               "content" => "secret",
               "client_request_id" => unique("collab")
             })

    # Org colleague grant cannot be upgraded from review to auto_accept
    {:ok, grant} =
      TaskRequests.ensure_org_colleague_grant(Repo.get!(Workspace, team_b["id"]), alice["id"])

    assert {:error, :forbidden} =
             TaskRequests.update_grant(bob, %{}, team_b["id"], grant["id"], %{
               "mode" => "auto_accept"
             })

    # Withdraw enforces domain isolation
    {:ok, sent} =
      TaskRequests.send_request(
        alice,
        %{},
        grant["id"],
        %{"content" => "check build", "client_request_id" => unique("req")},
        org_id: org_id
      )

    # Personal domain (no workspace_id/org_id) cannot withdraw org request
    assert {:error, :not_found} = TaskRequests.withdraw(alice, %{}, sent["id"])
    # Team domain succeeds
    assert {:ok, %{"status" => "withdrawn"}} =
             TaskRequests.withdraw(alice, %{}, sent["id"], workspace_id: team_a["id"])
  end

  test "MiniApps forbids put_link, reset_link, and resolve_link on real %Workspace{kind: team} struct" do
    alice = create_user!("mini_link")
    org_id = unique("org_mini")
    org_tenant_id = Ids.new_tenant_id()

    {:ok, team_ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Mini Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: "bft_mini_a",
        comma_user_id: alice["id"],
        binding_id: "bnd_mini_a",
        binding_version: 1
      })

    activate_workspace!(team_ws["id"])
    team_rec = Repo.get!(Workspace, team_ws["id"])

    {:ok, app} =
      MiniApps.insert_app(team_rec, alice["id"], %{
        slug: Base.encode16(SystemsRuntime.Proc.random_bytes(4), case: :lower),
        name: "Internal Tool",
        description: "Team internal app",
        repo_owner: "acme",
        repo_name: "internal-tool",
        visibility: "workspace"
      })

    assert {:error, :forbidden} = MiniApps.put_link(alice, %{}, team_ws["id"], app.id)
    assert {:error, :forbidden} = MiniApps.reset_link(alice, %{}, team_ws["id"], app.id)

    # Even if a link row already exists in DB for a team workspace app, resolve_link refuses it
    app |> Ecto.Changeset.change(visibility: "link") |> Repo.update!()
    now = SystemsClock.utc_now()
    token = Base.url_encode64(SystemsRuntime.Proc.random_bytes(24), padding: false)

    Repo.insert!(%Comma.MiniApps.Link{
      id: SystemsRuntime.Proc.uuid(),
      app_id: app.id,
      token: token,
      created_by: alice["id"],
      inserted_at: now,
      updated_at: now
    })

    assert {:error, :not_found} = MiniApps.resolve_link(token)
  end

  test "same-version suspend replay rejects mismatched workspace_id and NotifyBftAccountDeleted writes pre-revocation watermark even without cap" do
    user = create_user!("r3_wm")
    org_id = unique("org_r3_wm")
    bft_uid = unique("bft_r3_wm")

    assert :ok =
             TeamWorkspaces.suspend_member_workspace(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               workspace_id: "wsp_target_1",
               binding_id: "bnd_r3_1",
               binding_version: 1
             })

    # Same version + same binding_id but different workspace_id must NOT silently replay :ok
    assert {:error, :stale_binding_version} =
             TeamWorkspaces.suspend_member_workspace(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               workspace_id: "wsp_other_2",
               binding_id: "bnd_r3_1",
               binding_version: 1
             })

    # NotifyBftAccountDeleted writes T1 pre-revocation watermark even when no cap row exists yet
    defmodule FakeR3DeleteBridge do
      def notify_member_account_deleted(%{binding_version: v}),
        do: {:ok, %{binding_version: v + 1}}
    end

    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)

    on_exit(fn ->
      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    end)

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeR3DeleteBridge)
    org_pre = unique("org_pre_wm")
    bft_pre = unique("bft_pre_wm")

    job = %Oban.Job{
      args: %{
        "org_id" => org_pre,
        "bft_user_id" => bft_pre,
        "comma_user_id" => user["id"],
        "workspace_id" => "wsp_never_had_cap",
        "binding_id" => "bnd_pre_1",
        "binding_version" => 1
      }
    }

    assert :ok = Comma.Workers.NotifyBftAccountDeleted.perform(job)

    # Stale v1 provision into BillingCore must now be fenced by the v2 pre-revocation watermark!
    assert {:error, :stale_binding_version} =
             BillingCore.TeamWorkspacePools.upsert_member_cap(%{
               member_billing_account_id:
                 BillingCore.TeamWorkspacePools.member_billing_account_id("wsp_never_had_cap"),
               pool_billing_account_id:
                 BillingCore.TeamWorkspacePools.pool_billing_account_id(org_pre),
               org_id: org_pre,
               bft_user_id: bft_pre,
               comma_user_id: user["id"],
               workspace_id: "wsp_never_had_cap",
               binding_id: "bnd_pre_1",
               binding_version: 1
             })
  end

  test "Comma.TaskSupervisor runs by default, exact suspend target check rejects nil wildcard, and unconverged reactivation re-provisions" do
    # 1. Comma.TaskSupervisor is started by CommaCore.Application
    assert is_pid(SystemsRuntime.Proc.whereis(Comma.TaskSupervisor))

    # 2. Same-version suspend replay rejects nil target_workspace_id when watermark named a workspace
    user = create_user!("r4_reactivate")
    org_id = unique("org_r4")
    org_tenant_id = Ids.new_tenant_id()
    bft_uid = unique("bft_r4")

    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R4 Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: user["id"],
        binding_id: "bnd_r4_1",
        binding_version: 1
      })

    # Still in "provisioning" (never completed convergence) -> suspend at v2
    assert Repo.get!(Workspace, ws["id"]).status == "provisioning"

    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               workspace_id: ws["id"],
               binding_id: "bnd_r4_1",
               binding_version: 2
             })

    # Same-version replay with nil workspace_id MUST NOT match non-nil watermark target
    assert {:error, :stale_binding_version} =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               binding_id: "bnd_r4_1",
               binding_version: 2
             })

    # Reactivating an unconverged suspended workspace at v3 must return to "provisioning"
    # and enqueue a new WorkspaceConvergence operation (generation 2), NOT skip to "active"
    {:ok, reactivated} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R4 Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: user["id"],
        binding_id: "bnd_r4_3",
        binding_version: 3
      })

    assert Repo.get!(Workspace, reactivated["id"]).status == "provisioning"

    assert Repo.exists?(
             from(op in Comma.Data.ExternalOperation,
               where:
                 op.operation_type == "workspace_convergence" and
                   op.owner_id == ^reactivated["id"] and op.generation == 2
             )
           )
  end

  test "converged workspace reactivation skips re-provisioning, nil-workspace suspend replays stably for matching comma_user_id, and TeamWorkspaceSuspension broadcasts before reactivation skip" do
    # 1. Workspace with "succeeded" convergence op reactivates directly to "active" without gen-2 op
    user = create_user!("r5_conv")
    org_id = unique("org_r5_conv")
    org_tenant_id = Ids.new_tenant_id()
    bft_uid = unique("bft_r5_conv")

    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R5 Conv Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: user["id"],
        binding_id: "bnd_r5_1",
        binding_version: 1
      })

    conv_op =
      Repo.one!(
        from(op in Comma.Data.ExternalOperation,
          where: op.operation_type == "workspace_convergence" and op.owner_id == ^ws["id"]
        )
      )

    {:ok, _} = Comma.Operations.claim(conv_op.operation_id, conv_op.generation)

    {:ok, _} =
      Comma.Operations.succeed(conv_op.operation_id, conv_op.generation, "salix:#{ws["id"]}")

    activate_workspace!(ws["id"])

    # Suspend with workspace_id: nil + comma_user_id (original payload)
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               comma_user_id: user["id"],
               binding_id: "bnd_r5_1",
               binding_version: 2
             })

    # Same-version replay of the original workspace_id: nil payload with matching comma_user_id replays :ok
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               comma_user_id: user["id"],
               binding_id: "bnd_r5_1",
               binding_version: 2
             })

    # Same-version replay with mismatched comma_user_id or explicit wrong workspace_id returns :stale_binding_version
    assert {:error, :stale_binding_version} =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               comma_user_id: "usr_someone_else",
               binding_id: "bnd_r5_1",
               binding_version: 2
             })

    assert {:error, :stale_binding_version} =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               workspace_id: "wsp_wrong_id",
               comma_user_id: user["id"],
               binding_id: "bnd_r5_1",
               binding_version: 2
             })

    # Reactivating converged workspace goes directly to "active" with NO generation-2 convergence op
    {:ok, reactivated} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R5 Conv Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: user["id"],
        binding_id: "bnd_r5_3",
        binding_version: 3
      })

    assert Repo.get!(Workspace, reactivated["id"]).status == "active"

    refute Repo.exists?(
             from(op in Comma.Data.ExternalOperation,
               where:
                 op.operation_type == "workspace_convergence" and
                   op.owner_id == ^reactivated["id"] and op.generation == 2
             )
           )

    # 2. TeamWorkspaceSuspension broadcasts collaborator revocation even when workspace already reactivated at v3
    :ok = Comma.Collaborations.subscribe(%{"id" => user["id"]})

    assert :ok =
             Comma.Workers.TeamWorkspaceSuspension.perform(%Oban.Job{
               args: %{
                 "workspace_id" => reactivated["id"],
                 "user_id" => user["id"],
                 "binding_id" => "bnd_r5_1",
                 "binding_version" => 2,
                 "guest_collaborator_ids" => ["tcb_old_guest"],
                 "removed_member_user_ids" => [user["id"]]
               }
             })

    assert_received :collaborations_changed

    # 3. VoiceMeteringRetry enqueues and replays with exact source_key, authorized_at, binding_version, owner_snapshot
    defmodule FakeRetryVoiceMetering do
      def charge(attrs) do
        if pid = SystemsRuntime.get_env(:salix_voice, :test_retry_pid) do
          send(pid, {:voice_retry_charged, attrs})
        end

        :ok
      end
    end

    prev_mod = SystemsRuntime.get_env(:salix_voice, :metering_mod)
    prev_pid = SystemsRuntime.get_env(:salix_voice, :test_retry_pid)
    SystemsRuntime.put_env(:salix_voice, :metering_mod, FakeRetryVoiceMetering)
    SystemsRuntime.put_env(:salix_voice, :test_retry_pid, self())

    on_exit(fn ->
      if prev_mod,
        do: SystemsRuntime.put_env(:salix_voice, :metering_mod, prev_mod),
        else: SystemsRuntime.delete_env(:salix_voice, :metering_mod)

      if prev_pid,
        do: SystemsRuntime.put_env(:salix_voice, :test_retry_pid, prev_pid),
        else: SystemsRuntime.delete_env(:salix_voice, :test_retry_pid)
    end)

    auth_at = ~U[2026-11-27 10:00:00.000000Z]

    attrs = %{
      source_key: "voice:ws:vc_retry_1",
      provider: "openai",
      sku: "gpt-live-1",
      group_id: "grp_voice_1",
      tenant_id: "tnt_voice_1",
      carrier: :ws,
      metered_at: ~U[2026-11-27 10:02:00.000000Z],
      authorized_at: auth_at,
      binding_version: 7,
      owner_snapshot: %{"billing_account_id" => "ba_team_ws_wsp_1"},
      components: [%{component: "model_seconds", meter_unit: :second, quantity: 42}]
    }

    assert {:ok, job} = Comma.Workers.VoiceMeteringRetry.enqueue(attrs, "vc_retry_1")
    assert :ok = Comma.Workers.VoiceMeteringRetry.perform(job)

    assert_received {:voice_retry_charged, replayed}
    assert replayed.source_key == "voice:ws:vc_retry_1"
    assert replayed.authorized_at == auth_at
    assert replayed.binding_version == 7
    assert replayed.carrier == :ws
    assert replayed.owner_snapshot == %{"billing_account_id" => "ba_team_ws_wsp_1"}

    assert replayed.components == [
             %{component: "model_seconds", meter_unit: :second, quantity: 42}
           ]

    # VoiceMeteringRetry MUST return {:error, :billing_adapter_not_configured} when metering_mod is nil
    SystemsRuntime.delete_env(:salix_voice, :metering_mod)

    assert {:error, :billing_adapter_not_configured} =
             Comma.Workers.VoiceMeteringRetry.perform(job)
  end

  test "same-version suspend targeting historical workspace returns :stale_binding_version while strictly lower version reclaims, and {:skip, :reactivated} aborts Drive revoke" do
    user_a = create_user!("r6_hist_a")
    user_b = create_user!("r6_hist_b")
    org_id = unique("org_r6_hist")
    org_tenant_id = Ids.new_tenant_id()
    bft_uid = unique("bft_r6_hist")

    # Provision historical seat A at v1, then rebind to seat B at v2 (which suspends A), then suspend B at v3
    {:ok, ws_a} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R6 Hist Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: user_a["id"],
        binding_id: "bnd_r6_same",
        binding_version: 1
      })

    {:ok, ws_b} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R6 Hist Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: user_b["id"],
        binding_id: "bnd_r6_same",
        binding_version: 2
      })

    assert Repo.get!(Workspace, ws_a["id"]).status == "suspended"

    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               workspace_id: ws_b["id"],
               binding_id: "bnd_r6_same",
               binding_version: 3
             })

    # Same-version (v3 == watermark v3) suspend explicitly targeting historical seat A MUST fail :stale_binding_version
    assert {:error, :stale_binding_version} =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               workspace_id: ws_a["id"],
               binding_id: "bnd_r6_same",
               binding_version: 3
             })

    # Strictly lower-version (v2 < watermark v3) late suspend targeting historical seat A reclaims cleanly (:ok)
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               workspace_id: ws_a["id"],
               binding_id: "bnd_r6_same",
               binding_version: 2
             })

    # TeamWorkspaceSuspension receiving {:skip, :reactivated} from SalixClient MUST NOT call Drive revoke_api_key
    defmodule FakeSkipSalixClient do
      def suspend_workspace_scope(_payload), do: {:skip, :reactivated}

      def drive_binding(_payload) do
        send(SystemsRuntime.get_env(:comma_core, :test_r6_pid), :unexpected_drive_binding_called)
        {:ok, %{"source" => "comma", "api_key_id" => "key_should_not_revoke"}}
      end
    end

    defmodule FakeNoRevokeSync do
      def revoke_api_key(_ws_id, _key_id) do
        send(SystemsRuntime.get_env(:comma_core, :test_r6_pid), :unexpected_revoke_api_key_called)
        :ok
      end
    end

    prev_salix = SystemsRuntime.get_env(:comma_core, :salix_client)
    prev_sync = SystemsRuntime.get_env(:comma_core, :synchronicity_client)
    prev_pid = SystemsRuntime.get_env(:comma_core, :test_r6_pid)

    SystemsRuntime.put_env(:comma_core, :salix_client, FakeSkipSalixClient)
    SystemsRuntime.put_env(:comma_core, :synchronicity_client, FakeNoRevokeSync)
    SystemsRuntime.put_env(:comma_core, :test_r6_pid, self())

    on_exit(fn ->
      if prev_salix,
        do: SystemsRuntime.put_env(:comma_core, :salix_client, prev_salix),
        else: SystemsRuntime.delete_env(:comma_core, :salix_client)

      if prev_sync,
        do: SystemsRuntime.put_env(:comma_core, :synchronicity_client, prev_sync),
        else: SystemsRuntime.delete_env(:comma_core, :synchronicity_client)

      if prev_pid,
        do: SystemsRuntime.put_env(:comma_core, :test_r6_pid, prev_pid),
        else: SystemsRuntime.delete_env(:comma_core, :test_r6_pid)
    end)

    assert :ok =
             Comma.Workers.TeamWorkspaceSuspension.perform(%Oban.Job{
               args: %{
                 "workspace_id" => ws_b["id"],
                 "user_id" => user_b["id"],
                 "binding_id" => "bnd_r6_same",
                 "binding_version" => 3
               }
             })

    refute_received :unexpected_drive_binding_called
    refute_received :unexpected_revoke_api_key_called
  end

  test "TeamWorkspaceSuspension revokes the Drive key when the Salix teardown fails, and retries on that error" do
    user = create_user!("drive_indep")

    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: unique("org_drive_indep"),
        org_name: "Drive Corp",
        org_salix_tenant_id: Ids.new_tenant_id(),
        bft_user_id: unique("bft_drive_indep"),
        comma_user_id: user["id"],
        binding_id: "bnd_drive_indep",
        binding_version: 1
      })

    from(w in Workspace, where: w.id == ^ws["id"])
    |> Repo.update_all(set: [status: "suspended", binding_version: 1])

    defmodule FailingTeardownSalixClient do
      def suspend_workspace_scope(_payload), do: {:error, {:sandbox_unavailable, :timeout}}
      def drive_binding(_payload), do: {:ok, %{"source" => "comma", "api_key_id" => "key_drive"}}
    end

    defmodule RecordingRevokeSync do
      def revoke_api_key(ws_id, key_id) do
        send(SystemsRuntime.get_env(:comma_core, :test_drive_pid), {:revoked, ws_id, key_id})
        :ok
      end
    end

    for {key, value} <- [
          salix_client: FailingTeardownSalixClient,
          synchronicity_client: RecordingRevokeSync,
          synchronicity: %{},
          test_drive_pid: self()
        ] do
      previous = SystemsRuntime.get_env(:comma_core, key)
      SystemsRuntime.put_env(:comma_core, key, value)

      on_exit(fn ->
        if previous,
          do: SystemsRuntime.put_env(:comma_core, key, previous),
          else: SystemsRuntime.delete_env(:comma_core, key)
      end)
    end

    assert {:error, {:sandbox_unavailable, :timeout}} =
             Comma.Workers.TeamWorkspaceSuspension.perform(%Oban.Job{
               args: %{
                 "workspace_id" => ws["id"],
                 "user_id" => user["id"],
                 "binding_id" => "bnd_drive_indep",
                 "binding_version" => 1
               }
             })

    ws_id = ws["id"]
    assert_received {:revoked, ^ws_id, "key_drive"}
  end

  test "TeamWorkspaceResumption resumes an active workspace at its current binding version, and a suspended one not" do
    user = create_user!("resume_scope")

    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: unique("org_resume"),
        org_name: "Resume Corp",
        org_salix_tenant_id: Ids.new_tenant_id(),
        bft_user_id: unique("bft_resume"),
        comma_user_id: user["id"],
        binding_id: "bnd_resume",
        binding_version: 2
      })

    defmodule RecordingResumeSalixClient do
      def resume_workspace_scope(payload) do
        send(
          SystemsRuntime.get_env(:comma_core, :test_resume_pid),
          {:resumed, payload["id"], payload["binding_version"]}
        )

        :ok
      end
    end

    for {key, value} <- [salix_client: RecordingResumeSalixClient, test_resume_pid: self()] do
      previous = SystemsRuntime.get_env(:comma_core, key)
      SystemsRuntime.put_env(:comma_core, key, value)

      on_exit(fn ->
        if previous,
          do: SystemsRuntime.put_env(:comma_core, key, previous),
          else: SystemsRuntime.delete_env(:comma_core, key)
      end)
    end

    job = fn version ->
      Comma.Workers.TeamWorkspaceResumption.perform(%Oban.Job{
        args: %{"workspace_id" => ws["id"], "binding_version" => version}
      })
    end

    ws_id = ws["id"]

    # Suspended again since: nothing is resumed.
    from(w in Workspace, where: w.id == ^ws_id)
    |> Repo.update_all(set: [status: "suspended", binding_version: 2])

    assert :ok = job.(2)
    refute_received {:resumed, _, _}

    # Rebound at a newer version before the job ran: it resumes at that one.
    from(w in Workspace, where: w.id == ^ws_id)
    |> Repo.update_all(set: [status: "active", binding_version: 3])

    assert :ok = job.(2)
    assert_received {:resumed, ^ws_id, 3}
  end

  test "station revocation returns persisted GREATEST watermark, late suspension revokes pre-suspension credentials while same-second reactivation credential stays valid" do
    prior_stations = SystemsRuntime.get_env(:salix_store, :stations)
    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)
    SystemsRuntime.put_env(:salix_store, :stations, kek: SystemsRuntime.Proc.random_bytes(32))

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_store, :stations, prior_stations || [])
    end)

    user = create_user!("r7_stat")
    org_id = unique("org_r7_stat")
    org_tenant_id = Ids.new_tenant_id()
    bft_uid = unique("bft_r7_stat")

    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R7 Station Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: user["id"],
        binding_id: "bnd_r7_1",
        binding_version: 1
      })

    ws_rec = Repo.get!(Workspace, ws["id"])
    t_suspend = SystemsClock.system_time(:second)
    t_newer = t_suspend + 60
    t_older = t_suspend - 300

    # 1. Pre-suspension credential issued at t_suspend
    {:ok, pre_cred} =
      SalixStore.Stations.Credential.issue(
        %{
          "sub" => user["id"],
          "group_id" => ws_rec.salix_group_id,
          "ws" => ws_rec.id,
          "role" => "owner",
          "device" => "dev_pre",
          "sid" => "sid_1"
        },
        t_suspend + 3600,
        t_suspend
      )

    assert pre_cred["issued_at"] == t_suspend

    # 2. Suspend writes revocation at t_suspend, then same-second reactivation at v2 active
    from(w in Workspace, where: w.id == ^ws_rec.id)
    |> Repo.update_all(set: [status: "active", binding_version: 2])

    # Late v1 TeamWorkspaceSuspension runs AFTER v2 reactivation:
    # - MUST still write/publish station revocation at t_suspend (revoking pre-suspension credential)
    # - MUST NOT touch IM/VM/Drive for the v2 active workspace
    defmodule FakeR8NoSalixTeardown do
      def suspend_workspace_scope(_payload) do
        send(SystemsRuntime.get_env(:comma_core, :test_r8_pid), :unexpected_salix_teardown)
        :ok
      end
    end

    prev_salix = SystemsRuntime.get_env(:comma_core, :salix_client)
    prev_pid = SystemsRuntime.get_env(:comma_core, :test_r8_pid)
    SystemsRuntime.put_env(:comma_core, :salix_client, FakeR8NoSalixTeardown)
    SystemsRuntime.put_env(:comma_core, :test_r8_pid, self())

    on_exit(fn ->
      if prev_salix,
        do: SystemsRuntime.put_env(:comma_core, :salix_client, prev_salix),
        else: SystemsRuntime.delete_env(:comma_core, :salix_client)

      if prev_pid,
        do: SystemsRuntime.put_env(:comma_core, :test_r8_pid, prev_pid),
        else: SystemsRuntime.delete_env(:comma_core, :test_r8_pid)
    end)

    assert :ok =
             Comma.Workers.TeamWorkspaceSuspension.perform(%Oban.Job{
               args: %{
                 "workspace_id" => ws_rec.id,
                 "user_id" => user["id"],
                 "binding_id" => "bnd_r7_1",
                 "binding_version" => 1,
                 "suspended_at" => t_suspend
               }
             })

    refute_received :unexpected_salix_teardown

    assert [%{"kind" => "sub", "id" => rev_uid, "at" => ^t_suspend}] =
             SalixStore.Stations.Revocations.list(ws_rec.salix_tenant_id, ws_rec.salix_group_id)

    assert rev_uid == user["id"]
    # Pre-suspension credential is rejected (iat <= suspended_at)
    assert pre_cred["issued_at"] <= t_suspend

    # Post-reactivation credential issued in the SAME second (now == t_suspend) advances iat past revocation!
    {:ok, post_cred} =
      SalixStore.Stations.Credential.issue(
        %{
          "sub" => user["id"],
          "group_id" => ws_rec.salix_group_id,
          "ws" => ws_rec.id,
          "role" => "owner",
          "device" => "dev_post",
          "sid" => "sid_2"
        },
        t_suspend + 3600,
        t_suspend
      )

    assert post_cred["issued_at"] > t_suspend

    # 3. Monotonic watermark: advancing to t_newer succeeds, then a late t_older returns AND persists t_newer (never t_older!)
    assert [{{_, _}, %{"kind" => "sub", "id" => ^rev_uid, "at" => ^t_newer}}] =
             Comma.Stations.Revocations.revoke_group_member(
               ws_rec.salix_tenant_id,
               ws_rec.salix_group_id,
               user["id"],
               revoked_before: t_newer
             )

    assert [{{_, _}, %{"kind" => "sub", "id" => ^rev_uid, "at" => ^t_newer}}] =
             Comma.Stations.Revocations.revoke_group_member(
               ws_rec.salix_tenant_id,
               ws_rec.salix_group_id,
               user["id"],
               revoked_before: t_older
             )

    assert [%{"kind" => "sub", "id" => ^rev_uid, "at" => ^t_newer}] =
             SalixStore.Stations.Revocations.list(ws_rec.salix_tenant_id, ws_rec.salix_group_id)
  end

  test "production SalixStore.Stations.issue_credential and same-second re-suspension advance monotonic logical watermark so re-issued T+1 credential is revoked" do
    prior_stations = SystemsRuntime.get_env(:salix_store, :stations)
    prior_members = SystemsRuntime.get_env(:salix_store, :station_members)
    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)
    SystemsRuntime.put_env(:salix_store, :stations, kek: SystemsRuntime.Proc.random_bytes(32))
    SystemsRuntime.put_env(:salix_store, :station_members, [Comma.Stations.Members])

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_store, :stations, prior_stations || [])
      SystemsRuntime.put_env(:salix_store, :station_members, prior_members || [])
    end)

    user = create_user!("r9_same_sec")
    org_id = unique("org_r9_sec")
    org_tenant_id = Ids.new_tenant_id()
    bft_uid = unique("bft_r9_sec")

    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R9 SameSec Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: user["id"],
        binding_id: "bnd_r9_1",
        binding_version: 1
      })

    activate_workspace!(ws["id"])
    ws_rec = Repo.get!(Workspace, ws["id"])
    now = SystemsClock.system_time(:second)
    session = %{"id" => "ses_r9_1", "expires_at" => now + 3600}

    # 1. Issue credential #1 via production entrypoint SalixStore.Stations.issue_credential/5
    {:ok, cred_1} =
      SalixStore.Stations.issue_credential(
        ws_rec.salix_tenant_id,
        ws_rec.salix_group_id,
        user,
        String.duplicate("a1", 32),
        session
      )

    # 2. First suspension at v2 -> revokes cred_1 (cred_1.iat <= rev_1)
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               workspace_id: ws_rec.id,
               binding_id: "bnd_r9_1",
               binding_version: 2
             })

    [%{"at" => rev_1}] =
      SalixStore.Stations.Revocations.list(ws_rec.salix_tenant_id, ws_rec.salix_group_id)

    assert cred_1["issued_at"] <= rev_1

    # 3. Same-second reactivation at v3 + production credential #2 -> iat advances past rev_1 (rev_1 + 1)
    {:ok, _} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R9 SameSec Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: user["id"],
        binding_id: "bnd_r9_3",
        binding_version: 3
      })

    activate_workspace!(ws_rec.id)

    {:ok, cred_2} =
      SalixStore.Stations.issue_credential(
        ws_rec.salix_tenant_id,
        ws_rec.salix_group_id,
        user,
        String.duplicate("b2", 32),
        session
      )

    assert cred_2["issued_at"] > rev_1

    # 4. Same-second SECOND suspension at v4 -> logical watermark advances monotonically to >= cred_2.iat
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               workspace_id: ws_rec.id,
               binding_id: "bnd_r9_3",
               binding_version: 4
             })

    [%{"at" => rev_2}] =
      SalixStore.Stations.Revocations.list(ws_rec.salix_tenant_id, ws_rec.salix_group_id)

    assert rev_2 >= rev_1 + 1
    assert cred_2["issued_at"] <= rev_2
  end

  test "concurrent issue_credential blocks on outer Comma.Repo lock when inner SalixStore revocation committed before outer Comma.Repo commit and refuses issuance" do
    prior_stations = SystemsRuntime.get_env(:salix_store, :stations)
    prior_members = SystemsRuntime.get_env(:salix_store, :station_members)
    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)
    SystemsRuntime.put_env(:salix_store, :stations, kek: SystemsRuntime.Proc.random_bytes(32))
    SystemsRuntime.put_env(:salix_store, :station_members, [Comma.Stations.Members])

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_store, :stations, prior_stations || [])
      SystemsRuntime.put_env(:salix_store, :station_members, prior_members || [])
    end)

    parent = SystemsRuntime.Proc.self()
    org_id = unique("org_r10_conc")
    org_tenant_id = Ids.new_tenant_id()
    bft_uid = unique("bft_r10_conc")
    device = String.duplicate("c3", 32)
    now = SystemsClock.system_time(:second)
    session = %{"id" => "ses_r10_1", "expires_at" => now + 3600}

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Comma.Repo, fn ->
      {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{unique("r10_conc")}@comma.test"})

      {:ok, ws} =
        TeamWorkspaces.provision_for_member(%{
          org_id: org_id,
          org_name: "R10 Conc Corp",
          org_salix_tenant_id: org_tenant_id,
          bft_user_id: bft_uid,
          comma_user_id: user["id"],
          binding_id: "bnd_r10_1",
          binding_version: 1
        })

      from(w in Workspace, where: w.id == ^ws["id"])
      |> Repo.update_all(set: [status: "active"])

      ws_rec = Repo.get!(Workspace, ws["id"])

      try do
        # TX1: acquires outer Comma.Repo lock, updates workspace/membership to suspended (uncommitted),
        # commits inner SalixStore revocation watermark R, then pauses at barrier BEFORE outer commit.
        tx1 =
          Task.async(fn ->
            Ecto.Adapters.SQL.Sandbox.unboxed_run(Comma.Repo, fn ->
              Comma.Repo.transaction(fn ->
                Comma.Stations.Members.lock_group_cred_lifecycle!(ws_rec.salix_group_id)

                from(w in Workspace, where: w.id == ^ws_rec.id)
                |> Repo.update_all(set: [status: "suspended"])

                from(m in WorkspaceMembership,
                  where: m.workspace_id == ^ws_rec.id and m.user_id == ^user["id"]
                )
                |> Repo.update_all(set: [status: "removed"])

                {rev_at, _revs} =
                  SalixStore.Stations.Revocations.revoke_member_monotonic!(
                    ws_rec.salix_tenant_id,
                    ws_rec.salix_group_id,
                    user["id"],
                    SystemsClock.system_time(:second)
                  )

                send(parent, {:inner_salix_committed, rev_at})

                receive do
                  :commit_outer -> :ok
                end
              end)
            end)
          end)

        rev_at =
          receive do
            {:inner_salix_committed, r} -> r
          end

        # Verify inner SalixStore revocation watermark is ALREADY committed while TX1's outer Comma.Repo TX is still open
        assert SalixStore.Stations.Revocations.max_revoked_at(
                 ws_rec.salix_group_id,
                 "sub",
                 user["id"]
               ) == rev_at

        # TX2: concurrent production issue_credential MUST block on outer Comma.Repo lock until TX1 commits
        tx2 =
          Task.async(fn ->
            Ecto.Adapters.SQL.Sandbox.unboxed_run(Comma.Repo, fn ->
              send(parent, :tx2_started)

              res =
                SalixStore.Stations.issue_credential(
                  ws_rec.salix_tenant_id,
                  ws_rec.salix_group_id,
                  user,
                  device,
                  session
                )

              send(parent, {:tx2_finished, res})
              res
            end)
          end)

        receive do
          :tx2_started -> :ok
        end

        # Wait until TX2 is genuinely queued on the PostgreSQL advisory lock held by TX1
        wait_for_advisory_waiter!(ws_rec.salix_group_id)
        refute_received {:tx2_finished, _}

        # Release TX1 outer Comma.Repo commit -> TX2 unblocks, sees committed suspended state, refuses issuance!
        send(tx1.pid, :commit_outer)
        assert {:ok, :ok} = Task.await(tx1, :infinity)
        assert {:error, :not_found} = Task.await(tx2, :infinity)
      after
        from(r in SalixStore.Stations.Revocations, where: r.group_id == ^ws_rec.salix_group_id)
        |> SalixStore.Repo.delete_all()

        from(m in WorkspaceMembership, where: m.workspace_id == ^ws_rec.id)
        |> Repo.delete_all()

        from(op in Comma.Data.ExternalOperation, where: op.owner_id == ^ws_rec.id)
        |> Repo.delete_all()

        from(w in Workspace, where: w.id == ^ws_rec.id)
        |> Repo.delete_all()

        from(wm in TeamBindingWatermark,
          where: wm.org_id == ^org_id and wm.bft_user_id == ^bft_uid
        )
        |> Repo.delete_all()

        from(u in Comma.Accounts.User, where: u.id == ^user["id"])
        |> Repo.delete_all()
      end
    end)
  end

  defp wait_for_advisory_waiter!(group_id, attempts \\ 200)

  defp wait_for_advisory_waiter!(_group_id, 0),
    do: flunk("timed out waiting for TX2 to block on comma_station_cred_lifecycle advisory lock")

  defp wait_for_advisory_waiter!(group_id, attempts) do
    %{rows: [[count]]} =
      Ecto.Adapters.SQL.query!(
        Comma.Repo,
        """
        SELECT count(*) FROM pg_locks
        WHERE locktype = 'advisory'
          AND granted = false
          AND classid = hashtext('comma_station_cred_lifecycle')
          AND objid = hashtext($1)
        """,
        [group_id]
      )

    if count >= 1 do
      :ok
    else
      wait_for_advisory_waiter!(group_id, attempts - 1)
    end
  end

  test "AccountDeletion.schedule/2 advances monotonic sub watermark past same-second T+1 reactivated credential and stale session map cannot issue_credential" do
    prior_comma_stations = SystemsRuntime.get_env(:comma_core, :stations)
    prior_salix_stations = SystemsRuntime.get_env(:salix_store, :stations)
    prior_members = SystemsRuntime.get_env(:salix_store, :station_members)

    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)

    SystemsRuntime.put_env(:comma_core, :stations,
      origin: "https://api.comma.test",
      relay_urls: ["https://relay.comma.test"],
      gateway_keys: [String.duplicate("ab", 32)]
    )

    SystemsRuntime.put_env(:salix_store, :stations, kek: SystemsRuntime.Proc.random_bytes(32))
    SystemsRuntime.put_env(:salix_store, :station_members, [Comma.Stations.Members])

    on_exit(fn ->
      SystemsRuntime.put_env(:comma_core, :stations, prior_comma_stations || [])
      SystemsRuntime.put_env(:salix_store, :stations, prior_salix_stations || [])
      SystemsRuntime.put_env(:salix_store, :station_members, prior_members || [])
    end)

    user = create_user!("r11_sched")
    {:ok, session} = Comma.Accounts.create_session(user["id"], [])
    org_id = unique("org_r11")
    org_tenant_id = Ids.new_tenant_id()
    bft_uid = unique("bft_r11")
    device = String.duplicate("d4", 32)

    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R11 Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: user["id"],
        binding_id: "bnd_r11_1",
        binding_version: 1
      })

    activate_workspace!(ws["id"])
    ws_rec = Repo.get!(Workspace, ws["id"])

    # 1. Suspend at v2 (watermark = T), then reactivate in the SAME second at v3 and issue new credential (iat = T + 1)
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               workspace_id: ws_rec.id,
               binding_id: "bnd_r11_1",
               binding_version: 2
             })

    {:ok, _} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R11 Corp",
        org_salix_tenant_id: org_tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: user["id"],
        binding_id: "bnd_r11_3",
        binding_version: 3
      })

    activate_workspace!(ws_rec.id)

    {:ok, reactivated_cred} =
      Comma.Stations.issue_credential(user, session, ws_rec.id, %{"device" => device})

    # 2. Confirm AccountDeletion.schedule/2 in the SAME second via real production code flow.
    #    The User has a live Team Workspace, so deletion asks CFT whether they are a sole owner.
    defmodule NoSoleOwnerBridge do
      def sole_owner_orgs_for_comma_user(_comma_user_id), do: {:ok, []}
    end

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, NoSoleOwnerBridge)

    {:ok, %{"challenge_id" => challenge_id, "code" => code}} =
      AccountDeletion.request_code(user["id"], %{})

    assert {:ok, _scheduled_at} =
             AccountDeletion.schedule(user["id"], %{
               "challenge_id" => challenge_id,
               "code" => code
             })

    # Persisted sub revocation watermark MUST be >= reactivated_cred["issued_at"] (iat <= at refuses offline!)
    sub_rev_at =
      SalixStore.Stations.Revocations.max_revoked_at(ws_rec.salix_group_id, "sub", user["id"])

    assert is_integer(sub_rev_at)
    assert reactivated_cred["issued_at"] <= sub_rev_at

    # 3. Stale in-flight HTTP session map MUST be rejected by Comma.Stations.issue_credential/4
    #    (while deletion is scheduled, role/3 rejects with :not_found)
    assert {:error, :not_found} =
             Comma.Stations.issue_credential(user, session, ws_rec.id, %{"device" => device})

    # Direct SalixStore.Stations.issue_credential/5 also rejects scheduled-for-deletion user
    assert {:error, :not_found} =
             SalixStore.Stations.issue_credential(
               ws_rec.salix_tenant_id,
               ws_rec.salix_group_id,
               user,
               device,
               session
             )

    # 4. Even if deletion is cancelled so role/3 passes again, the revoked session map
    #    MUST still be rejected inside with_credential_lock with :unauthorized
    assert :ok = AccountDeletion.cancel(user["id"])

    assert {:error, :unauthorized} =
             Comma.Stations.issue_credential(user, session, ws_rec.id, %{"device" => device})
  end
end
