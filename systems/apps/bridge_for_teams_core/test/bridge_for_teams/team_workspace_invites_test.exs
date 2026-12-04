defmodule BridgeForTeams.TeamWorkspaceInvitesTest do
  @moduledoc """
  Team Comma Workspace invitation email: the bind enqueues it with the
  binding, the Reconciler sends it (a failed send never undoes the binding),
  resend and withdraw for pending bindings, the send limits, and the inviter
  in the Comma invitation list.
  """
  use BridgeForTeams.DataCase, async: false

  import Ecto.Query

  alias BridgeForTeams.{Accounts, Memberships, Orgs, Repo}
  alias BridgeForTeams.{TeamWorkspaceBindings, TeamWorkspaceBridge}
  alias BridgeForTeams.Salix.Reconciler
  alias BridgeForTeams.Schema.{AuditLog, OrgMemberCommaBinding, ReconcileOutbox}
  alias BridgeForTeams.TeamWorkspaceInvites.Delivery.Fake

  @epoch ~U[2026-11-20 08:00:00.000000Z]

  setup do
    :ok = SystemsClock.manual(epoch: @epoch)
    on_exit(&SystemsClock.reset/0)

    old_limits = SystemsRuntime.get_env(:bridge_for_teams_core, :team_workspace_invite_limits)

    on_exit(fn ->
      if is_nil(old_limits),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :team_workspace_invite_limits),
        else:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            :team_workspace_invite_limits,
            old_limits
          )
    end)

    n = SystemsRuntime.Proc.unique_integer([:positive])

    {:ok, org} = Orgs.create_org(%{name: "Acme Invites", slug: "acme-invites-#{n}"})

    {:ok, owner} =
      Accounts.create_user(%{email: "owner-#{n}@acme.test", name: "Olivia Owner"})

    {:ok, member} = Accounts.create_user(%{email: "mia-#{n}@acme.test", name: "Mia"})
    {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")

    %{org: org, owner: owner, member: member}
  end

  defp invite_rows(binding_id) do
    Repo.all(
      from(r in ReconcileOutbox,
        where: r.aggregate_id == ^binding_id and r.op == "send_binding_invite",
        order_by: [asc: r.created_at, asc: r.id]
      )
    )
  end

  defp put_limits(limits),
    do: SystemsRuntime.put_env(:bridge_for_teams_core, :team_workspace_invite_limits, limits)

  test "bind sends one invitation through the Reconciler; a failed send keeps the binding and retries",
       %{org: org, owner: owner, member: member} do
    {:ok, binding, :bound} =
      TeamWorkspaceBindings.bind_member(org, member.id, "Mia@Example.com",
        actor_user_id: owner.id
      )

    assert binding.status == "pending_signup"
    assert [row] = invite_rows(binding.id)
    assert row.status == "pending"
    assert row.payload["binding_version"] == 1

    Fake.script_result({:error, {:transport, :econnrefused}})
    assert {:ok, _} = Reconciler.drain_once()
    assert Fake.deliveries() == []
    assert %ReconcileOutbox{status: "pending", attempts: 1} = Repo.get!(ReconcileOutbox, row.id)
    assert Repo.get!(OrgMemberCommaBinding, binding.id).status == "pending_signup"

    Fake.script_result(nil)
    assert {:ok, _} = Reconciler.drain_once()
    assert Repo.get!(ReconcileOutbox, row.id).status == "done"

    assert [%{email: "mia@example.com", subject: subject, body: body, html: html}] =
             Fake.deliveries()

    assert subject =~ "Acme Invites"
    assert body =~ "Olivia Owner (#{owner.email})"
    assert body =~ "separate from your personal workspace"
    assert body =~ "Join Acme Invites"

    # The button opens Comma, and both parts say where the invitation is (the menu is at the bottom left).
    url = BridgeForTeams.TeamWorkspaceInvites.open_url()
    assert url =~ ~r{^https?://[^/]+/$}
    assert body =~ url
    assert body =~ "account menu at the bottom left, choose Switch workspace › Invitations"
    refute body =~ "top left"
    assert html =~ ~s(href="#{url}")
    assert html =~ "Join Acme Invites</a>"

    # The HTML says only who, what, the button, the address to sign in with and that it can be ignored;
    # the menu path and the separation note stay in the text part.
    assert html =~ "Sign in as mia@example.com to join."
    refute html =~ "Switch workspace"
    refute html =~ "separate from your personal workspace"
    # The button is the design system's brand fill under white text, in dark mode too.
    assert html =~ "background-color:#205bff;color:#ffffff"
    assert html =~ "Olivia Owner"

    # Sent once: a later drain sends nothing more.
    assert {:ok, _} = Reconciler.drain_once()
    assert length(Fake.deliveries()) == 1
  end

  test "the email shows the team workspace's icon inline, else its initial", %{org: org} do
    png =
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

    binding = %OrgMemberCommaBinding{
      id: SystemsRuntime.Proc.uuid(),
      comma_email: "mia@example.com"
    }

    render = &BridgeForTeams.TeamWorkspaceInvites.render(binding, %{org | icon: &1}, nil, nil)

    # An uploaded icon goes as an inline attachment the HTML names by cid: mail clients block data: images.
    with_icon = render.("data:image/png;base64," <> png)

    assert [
             %{
               "Content" => ^png,
               "ContentType" => "image/png",
               "ContentID" => "cid:team-icon",
               "Name" => "team-icon.png"
             }
           ] = with_icon.attachments

    assert with_icon.html =~
             ~s(<img src="cid:team-icon" alt="Acme Invites" width="40" height="40")

    refute with_icon.html =~ "data:image"

    # Without one, or with one mail clients may not show (WebP), the initial on a tile.
    for icon <- [nil, "data:image/webp;base64," <> png] do
      plain = render.(icon)
      assert plain.attachments == []
      refute plain.html =~ "cid:"
      assert plain.html =~ ~s(class="avatar")
    end
  end

  test "the email follows the member's locale, then the org default", %{
    org: org,
    owner: owner,
    member: member
  } do
    {:ok, org} = org |> Ecto.Changeset.change(default_locale: "zh_Hans") |> Repo.update()

    {:ok, _binding, :bound} =
      TeamWorkspaceBindings.bind_member(org, member.id, "mia@example.com",
        actor_user_id: owner.id
      )

    assert {:ok, _} = Reconciler.drain_once()
    assert [%{subject: subject, body: body}] = Fake.deliveries()
    assert subject =~ "「Acme Invites」"
    assert body =~ "相互隔离"
    assert body =~ "左下角账号菜单「切换工作空间 › 邀请」"
  end

  test "a rejected send fails the row; rows of a withdrawn binding send nothing",
       %{org: org, owner: owner, member: member} do
    {:ok, binding, :bound} =
      TeamWorkspaceBindings.bind_member(org, member.id, "mia@example.com",
        actor_user_id: owner.id
      )

    Fake.script_result({:error, {:postmark, 422, 300}})
    assert {:ok, _} = Reconciler.drain_once()
    assert [%ReconcileOutbox{status: "failed"}] = invite_rows(binding.id)
    assert Repo.get!(OrgMemberCommaBinding, binding.id).status == "pending_signup"

    Fake.script_result(nil)
    SystemsClock.advance(600_000)

    assert {:ok, _binding} =
             TeamWorkspaceBindings.resend_binding_invite(org, member.id, actor_user_id: owner.id)

    assert {:ok, _, _} =
             TeamWorkspaceBindings.revoke_binding_invite(org, member.id, actor_user_id: owner.id)

    assert {:ok, _} = Reconciler.drain_once()
    assert Fake.deliveries() == []
    assert [_failed, %ReconcileOutbox{status: "done"}] = invite_rows(binding.id)
  end

  test "resend: only pending bindings, once per cooldown, and the binding does not change",
       %{org: org, owner: owner, member: member} do
    assert {:error, :not_found} =
             TeamWorkspaceBindings.resend_binding_invite(org, member.id, actor_user_id: owner.id)

    {:ok, binding, :bound} =
      TeamWorkspaceBindings.bind_member(org, member.id, "mia@example.com",
        comma_user_id: "cu_mia",
        actor_user_id: owner.id
      )

    assert binding.status == "pending_acceptance"

    assert {:error, :invite_cooldown} =
             TeamWorkspaceBindings.resend_binding_invite(org, member.id, actor_user_id: owner.id)

    SystemsClock.advance(600_000)

    assert {:ok, resent} =
             TeamWorkspaceBindings.resend_binding_invite(org, member.id, actor_user_id: owner.id)

    assert resent.binding_version == binding.binding_version
    assert resent.status == "pending_acceptance"
    assert [_invite, %ReconcileOutbox{payload: %{"kind" => "resend"}}] = invite_rows(binding.id)

    assert Repo.exists?(
             from(a in AuditLog,
               where: a.org_id == ^org.id and a.action == "org_member.comma_invite_resent"
             )
           )

    assert {:error, :invite_cooldown} =
             TeamWorkspaceBindings.resend_binding_invite(org, member.id, actor_user_id: owner.id)

    assert {:ok, _} = Reconciler.drain_once()
    assert length(Fake.deliveries()) == 2

    # Accepted (provisioning/active) bindings take no resend or withdraw.
    {:ok, _} = binding |> Ecto.Changeset.change(status: "active") |> Repo.update()
    SystemsClock.advance(600_000)

    assert {:error, :not_pending} =
             TeamWorkspaceBindings.resend_binding_invite(org, member.id, actor_user_id: owner.id)

    assert {:error, :not_pending} =
             TeamWorkspaceBindings.revoke_binding_invite(org, member.id, actor_user_id: owner.id)
  end

  test "withdraw: the binding becomes unbound at version + 1 and the old invitation can't be accepted",
       %{org: org, owner: owner, member: member} do
    {:ok, binding, :bound} =
      TeamWorkspaceBindings.bind_member(org, member.id, "mia@example.com",
        comma_user_id: "cu_mia",
        actor_user_id: owner.id
      )

    assert {:ok, revoked, _sync} =
             TeamWorkspaceBindings.revoke_binding_invite(org, member.id, actor_user_id: owner.id)

    assert revoked.status == "unbound"
    assert revoked.binding_version == binding.binding_version + 1

    assert Repo.exists?(
             from(a in AuditLog,
               where: a.org_id == ^org.id and a.action == "org_member.comma_invite_revoked"
             )
           )

    assert {:error, _} =
             TeamWorkspaceBridge.accept_member_binding(%{
               comma_user_id: "cu_mia",
               binding_id: binding.id,
               binding_version: binding.binding_version
             })

    assert {:ok, []} = TeamWorkspaceBridge.list_pending_invitations("cu_mia")

    assert {:error, :not_pending} =
             TeamWorkspaceBindings.revoke_binding_invite(org, member.id, actor_user_id: owner.id)
  end

  test "the admin send limit refuses a bind or resend and writes nothing",
       %{org: org, owner: owner, member: member} do
    put_limits(actor_burst: 1)
    {:ok, other} = Accounts.create_user(%{email: "other-#{member.id}@acme.test"})
    {:ok, _} = Memberships.put_org_member(org.id, other.id, "member")

    {:ok, _binding, :bound} =
      TeamWorkspaceBindings.bind_member(org, member.id, "mia@example.com",
        actor_user_id: owner.id
      )

    assert {:error, :invite_rate_limited} =
             TeamWorkspaceBindings.bind_member(org, other.id, "other@example.com",
               actor_user_id: owner.id
             )

    assert {:error, :not_found} = TeamWorkspaceBindings.get_binding(org.id, other.id)

    SystemsClock.advance(600_000)

    assert {:error, :invite_rate_limited} =
             TeamWorkspaceBindings.resend_binding_invite(org, member.id, actor_user_id: owner.id)
  end

  test "the org send limit is shared by every admin", %{org: org, owner: owner, member: member} do
    put_limits(org_burst: 1)
    {:ok, admin} = Accounts.create_user(%{email: "admin-#{member.id}@acme.test"})
    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")

    {:ok, _binding, :bound} =
      TeamWorkspaceBindings.bind_member(org, member.id, "mia@example.com",
        actor_user_id: owner.id
      )

    assert {:error, :invite_rate_limited} =
             TeamWorkspaceBindings.bind_member(org, admin.id, "admin@example.com",
               actor_user_id: admin.id
             )

    assert {:error, :not_found} = TeamWorkspaceBindings.get_binding(org.id, admin.id)
  end

  test "the Comma invitation list names the inviter", %{org: org, owner: owner, member: member} do
    {:ok, _binding, :bound} =
      TeamWorkspaceBindings.bind_member(org, member.id, "mia@example.com",
        actor_user_id: owner.id
      )

    assert {:ok, [claimed]} =
             TeamWorkspaceBridge.claim_pending_bindings("cu_mia", "mia@example.com")

    assert claimed["invited_by_name"] == "Olivia Owner"
    assert claimed["invited_by_email"] == owner.email

    assert {:ok, [listed]} = TeamWorkspaceBridge.list_pending_invitations("cu_mia")
    assert listed["org_name"] == "Acme Invites"
    assert listed["invited_by_name"] == "Olivia Owner"
    assert listed["invited_by_email"] == owner.email
  end
end
