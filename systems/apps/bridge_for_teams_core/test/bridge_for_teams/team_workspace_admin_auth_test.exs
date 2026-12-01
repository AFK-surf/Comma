defmodule BridgeForTeams.TeamWorkspaceAdminAuthTest do
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{Accounts, Memberships, Orgs, TeamWorkspaceAdminAuth, TeamWorkspaceBridge}
  alias BridgeForTeams.Schema.{AuditLog, OrgMemberCommaBinding, User}

  setup do
    org = org!("acme")
    other_org = org!("globex")

    owner = user!("owner")
    admin = user!("admin")
    member = user!("member")

    {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")
    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")

    bind!(org, owner, "cu_owner", "ws_owner")
    bind!(org, admin, "cu_admin", "ws_admin")
    bind!(org, member, "cu_member", "ws_member")

    %{org: org, other_org: other_org, owner: owner, admin: admin, member: member}
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp org!(name) do
    {:ok, org} = Orgs.create_org(%{name: name, slug: "#{name}-#{uniq()}"})
    org
  end

  defp user!(name) do
    {:ok, user} = Accounts.create_user(%{email: "#{name}-#{uniq()}@acme.test", name: name})
    user
  end

  defp bind!(org, user, comma_user_id, workspace_id, status \\ "active") do
    %OrgMemberCommaBinding{}
    |> OrgMemberCommaBinding.changeset(%{
      org_id: org.id,
      user_id: user.id,
      comma_email: "#{comma_user_id}@comma.test",
      comma_user_id: comma_user_id,
      team_workspace_id: workspace_id,
      binding_version: 1,
      status: status
    })
    |> Repo.insert!()
  end

  defp principal(comma_user_id, overrides \\ %{}) do
    Map.merge(
      %{
        comma_user_id: comma_user_id,
        kind: "registered",
        email: "#{comma_user_id}@comma.test",
        email_verified: true,
        status: "active",
        source: "comma_client",
        name: comma_user_id
      },
      overrides
    )
  end

  defp audits(org, action) do
    Repo.all(from(a in AuditLog, where: a.org_id == ^org.id and a.action == ^action))
  end

  describe "live role decision" do
    test "owner, admin, and member reach exactly their capabilities", %{org: org} do
      for cu <- ["cu_owner", "cu_admin"], cap <- [:update_org, :manage_members, :manage_models] do
        assert {:ok, ctx} =
                 TeamWorkspaceAdminAuth.authorize_org_action(
                   principal(cu),
                   %{org_id: org.id},
                   cap
                 )

        assert ctx.org.id == org.id
        assert ctx.capability == cap
      end

      assert {:ok, %{role: "member", workspace_id: "ws_member"}} =
               TeamWorkspaceAdminAuth.authorize_org_action(
                 principal("cu_member"),
                 %{org_id: org.id},
                 :read_org
               )

      assert {:ok, _} =
               TeamWorkspaceAdminAuth.authorize_org_action(
                 principal("cu_member"),
                 %{workspace_id: "ws_member"},
                 "leave_org"
               )

      assert {:error, :insufficient_role} =
               TeamWorkspaceAdminAuth.authorize_org_action(
                 principal("cu_member", %{source: "comma_agent"}),
                 %{org_id: org.id},
                 :manage_members
               )

      assert [denied] = audits(org, "team_workspace.manage_members")
      assert denied.result == "denied"
      assert denied.metadata["source"] == "comma_agent"
      assert denied.metadata["comma_user_id"] == "cu_member"
      assert denied.metadata["workspace_id"] == "ws_member"

      assert {:error, :invalid_capability} =
               TeamWorkspaceAdminAuth.authorize_org_action(
                 principal("cu_owner"),
                 %{org_id: org.id},
                 :delete_everything
               )
    end

    test "a demotion or removal in BFT refuses the very next request", %{org: org, admin: admin} do
      p = principal("cu_admin")

      assert {:ok, _} =
               TeamWorkspaceAdminAuth.authorize_org_action(p, %{org_id: org.id}, :manage_members)

      {:ok, _} = Memberships.put_org_member(org.id, admin.id, "member")

      assert {:error, :insufficient_role} =
               TeamWorkspaceAdminAuth.authorize_org_action(p, %{org_id: org.id}, :manage_members)

      assert {:ok, %{role: "member"}} =
               TeamWorkspaceAdminAuth.resolve_member_context(p, %{org_id: org.id})

      Repo.delete_all(
        from(m in BridgeForTeams.Schema.OrgMembership, where: m.user_id == ^admin.id)
      )

      assert {:error, :not_member} =
               TeamWorkspaceAdminAuth.authorize_org_action(p, %{org_id: org.id}, :read_org)
    end

    test "an inactive BFT user is refused", %{org: org, owner: owner} do
      owner |> User.changeset(%{status: "disabled"}) |> Repo.update!()

      assert {:error, :inactive_bft_user} =
               TeamWorkspaceAdminAuth.authorize_org_action(
                 principal("cu_owner"),
                 %{org_id: org.id},
                 :read_org
               )
    end
  end

  describe "binding and org scope" do
    test "a binding that is not active is refused at once", %{org: org} do
      for status <- ~w(suspended unbound pending_acceptance provisioning) do
        Repo.update_all(
          from(b in OrgMemberCommaBinding, where: b.comma_user_id == "cu_owner"),
          set: [status: status]
        )

        assert {:error, :not_bound} =
                 TeamWorkspaceAdminAuth.authorize_org_action(
                   principal("cu_owner"),
                   %{org_id: org.id},
                   :read_org
                 ),
               "status #{status} must not authorize"
      end
    end

    test "another org's id or a mismatched workspace is refused", %{org: org, other_org: other} do
      p = principal("cu_owner")

      assert {:error, :not_bound} =
               TeamWorkspaceAdminAuth.authorize_org_action(p, %{org_id: other.id}, :read_org)

      assert {:error, :not_bound} =
               TeamWorkspaceAdminAuth.authorize_org_action(
                 p,
                 %{org_id: other.id, workspace_id: "ws_owner"},
                 :read_org
               )

      assert {:error, :not_bound} =
               TeamWorkspaceAdminAuth.authorize_org_action(
                 p,
                 %{org_id: org.id, workspace_id: "ws_member"},
                 :read_org
               )

      assert {:error, :invalid_org_ref} =
               TeamWorkspaceAdminAuth.authorize_org_action(p, %{org_id: "nope"}, :read_org)

      assert {:error, :invalid_org_ref} =
               TeamWorkspaceAdminAuth.authorize_org_action(p, %{}, :read_org)
    end
  end

  describe "principal" do
    test "guest, unverified, inactive, and unlabeled principals are refused", %{org: org} do
      ref = %{org_id: org.id}

      for {overrides, reason} <- [
            {%{kind: "guest"}, :guest_not_allowed},
            {%{kind: nil}, :guest_not_allowed},
            {%{email_verified: false}, :unverified_email},
            {%{email: "x@guest.comma.invalid"}, :unverified_email},
            {%{email: " "}, :unverified_email},
            {%{status: "suspended"}, :inactive_account},
            {%{source: "comma_web"}, :invalid_source},
            {%{comma_user_id: ""}, :invalid_principal}
          ] do
        assert {:error, ^reason} =
                 TeamWorkspaceAdminAuth.authorize_org_action(
                   principal("cu_owner", overrides),
                   ref,
                   :read_org
                 )
      end
    end
  end

  describe "audit" do
    test "membership writes and custom rows carry the context source", %{org: org, member: member} do
      {:ok, agent_ctx} =
        TeamWorkspaceAdminAuth.authorize_org_action(
          principal("cu_admin", %{source: "comma_agent"}),
          %{workspace_id: "ws_admin"},
          :manage_members,
          request_id: "req-agent"
        )

      {:ok, _} =
        Memberships.put_org_member(
          org.id,
          member.id,
          "admin",
          TeamWorkspaceAdminAuth.audit_opts(agent_ctx)
        )

      [row] =
        Repo.all(
          from(a in AuditLog,
            where:
              a.org_id == ^org.id and a.resource_type == "org_member" and
                a.request_id == "req-agent"
          )
        )

      assert row.actor_user_id == agent_ctx.bft_user.id
      assert row.metadata["source"] == "comma_agent"
      assert row.metadata["comma_user_id"] == "cu_admin"
      assert row.metadata["workspace_id"] == "ws_admin"
      assert row.metadata["new_role"] == "admin"

      {:ok, client_ctx} =
        TeamWorkspaceAdminAuth.authorize_org_action(
          principal("cu_owner"),
          %{org_id: org.id},
          :update_org
        )

      {:ok, _} =
        Orgs.update_org(org, %{"name" => "Acme 2"}, TeamWorkspaceAdminAuth.audit_opts(client_ctx))

      [org_row] = audits(org, "org.settings.updated")
      assert org_row.metadata["source"] == "comma_client"
      assert org_row.metadata["workspace_id"] == "ws_owner"

      {:ok, custom} =
        TeamWorkspaceAdminAuth.record_audit(client_ctx, %{
          action: "team_workspace.test",
          resource_type: "organization",
          metadata: %{"source" => "comma_agent", "note" => "kept"}
        })

      assert custom.metadata["source"] == "comma_client"
      assert custom.metadata["note"] == "kept"
      assert custom.actor_type == "user"
    end
  end

  describe "run_org_action/5" do
    test "runs the action under the live decision and rolls back on error", %{
      org: org,
      member: member
    } do
      p = principal("cu_admin")

      assert {:error, :insufficient_role} =
               TeamWorkspaceAdminAuth.run_org_action(
                 principal("cu_member"),
                 %{org_id: org.id},
                 :manage_members,
                 fn _ctx -> flunk("action must not run") end
               )

      assert [_] = audits(org, "team_workspace.manage_members")

      assert {:ok, "admin"} =
               TeamWorkspaceAdminAuth.run_org_action(
                 p,
                 %{org_id: org.id},
                 :manage_members,
                 fn ctx ->
                   {:ok, m} =
                     Memberships.put_org_member(
                       org.id,
                       member.id,
                       "admin",
                       TeamWorkspaceAdminAuth.audit_opts(ctx)
                     )

                   {:ok, m.role}
                 end
               )

      assert {:error, :boom} =
               TeamWorkspaceAdminAuth.run_org_action(
                 p,
                 %{org_id: org.id},
                 :manage_members,
                 fn ctx ->
                   {:ok, _} =
                     Memberships.put_org_member(
                       org.id,
                       member.id,
                       "member",
                       TeamWorkspaceAdminAuth.audit_opts(ctx)
                     )

                   {:error, :boom}
                 end
               )

      assert {:ok, "admin"} = Memberships.org_role(org.id, member.id)
    end
  end

  describe "find_or_create_bft_user_for_comma_user/1" do
    test "creates once by verified email and reuses an existing user", %{admin: admin} do
      p = principal("cu_new", %{email: "  New.Person@Example.COM "})

      assert {:ok, %User{} = created} =
               TeamWorkspaceAdminAuth.find_or_create_bft_user_for_comma_user(p)

      assert created.email == "new.person@example.com"

      assert {:ok, %User{id: id}} =
               TeamWorkspaceAdminAuth.find_or_create_bft_user_for_comma_user(
                 principal("cu_new", %{email: "new.person@example.com"})
               )

      assert id == created.id

      assert Repo.aggregate(from(u in User, where: u.email == "new.person@example.com"), :count) ==
               1

      assert {:ok, %User{id: admin_id}} =
               TeamWorkspaceAdminAuth.find_or_create_bft_user_for_comma_user(
                 principal("cu_x", %{email: String.upcase(admin.email)})
               )

      assert admin_id == admin.id

      assert {:error, :guest_not_allowed} =
               TeamWorkspaceAdminAuth.find_or_create_bft_user_for_comma_user(
                 principal("cu_g", %{kind: "guest", email: "g@guest.comma.invalid"})
               )

      assert {:error, :unverified_email} =
               TeamWorkspaceAdminAuth.find_or_create_bft_user_for_comma_user(
                 principal("cu_u", %{email: "u@example.com", email_verified: false})
               )

      refute Repo.exists?(
               from(u in User, where: u.email in ["g@guest.comma.invalid", "u@example.com"])
             )
    end
  end

  test "TeamWorkspaceBridge returns plain data over the port", %{org: org, owner: owner} do
    assert {:ok, dto} =
             TeamWorkspaceBridge.authorize_org_action(
               principal("cu_owner", %{source: "comma_agent"}),
               %{org_id: org.id, workspace_id: "ws_owner"},
               "update_org",
               %{request_id: "req-1"}
             )

    assert %{
             org_id: org_id,
             bft_user_id: bft_user_id,
             role: "owner",
             capability: :update_org,
             source: "comma_agent",
             workspace_id: "ws_owner",
             audit_actor: %{request_id: "req-1", source: "comma_agent"}
           } = dto

    assert org_id == org.id
    assert bft_user_id == owner.id
    refute Enum.any?(Map.values(dto), &is_struct/1)

    assert {:error, :insufficient_role} =
             TeamWorkspaceBridge.authorize_org_action(
               principal("cu_member"),
               %{org_id: org.id},
               :manage_models,
               %{}
             )

    assert {:ok, %{bft_user_id: _, email: "fresh@example.com"}} =
             TeamWorkspaceBridge.find_or_create_bft_user_for_comma_user(
               principal("cu_fresh", %{email: "fresh@example.com"})
             )
  end
end
