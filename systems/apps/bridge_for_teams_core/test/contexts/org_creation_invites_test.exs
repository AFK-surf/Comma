defmodule BridgeForTeams.OrgCreationInvitesTest do
  use BridgeForTeams.DataCase, async: true

  alias BridgeForTeams.{Accounts, Memberships, Observability, OrgCreationInvites, Orgs, Repo}
  alias BridgeForTeams.Auth.Sessions
  import Ecto.Query

  alias BridgeForTeams.Schema.{Organization, OrgCreationInvite}

  describe "create_invite_code/1" do
    test "returns the raw code once and stores only its hash" do
      suffix = unique_suffix()

      assert {:ok, %{code: code, invite: invite}} =
               OrgCreationInvites.create_invite_code(
                 org_name: "Founder Co",
                 org_slug: "founder-co-#{suffix}",
                 note: "founder"
               )

      assert String.starts_with?(code, "bft_")
      assert invite.note == "founder"
      assert invite.org_name == "Founder Co"
      assert invite.org_slug == "founder-co-#{suffix}"
      assert invite.code_hash == Sessions.hash_token(code)
      refute invite.code_hash == code
      assert %DateTime{} = invite.expires_at
    end
  end

  describe "redeem_invite_code/2" do
    test "creates organization, user, owner membership, and marks the code used" do
      suffix = unique_suffix()
      email = "owner-#{suffix}@example.com"
      org_slug = "acme-#{suffix}"

      {:ok, %{code: code, invite: invite}} =
        create_invite(org_name: "Acme", org_slug: org_slug)

      assert {:ok, %{org: org, user: user, membership: membership, invite: used}} =
               OrgCreationInvites.redeem_invite_code(code, %{
                 email: email,
                 name: "Owner"
               })

      assert user.email == email
      assert user.name == "Owner"
      assert org.name == "Acme"
      assert org.slug == org_slug
      assert membership.role == "owner"
      assert used.id == invite.id
      assert used.used_by_user_id == user.id
      assert used.used_org_id == org.id
      assert %DateTime{} = used.used_at
      assert {:ok, "owner"} = Memberships.org_role(org.id, user.id)
    end

    test "cannot reuse a code" do
      suffix = unique_suffix()
      {:ok, %{code: code}} = create_invite(org_name: "One", org_slug: "one-#{suffix}")

      assert {:ok, _} =
               OrgCreationInvites.redeem_invite_code(code, %{
                 email: "one-#{suffix}@example.com"
               })

      assert {:error, :invite_already_used} =
               OrgCreationInvites.redeem_invite_code(code, %{
                 email: "two-#{suffix}@example.com"
               })
    end

    test "rejects expired codes" do
      suffix = unique_suffix()

      {:ok, %{code: code}} =
        create_invite(org_name: "Expired", org_slug: "expired-#{suffix}", ttl_seconds: -1)

      assert {:error, :invite_expired} =
               OrgCreationInvites.redeem_invite_code(code, %{
                 email: "expired-#{suffix}@example.com"
               })
    end

    test "creates the organization from the invite even when submitted org attrs are forged" do
      suffix = unique_suffix()
      org_slug = "fixed-#{suffix}"
      {:ok, %{code: code}} = create_invite(org_name: "Fixed Co", org_slug: org_slug)

      assert {:ok, %{org: org}} =
               OrgCreationInvites.redeem_invite_code(code, %{
                 email: "fixed-#{suffix}@example.com",
                 org_name: "Forged Co",
                 org_slug: "forged-#{suffix}"
               })

      assert org.name == "Fixed Co"
      assert org.slug == org_slug
      assert {:error, :not_found} = Orgs.get_org_by_slug("forged-#{suffix}")
    end

    test "does not consume the code when user creation fails" do
      suffix = unique_suffix()
      email = "owner-#{suffix}@example.com"
      org_slug = "acme-#{suffix}"

      {:ok, _user} = Accounts.create_user(%{email: email})
      {:ok, %{code: code, invite: invite}} = create_invite(org_name: "Acme", org_slug: org_slug)

      assert {:error, %Ecto.Changeset{}} =
               OrgCreationInvites.redeem_invite_code(code, %{
                 email: String.upcase(email)
               })

      reloaded = Repo.get!(OrgCreationInvite, invite.id)
      assert is_nil(reloaded.used_at)
      assert {:error, :not_found} = Orgs.get_org_by_slug(org_slug)
    end
  end

  describe "redeemed_org_slug_for_user/3" do
    test "returns the redeemed org slug for an active owner or admin and enforces org scope" do
      suffix = unique_suffix()
      slug = "redeemed-#{suffix}"
      {:ok, %{code: code}} = create_invite(org_name: "Redeemed Co", org_slug: slug)

      {:ok, %{org: org, user: user}} =
        OrgCreationInvites.redeem_invite_code(code, %{
          email: "redeemed-#{suffix}@example.com",
          name: "Founder"
        })

      assert {:ok, ^slug} = OrgCreationInvites.redeemed_org_slug_for_user(user.id)
      assert {:ok, ^slug} = OrgCreationInvites.redeemed_org_slug_for_user(user.id, "")
      assert {:ok, ^slug} = OrgCreationInvites.redeemed_org_slug_for_user(user.id, slug)

      {:ok, other_org} =
        Orgs.create_org(%{"name" => "Other Co", "slug" => "other-#{suffix}"})

      {:ok, _} = Memberships.put_org_member(other_org.id, user.id, "owner")
      assert :error = OrgCreationInvites.redeemed_org_slug_for_user(user.id, other_org.slug)

      {:ok, co_owner} = Accounts.create_user(%{email: "co-owner-#{suffix}@example.com"})
      {:ok, _} = Memberships.put_org_member(org.id, co_owner.id, "owner")
      {:ok, _} = Memberships.put_org_member(org.id, user.id, "admin")
      assert {:ok, ^slug} = OrgCreationInvites.redeemed_org_slug_for_user(user.id)
      assert {:ok, ^slug} = OrgCreationInvites.redeemed_org_slug_for_user(user.id, slug)

      {:ok, _} = Memberships.put_org_member(org.id, user.id, "member")
      assert :error = OrgCreationInvites.redeemed_org_slug_for_user(user.id)
      assert :error = OrgCreationInvites.redeemed_org_slug_for_user(user.id, slug)

      :ok = Memberships.remove_org_member(org.id, user.id)
      assert :error = OrgCreationInvites.redeemed_org_slug_for_user(user.id)
      assert :error = OrgCreationInvites.redeemed_org_slug_for_user(user.id, slug)
    end

    test "returns :error for users who did not redeem an invite" do
      suffix = unique_suffix()
      {:ok, user} = Accounts.create_user(%{email: "plain-#{suffix}@example.com"})
      {:ok, org} = Orgs.create_org(%{"name" => "Plain Co", "slug" => "plain-#{suffix}"})
      {:ok, _} = Memberships.put_org_member(org.id, user.id, "owner")

      assert :error = OrgCreationInvites.redeemed_org_slug_for_user(user.id)
      assert :error = OrgCreationInvites.redeemed_org_slug_for_user(user.id, org.slug)
    end

    test "restricts matches to auth_session.sso_org_id when present" do
      suffix = unique_suffix()
      slug_a = "sso-a-#{suffix}"
      {:ok, %{code: code_a}} = create_invite(org_name: "SSO A", org_slug: slug_a)

      {:ok, %{org: org_a, user: user}} =
        OrgCreationInvites.redeem_invite_code(code_a, %{
          email: "sso-user-#{suffix}@example.com",
          name: "SSO User"
        })

      {:ok, org_b} = Orgs.create_org(%{"name" => "SSO B", "slug" => "sso-b-#{suffix}"})
      {:ok, _} = Memberships.put_org_member(org_b.id, user.id, "owner")

      assert :error =
               OrgCreationInvites.redeemed_org_slug_for_user(user.id, nil,
                 auth_session: %{sso_org_id: org_b.id}
               )

      assert :error =
               OrgCreationInvites.redeemed_org_slug_for_user(user.id, org_a.slug,
                 auth_session: %{sso_org_id: org_b.id}
               )

      assert {:ok, ^slug_a} =
               OrgCreationInvites.redeemed_org_slug_for_user(user.id, nil,
                 auth_session: %{sso_org_id: org_a.id}
               )

      assert {:ok, ^slug_a} =
               OrgCreationInvites.redeemed_org_slug_for_user(user.id, org_a.slug,
                 auth_session: %{sso_org_id: org_a.id}
               )
    end

    test "tracks renamed org slugs and ignores unrelated orgs reusing the old slug" do
      suffix = unique_suffix()
      old_slug = "alpha-#{suffix}"
      new_slug = "bravo-#{suffix}"
      {:ok, %{code: code}} = create_invite(org_name: "Alpha Co", org_slug: old_slug)

      {:ok, %{org: org, user: user}} =
        OrgCreationInvites.redeem_invite_code(code, %{
          email: "rename-#{suffix}@example.com",
          name: "Founder"
        })

      {:ok, _renamed} = Orgs.update_org(org, %{"slug" => new_slug})

      assert {:ok, ^new_slug} = OrgCreationInvites.redeemed_org_slug_for_user(user.id)
      assert {:ok, ^new_slug} = OrgCreationInvites.redeemed_org_slug_for_user(user.id, new_slug)
      assert :error = OrgCreationInvites.redeemed_org_slug_for_user(user.id, old_slug)

      {:ok, reused_org} = Orgs.create_org(%{"name" => "Reused Alpha", "slug" => old_slug})
      {:ok, _} = Memberships.put_org_member(reused_org.id, user.id, "owner")

      assert :error = OrgCreationInvites.redeemed_org_slug_for_user(user.id, old_slug)
      assert {:ok, ^new_slug} = OrgCreationInvites.redeemed_org_slug_for_user(user.id)
    end

    test "returns :error when the redeemed org is not active" do
      suffix = unique_suffix()
      slug = "inactive-#{suffix}"
      {:ok, %{code: code}} = create_invite(org_name: "Inactive Co", org_slug: slug)

      {:ok, %{org: org, user: user}} =
        OrgCreationInvites.redeem_invite_code(code, %{
          email: "inactive-#{suffix}@example.com",
          name: "Founder"
        })

      assert {1, nil} =
               Repo.update_all(
                 from(o in Organization, where: o.id == ^org.id),
                 set: [status: "suspended"]
               )

      assert :error = OrgCreationInvites.redeemed_org_slug_for_user(user.id)
      assert :error = OrgCreationInvites.redeemed_org_slug_for_user(user.id, org.slug)
    end
  end

  defp unique_suffix do
    SystemsRuntime.Proc.unique_integer([:positive, :monotonic])
  end

  defp create_invite(attrs) do
    OrgCreationInvites.create_invite_code(attrs)
  end
end
