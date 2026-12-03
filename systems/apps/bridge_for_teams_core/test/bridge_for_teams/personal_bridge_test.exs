defmodule BridgeForTeams.PersonalBridgeTest do
  @moduledoc """
  A member's personal Comma link (`BridgeForTeams.PersonalBridge`): made only
  from both signed-in sides with a one-time grant, independent of the Team
  binding (a work and a private account of one person), never another
  member's account, and ended by unlink, removal and account deletion. The
  organization's task handoff switches start off and are audited.
  """
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{
    Accounts,
    ChatIdentity,
    Memberships,
    Observability,
    Orgs,
    PersonalBridge,
    TeamWorkspaceBindings
  }

  alias BridgeForTeams.Schema.{
    OrgMemberCommaBinding,
    OrgMembership,
    Organization,
    Project,
    ProjectMembership,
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

    org = org!("Acme")
    alice = member!(org, "alice")
    bob = member!(org, "bob")
    %{org: org, alice: alice, bob: bob}
  end

  test "a member's work (Team) and private (personal) accounts both count as theirs, a third does not",
       %{org: org, alice: alice, bob: bob} do
    bind_active!(org, alice, "cu_alice_work")

    assert {:ok, link} = link(org, alice, "cu_alice_private")
    assert link.personal_link_version == 2

    binding = ChatIdentity.active_binding(org.id, alice.id)
    assert :ok = ChatIdentity.check_link(org.id, alice.id, binding, "cu_alice_work")
    assert :ok = ChatIdentity.check_link(org.id, alice.id, binding, "cu_alice_private")

    assert {:error, :identity_conflict} =
             ChatIdentity.check_link(org.id, alice.id, binding, "cu_someone_else")

    # Without a binding, the personal link alone is the member's account.
    assert :ok = ChatIdentity.check_link(org.id, alice.id, nil, "cu_alice_private")
    assert {:error, :identity_conflict} = ChatIdentity.check_link(org.id, alice.id, nil, "cu_x")

    # Neither of Alice's accounts can be Bob's, by chat link, personal link or binding.
    assert {:error, :identity_conflict} =
             ChatIdentity.check_link(org.id, bob.id, nil, "cu_alice_private")

    assert {:error, :identity_conflict} =
             ChatIdentity.check_link(org.id, bob.id, nil, "cu_alice_work")

    assert {:error, :comma_account_in_use} = link(org, bob, "cu_alice_work")
    assert {:error, :comma_account_in_use} = link(org, bob, "cu_alice_private")

    assert {:error, :comma_account_in_use} =
             TeamWorkspaceBindings.bind_member(org, bob.id, "bob@comma.test",
               comma_user_id: "cu_alice_private"
             )

    # In another organization the same account is free.
    other = org!("Other")
    carol = member!(other, "carol")
    assert {:ok, _} = link(other, carol, "cu_alice_private")
  end

  test "a grant works once, for its own Comma account and client, and expires",
       %{org: org, alice: alice} do
    verifier = verifier()
    {:ok, %{grant: grant}} = approve(org, alice, "cu_alice", verifier)

    complete = fn comma_user_id, code_verifier ->
      PersonalBridge.complete_personal_link(%{
        comma_user_id: comma_user_id,
        grant: grant,
        code_verifier: code_verifier
      })
    end

    assert {:error, :forbidden} = complete.("cu_mallory", verifier)
    assert {:error, :invalid_verifier} = complete.("cu_alice", verifier())
    assert {:ok, %{personal_link_version: 2}} = complete.("cu_alice", verifier)
    assert {:error, :stale_grant} = complete.("cu_alice", verifier)

    assert {:error, :invalid_grant} =
             PersonalBridge.complete_personal_link(%{
               comma_user_id: "cu_alice",
               grant: grant <> "x",
               code_verifier: verifier
             })

    assert [%{action: "org_member.personal_link.linked"}] =
             Observability.list_audit_logs(org.id, action: "org_member.personal_link.linked")

    :ok = SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)

    later = verifier()
    {:ok, %{request: request}} = start("cu_alice_2", later)
    {:ok, %{grant: late_grant}} = PersonalBridge.approve_personal_link(org, alice, request)
    SystemsClock.advance(601_000)

    assert {:error, :expired_grant} =
             PersonalBridge.complete_personal_link(%{
               comma_user_id: "cu_alice_2",
               grant: late_grant,
               code_verifier: later
             })

    assert {:error, :expired_request} =
             PersonalBridge.approve_personal_link(org, alice, request)

    assert membership(org, alice).personal_comma_user_id == "cu_alice"
  end

  test "unlink, removal and a stopped Team Workspace: old snapshots stop matching",
       %{org: org, alice: alice} do
    bind_active!(org, alice, "cu_alice_work")
    {:ok, linked} = link(org, alice, "cu_alice")
    snapshot = snapshot(org, linked, "cu_alice")

    assert {:ok, %{personal_comma_user_id: "cu_alice"}} =
             PersonalBridge.verify_personal_recipient(snapshot)

    # The Team Workspace stops: the personal link stays.
    assert {:ok, _binding, _sync} = TeamWorkspaceBindings.unbind_member(org, alice.id)
    assert {:ok, _} = PersonalBridge.verify_personal_recipient(snapshot)

    # Unlink from Comma advances the version.
    assert {:ok, unlinked} =
             PersonalBridge.unlink_personal_link(%{comma_user_id: "cu_alice", org_id: org.id})

    assert unlinked.personal_link_version == linked.personal_link_version + 1
    assert membership(org, alice).personal_comma_user_id == nil
    assert {:error, :stale_personal_link} = PersonalBridge.verify_personal_recipient(snapshot)

    assert {:error, :not_found} =
             PersonalBridge.unlink_personal_link(%{comma_user_id: "cu_alice", org_id: org.id})

    # Linked again, then removed and invited back: a new membership, the old one never matches.
    {:ok, relinked} = link(org, alice, "cu_alice")
    old = snapshot(org, relinked, "cu_alice")
    assert :ok = Memberships.remove_org_member(org.id, alice.id)
    assert {:error, :stale_personal_link} = PersonalBridge.verify_personal_recipient(old)

    {:ok, _} = Memberships.put_org_member(org.id, alice.id, "member")
    rejoined = membership(org, alice)
    assert rejoined.id != relinked.membership_id
    assert rejoined.personal_comma_user_id == nil
    assert {:error, :stale_personal_link} = PersonalBridge.verify_personal_recipient(old)

    assert {:error, :stale_personal_link} =
             PersonalBridge.verify_personal_recipient(%{old | membership_id: rejoined.id})
  end

  test "a deleted Comma account loses its personal link in every organization, with no Team Workspace",
       %{org: org, alice: alice} do
    other = org!("Other")
    alice_elsewhere = member!(other, "alice2")
    {:ok, _} = link(org, alice, "cu_alice")
    {:ok, _} = link(other, alice_elsewhere, "cu_alice")
    before = membership(org, alice).personal_link_version

    assert {:ok, %{cleared: 2}} = PersonalBridge.erase_personal_links("cu_alice")
    assert membership(org, alice).personal_comma_user_id == nil
    assert membership(org, alice).personal_link_version == before + 1
    assert membership(other, alice_elsewhere).personal_comma_user_id == nil
    assert {:ok, []} = PersonalBridge.list_personal_links("cu_alice")
    assert {:ok, %{cleared: 0}} = PersonalBridge.erase_personal_links("cu_alice")
  end

  test "a role change cannot write the personal link", %{org: org, alice: alice} do
    {:ok, linked} = link(org, alice, "cu_alice")

    {:ok, _} = Memberships.put_org_member(org.id, alice.id, "admin")

    forged =
      membership(org, alice)
      |> OrgMembership.changeset(%{
        "role" => "member",
        "personal_comma_user_id" => "cu_forged",
        "personal_link_version" => 99,
        "personal_linked_at" => nil
      })
      |> Repo.update!()

    assert forged.role == "member"
    assert forged.personal_comma_user_id == "cu_alice"
    assert forged.personal_link_version == linked.personal_link_version
    assert forged.personal_linked_at
  end

  test "handoff switches start off, only an owner or admin changes them, and are audited",
       %{org: org, alice: alice, bob: bob} do
    assert %{allow_cft_to_personal: false, allow_personal_to_cft: false} =
             PersonalBridge.handoff_policy(Repo.get!(Organization, org.id))

    {:ok, _} = Orgs.update_org(org, %{"allow_cft_to_personal" => true})
    refute Repo.get!(Organization, org.id).allow_cft_to_personal

    # A member, or no actor at all, is refused.
    assert {:error, :forbidden} =
             PersonalBridge.set_handoff_policy(org, %{"allow_cft_to_personal" => true},
               actor_user_id: bob.id
             )

    assert {:error, :forbidden} =
             PersonalBridge.set_handoff_policy(org, %{"allow_cft_to_personal" => true}, [])

    refute Repo.get!(Organization, org.id).allow_cft_to_personal

    {:ok, _} = Memberships.put_org_member(org.id, alice.id, "admin")

    assert {:error, :invalid_policy} =
             PersonalBridge.set_handoff_policy(org, %{"allow_cft_to_personal" => "yes"},
               actor_user_id: alice.id
             )

    assert {:ok, %{allow_cft_to_personal: true, allow_personal_to_cft: false}} =
             PersonalBridge.set_handoff_policy(org, %{"allow_cft_to_personal" => true},
               actor_user_id: alice.id
             )

    assert [audit] = Observability.list_audit_logs(org.id, action: "org.task_handoff.updated")
    assert audit.actor_user_id == alice.id
    assert audit.metadata["before"]["allow_cft_to_personal"] == "false"
    assert audit.metadata["after"]["allow_cft_to_personal"] == "true"
  end

  test "dispatch targets name their source; a personal link counts only while the org allows it",
       %{org: org, alice: alice} do
    {:ok, _} = link(org, alice, "cu_alice")
    assert {:ok, []} = PersonalBridge.list_personal_dispatch_targets("cu_alice")

    {:ok, _} = Memberships.put_org_member(org.id, alice.id, "admin")

    {:ok, _} =
      PersonalBridge.set_handoff_policy(org, %{"allow_personal_to_cft" => true},
        actor_user_id: alice.id
      )

    assert {:ok, [%{org_id: org_id, sources: ["personal_link"], swarms: []}]} =
             PersonalBridge.list_personal_dispatch_targets("cu_alice")

    assert org_id == org.id

    bind_active!(org, alice, "cu_alice")

    assert {:ok, [%{sources: ["personal_link", "team_binding"]}]} =
             PersonalBridge.list_personal_dispatch_targets("cu_alice")

    {:ok, context} = PersonalBridge.personal_member_context(org.id, alice.id)
    assert context.allow_personal_to_cft
    assert context.personal_comma_user_id == "cu_alice"
    assert context.team_binding.comma_user_id == "cu_alice"
  end

  test "Request their Comma lists a cxo Swarm only to an org owner and a privacy Swarm to nobody",
       %{org: org, alice: alice, bob: bob} do
    {:ok, _} = Memberships.put_org_member(org.id, alice.id, "owner")
    {:ok, _} = Memberships.put_org_member(org.id, bob.id, "admin")

    {:ok, standard} =
      BridgeForTeams.Projects.create_project(org.id, %{name: "Ops", slug: "ops"})

    {:ok, cxo} =
      BridgeForTeams.Projects.create_project(org.id, %{name: "Board", slug: "board"}, kind: "cxo")

    {:ok, privacy} =
      BridgeForTeams.Projects.create_project(org.id, %{name: "Private", slug: "private"},
        kind: "privacy"
      )

    {:ok, _} =
      PersonalBridge.set_handoff_policy(org, %{"allow_personal_to_cft" => true},
        actor_user_id: alice.id
      )

    {:ok, _} = link(org, alice, "cu_alice")
    {:ok, _} = link(org, bob, "cu_bob")

    swarm_ids = fn comma_user_id ->
      {:ok, [%{swarms: swarms}]} = PersonalBridge.list_personal_dispatch_targets(comma_user_id)
      swarms |> Enum.map(& &1.swarm_id) |> Enum.sort()
    end

    assert swarm_ids.("cu_alice") == Enum.sort([standard.id, cxo.id])
    assert swarm_ids.("cu_bob") == [standard.id]

    # By id, the restricted Swarms do not exist for the admin.
    assert {:error, :project_not_found} =
             PersonalBridge.personal_project_role(org.id, cxo.id, bob.id)

    assert {:error, :project_not_found} =
             PersonalBridge.personal_project_role(org.id, privacy.id, bob.id)

    assert {:ok, "admin"} = PersonalBridge.personal_project_role(org.id, cxo.id, alice.id)
  end

  # `BridgeForTeams.SwarmGovernance`: under strict Swarm governance an org
  # admin who is not an owner is offered only Swarms granted to them.
  test "Request their Comma offers a non-owner admin only granted Swarms under strict governance",
       %{org: org, alice: alice, bob: bob} do
    {:ok, _} = Memberships.put_org_member(org.id, alice.id, "owner")
    {:ok, _} = Memberships.put_org_member(org.id, bob.id, "admin")
    {:ok, granted} = BridgeForTeams.Projects.create_project(org.id, %{name: "A", slug: "a-gov"})
    {:ok, other} = BridgeForTeams.Projects.create_project(org.id, %{name: "B", slug: "b-gov"})
    {:ok, _} = Memberships.put_project_member(granted.id, bob.id, "user")

    {:ok, _} =
      PersonalBridge.set_handoff_policy(org, %{"allow_personal_to_cft" => true},
        actor_user_id: alice.id
      )

    {:ok, _} = link(org, alice, "cu_alice")
    {:ok, _} = link(org, bob, "cu_bob")

    swarms = fn comma_user_id ->
      {:ok, [%{swarms: swarms}]} = PersonalBridge.list_personal_dispatch_targets(comma_user_id)
      swarms |> Enum.map(&{&1.swarm_id, &1.role}) |> Enum.sort()
    end

    assert swarms.("cu_bob") == Enum.sort([{granted.id, "admin"}, {other.id, "admin"}])

    {:ok, _} = BridgeForTeams.SwarmGovernance.set(org, true, actor_user_id: alice.id)

    assert swarms.("cu_bob") == [{granted.id, "user"}]
    assert swarms.("cu_alice") == Enum.sort([{granted.id, "admin"}, {other.id, "admin"}])
    assert {:error, _} = PersonalBridge.personal_project_role(org.id, other.id, bob.id)
  end

  test "a former member's leftover project grant gives no role; a stopped user or organization reads as gone",
       %{org: org, alice: alice, bob: bob} do
    project =
      %Project{}
      |> Project.changeset(%{
        org_id: org.id,
        name: "Ops",
        slug: "ops-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        salix_group_id: "grp_ops_#{SystemsRuntime.Proc.unique_integer([:positive])}"
      })
      |> Repo.insert!()

    grant_project!(project, bob)
    assert {:ok, "user"} = PersonalBridge.personal_project_role(org.id, project.id, bob.id)

    # Bob leaves; his explicit project grant is left behind.
    Repo.delete_all(from(m in OrgMembership, where: m.org_id == ^org.id and m.user_id == ^bob.id))

    assert Repo.get_by(ProjectMembership, project_id: project.id, user_id: bob.id)
    assert {:error, :forbidden} = PersonalBridge.personal_project_role(org.id, project.id, bob.id)

    # Alice approves, then her user stops before she completes.
    {:ok, _} = Memberships.put_org_member(org.id, alice.id, "admin")
    {:ok, _} = link(org, alice, "cu_alice")

    {:ok, _} =
      PersonalBridge.set_handoff_policy(org, %{"allow_personal_to_cft" => true},
        actor_user_id: alice.id
      )

    {:ok, [alice_link]} = PersonalBridge.list_personal_links("cu_alice")
    snapshot = snapshot(org, alice_link, "cu_alice")
    verifier = verifier()
    {:ok, %{grant: grant}} = approve(org, alice, "cu_alice_2", verifier)
    set_user_status!(alice, "disabled")

    assert {:error, :not_member} =
             PersonalBridge.complete_personal_link(%{
               comma_user_id: "cu_alice_2",
               grant: grant,
               code_verifier: verifier
             })

    assert {:error, :stale_personal_link} = PersonalBridge.verify_personal_recipient(snapshot)
    assert {:error, :not_member} = PersonalBridge.personal_member_context(org.id, alice.id)
    assert {:ok, []} = PersonalBridge.list_personal_dispatch_targets("cu_alice")
    assert {:ok, []} = PersonalBridge.list_personal_links("cu_alice")

    # A stopped organization: nothing is approved, completed or read.
    set_user_status!(alice, "active")
    carol = member!(org, "carol")
    grant_project!(project, carol)
    carol_verifier = verifier()
    {:ok, %{grant: carol_grant}} = approve(org, carol, "cu_carol", carol_verifier)
    {:ok, %{request: request}} = start("cu_carol_2", verifier())
    Repo.update_all(from(o in Organization, where: o.id == ^org.id), set: [status: "suspended"])

    assert {:error, :not_member} = PersonalBridge.approve_personal_link(org, carol, request)

    assert {:error, :not_member} =
             PersonalBridge.complete_personal_link(%{
               comma_user_id: "cu_carol",
               grant: carol_grant,
               code_verifier: carol_verifier
             })

    assert {:error, :forbidden} =
             PersonalBridge.personal_project_role(org.id, project.id, carol.id)

    assert :unknown =
             PersonalBridge.personal_conversation_audience(org.id, %{
               group_id: project.salix_group_id
             })
  end

  test "an organization's members with a personal link: active ones of this organization only, page by page",
       %{org: org, alice: alice, bob: bob} do
    {:ok, _} = link(org, alice, "cu_alice")
    {:ok, _} = link(org, bob, "cu_bob")
    _unlinked = member!(org, "dave")
    other = org!("Other")
    carol = member!(other, "carol")
    {:ok, _} = link(other, carol, "cu_carol")
    bob_membership = membership(org, bob)

    assert {:ok, %{members: members, next: nil}} =
             PersonalBridge.list_org_personal_link_members(org.id, nil)

    assert Enum.sort(Enum.map(members, & &1.comma_user_id)) == ["cu_alice", "cu_bob"]

    assert %{
             bft_user_id: bob_id,
             membership_id: bob_membership_id,
             personal_link_version: version,
             name: "bob"
           } = Enum.find(members, &(&1.comma_user_id == "cu_bob"))

    assert {bob_id, bob_membership_id, version} ==
             {bob.id, bob_membership.id, bob_membership.personal_link_version}

    # Pages follow the membership id: 200, then the rest.
    for n <- 1..200, do: {:ok, _} = link(org, member!(org, "m#{n}"), "cu_m#{n}")

    assert {:ok, %{members: first, next: cursor}} =
             PersonalBridge.list_org_personal_link_members(org.id, nil)

    assert length(first) == 200 and is_binary(cursor)

    assert {:ok, %{members: second, next: nil}} =
             PersonalBridge.list_org_personal_link_members(org.id, cursor)

    assert length(second) == 2
    assert MapSet.disjoint?(MapSet.new(first), MapSet.new(second))

    # A stopped user, then a member who left, is nobody's colleague.
    set_user_status!(bob, "disabled")
    refute listed?(org, "cu_bob")
    set_user_status!(bob, "active")
    assert listed?(org, "cu_bob")
    Repo.delete_all(from(m in OrgMembership, where: m.id == ^bob_membership.id))
    refute listed?(org, "cu_bob")
  end

  defp listed?(org, account) do
    Stream.unfold(nil, fn
      :done ->
        nil

      cursor ->
        {:ok, %{members: members, next: next}} =
          PersonalBridge.list_org_personal_link_members(org.id, cursor)

        {members, next || :done}
    end)
    |> Enum.concat()
    |> Enum.any?(&(&1.comma_user_id == account))
  end

  test "a removed member's suspended binding keeps its account as history only",
       %{org: org, alice: alice, bob: bob} do
    bind_active!(org, alice, "cu_shared")
    :ok = Memberships.remove_org_member(org.id, alice.id)

    assert "suspended" =
             Repo.one(
               from(b in OrgMemberCommaBinding, where: b.user_id == ^alice.id, select: b.status)
             )

    assert {:ok, _} = link(org, bob, "cu_shared")
    carol = member!(org, "carol")

    assert {:error, :comma_account_in_use} =
             TeamWorkspaceBindings.bind_member(org, carol.id, "carol@comma.test",
               comma_user_id: "cu_shared"
             )

    {:ok, _} = PersonalBridge.unlink_personal_link(%{comma_user_id: "cu_shared", org_id: org.id})

    assert {:ok, _binding, :bound} =
             TeamWorkspaceBindings.bind_member(org, carol.id, "carol@comma.test",
               comma_user_id: "cu_shared"
             )
  end

  test "making a link waits for the release switch; ending one never does",
       %{org: org, alice: alice} do
    {:ok, _} = link(org, alice, "cu_alice")
    verifier = verifier()
    {:ok, %{request: request}} = start("cu_alice_2", verifier)
    {:ok, %{grant: grant}} = PersonalBridge.approve_personal_link(org, alice, request)

    SystemsRuntime.put_env(:bridge_for_teams_core, :personal_link_writes_enabled, false)

    on_exit(fn ->
      SystemsRuntime.put_env(:bridge_for_teams_core, :personal_link_writes_enabled, true)
    end)

    assert {:error, :personal_link_disabled} = start("cu_alice_3", verifier())

    assert {:error, :personal_link_disabled} =
             PersonalBridge.approve_personal_link(org, alice, request)

    assert {:error, :personal_link_disabled} =
             PersonalBridge.complete_personal_link(%{
               comma_user_id: "cu_alice_2",
               grant: grant,
               code_verifier: verifier
             })

    assert {:ok, _} =
             PersonalBridge.unlink_personal_link(%{comma_user_id: "cu_alice", org_id: org.id})

    assert {:ok, %{cleared: 0}} = PersonalBridge.erase_personal_links("cu_alice")
  end

  test "a rollback past this release is safe only with the switch off and no personal link left",
       %{org: org, alice: alice} do
    {:ok, _} = link(org, alice, "cu_alice")
    assert {:error, :personal_link_writes_enabled} = PersonalBridge.rollback_check()

    SystemsRuntime.put_env(:bridge_for_teams_core, :personal_link_writes_enabled, false)

    on_exit(fn ->
      SystemsRuntime.put_env(:bridge_for_teams_core, :personal_link_writes_enabled, true)
    end)

    assert {:error, {:existing_personal_links, 1}} = PersonalBridge.rollback_check()

    {:ok, _} = PersonalBridge.unlink_personal_link(%{comma_user_id: "cu_alice", org_id: org.id})
    assert :ok = PersonalBridge.rollback_check()
  end

  # ---- helpers ----

  defp grant_project!(project, user) do
    %ProjectMembership{}
    |> ProjectMembership.changeset(%{project_id: project.id, user_id: user.id, role: "user"})
    |> Repo.insert!(on_conflict: :nothing)
  end

  defp set_user_status!(user, status) do
    Repo.update_all(from(u in User, where: u.id == ^user.id), set: [status: status])
  end

  defp org!(name) do
    {:ok, org} =
      Orgs.create_org(%{
        name: "#{name} Team",
        slug: "#{String.downcase(name)}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      })

    org
  end

  defp member!(org, name) do
    {:ok, user} =
      Accounts.create_user(%{
        email: "#{name}-#{SystemsRuntime.Proc.unique_integer([:positive])}@acme.test",
        name: name
      })

    {:ok, _} = Memberships.put_org_member(org.id, user.id, "member")
    user
  end

  defp bind_active!(org, user, comma_user_id) do
    %OrgMemberCommaBinding{}
    |> OrgMemberCommaBinding.changeset(%{
      org_id: org.id,
      user_id: user.id,
      comma_email: "#{comma_user_id}@comma.test",
      comma_user_id: comma_user_id,
      team_workspace_id: "ws_#{comma_user_id}",
      binding_version: 1,
      status: "active"
    })
    |> Repo.insert!()
  end

  defp verifier, do: Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

  defp start(comma_user_id, verifier) do
    PersonalBridge.start_personal_link(%{
      comma_user_id: comma_user_id,
      comma_email: "#{comma_user_id}@comma.test",
      code_challenge: Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)
    })
  end

  defp approve(org, user, comma_user_id, verifier) do
    {:ok, %{request: request}} = start(comma_user_id, verifier)
    PersonalBridge.approve_personal_link(org, user, request)
  end

  defp link(org, user, comma_user_id) do
    verifier = verifier()

    with {:ok, %{grant: grant}} <- approve(org, user, comma_user_id, verifier) do
      PersonalBridge.complete_personal_link(%{
        comma_user_id: comma_user_id,
        grant: grant,
        code_verifier: verifier
      })
    end
  end

  defp membership(org, user), do: Repo.get_by!(OrgMembership, org_id: org.id, user_id: user.id)

  defp snapshot(org, link, comma_user_id),
    do: %{
      org_id: org.id,
      membership_id: link.membership_id,
      personal_link_version: link.personal_link_version,
      comma_user_id: comma_user_id
    }
end
