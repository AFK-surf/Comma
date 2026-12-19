defmodule BridgeForTeams.AuthTest do
  @moduledoc """
  End-to-end auth-code flow + session lifecycle + JIT provisioning driven by the
  injected `BridgeForTeams.Auth.OIDC.Fake` (no IdP, no salix node). DB-backed via
  the DataCase sandbox.
  """
  use BridgeForTeams.DataCase, async: true

  alias BridgeForTeams.{Auth, Observability}
  alias BridgeForTeams.Auth.{Feishu, Lark, OIDC, Sessions}

  alias BridgeForTeams.Schema.{
    ApiKey,
    Organization,
    OrgMembership,
    OrgSsoConnection,
    OrgSsoIdentity,
    User
  }

  setup do
    # Belt-and-braces: the suite configures the Fake, assert it's active.
    assert OIDC.impl() == OIDC.Fake
    assert Feishu.impl() == Feishu.Fake
    assert Lark.impl() == Lark.Fake
    :ok
  end

  defp org!(attrs \\ %{}) do
    n = SystemsRuntime.Proc.unique_integer([:positive])
    tenant_id = "org_#{n}"

    org =
      %Organization{}
      |> Organization.changeset(
        Map.merge(
          %{
            name: "Org #{n}",
            slug: "org-#{n}",
            salix_tenant_id: tenant_id,
            billing_account_id: "bridge-ba-#{tenant_id}"
          },
          attrs
        )
      )
      |> Repo.insert!()

    :ok =
      BillingCore.Accounts.ensure_account(%{
        billing_account_id: org.billing_account_id,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org.id
      })

    org
  end

  defp sso!(org, attrs \\ %{}) do
    base = %{
      org_id: org.id,
      issuer: "https://idp.test",
      client_id: "client-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      client_secret: "the-secret",
      allowed_domains: [],
      default_role: "member"
    }

    %OrgSsoConnection{}
    |> OrgSsoConnection.changeset(Map.merge(base, attrs))
    |> Repo.insert!()
  end

  describe "authorize_url/2" do
    test "builds a redirect for a configured org" do
      org = org!()
      sso!(org)

      assert {:ok, %{url: url, state: state, code_verifier: verifier}} =
               Auth.authorize_url(org.id)

      assert String.contains?(url, "/authorize?")
      assert is_binary(state) and is_binary(verifier)
    end

    test "errors when the org has no SSO connection" do
      org = org!()
      assert {:error, :no_sso_connection} = Auth.authorize_url(org.id)
    end

    test "builds a Feishu redirect for a Feishu SSO org" do
      org = org!()
      sso!(org, %{provider: "feishu", issuer: nil, client_id: "feishu-client"})

      assert {:ok, %{url: url, state: state, code_verifier: nil}} = Auth.authorize_url(org.id)
      assert String.contains?(url, "https://feishu.test/oauth/authorize?")
      assert String.starts_with?(state, "fake-feishu-state-")
    end

    test "builds a Lark redirect with a code verifier for a Lark SSO org" do
      org = org!()
      sso!(org, %{provider: "lark", issuer: nil, client_id: "cli_lark"})

      assert {:ok, %{url: url, state: state, code_verifier: verifier}} =
               Auth.authorize_url(org.id)

      assert String.contains?(url, "https://lark.test/oauth/authorize?")
      assert String.starts_with?(state, "fake-lark-state-")
      assert is_binary(verifier)
    end
  end

  describe "callback/3 (auth-code flow + JIT provisioning)" do
    test "provisions a new user + org membership and returns a session" do
      org = org!()
      sso!(org)

      OIDC.Fake.script_claims(%{
        "iss" => "https://idp.test",
        "sub" => "abc",
        "email" => "New.User@Example.test",
        "email_verified" => true,
        "name" => "New User",
        "secret_extra_claim" => "must-not-be-stored"
      })

      assert {:ok, %{user: user, token: token, session: session}} =
               Auth.callback(org.id, %{"code" => "authcode"}, code_verifier: "v", device: "web")

      # new generic_oidc user keeps global users.email nil; email is stored on OrgSsoIdentity
      assert user.email == nil
      assert user.name == "New User"
      assert Repo.get(User, user.id)

      identity =
        Repo.get_by!(OrgSsoIdentity,
          org_id: org.id,
          user_id: user.id,
          provider: "generic_oidc",
          provider_subject_type: "sub",
          provider_subject: "https://idp.test abc"
        )

      assert identity.email == "new.user@example.test"
      refute Map.has_key?(identity.provider_profile, "secret_extra_claim")
      assert identity.provider_profile["sub"] == "abc"

      # org membership created with default role
      m = Repo.get_by(OrgMembership, org_id: org.id, user_id: user.id)
      assert m.role == "member"

      assert [audit] =
               Observability.list_audit_logs(org.id,
                 action: "org_member.granted",
                 resource_type: "org_member"
               )

      assert audit.actor_user_id == user.id
      assert audit.resource_id == user.id
      assert audit.result == "ok"
      assert audit.metadata["source"] == "sso_jit"
      assert audit.metadata["provider"] == "generic_oidc"
      assert audit.metadata["new_role"] == "member"
      refute Map.has_key?(audit.metadata, "email")
      refute Map.has_key?(audit.metadata, "subject")
      refute Map.has_key?(audit.metadata, "provider_subject")
      refute Enum.any?(audit.metadata, fn {_key, value} -> value == "New.User@Example.test" end)
      refute Enum.any?(audit.metadata, fn {_key, value} -> value == "abc" end)

      assert [event] = Observability.list_events(org.id, audit_log_id: audit.id)
      assert event.domain == "audit"
      assert event.event_type == "audit.org_member.granted"
      assert event.correlation_id == audit.request_id

      # session usable and permanently scoped to the issuing org
      assert session.user_id == user.id
      assert session.sso_org_id == org.id
      assert {:ok, ^user} = Auth.authenticate_session(token) |> normalize_user(user)
    end

    test "reuses an existing user and does not duplicate membership" do
      org = org!()
      sso!(org)

      existing =
        %User{}
        |> User.changeset(%{email: "dup@example.test", name: "Existing"})
        |> Repo.insert!()

      %OrgMembership{}
      |> OrgMembership.changeset(%{org_id: org.id, user_id: existing.id, role: "admin"})
      |> Repo.insert!()

      OIDC.Fake.script_claims(%{
        "sub" => "x",
        "email" => "dup@example.test",
        "email_verified" => true
      })

      assert {:ok, %{user: user}} = Auth.callback(org.id, %{"code" => "c"}, code_verifier: "v")
      assert user.id == existing.id
      # role preserved, single membership
      assert [%{role: "admin"}] = Repo.all(from m in OrgMembership, where: m.org_id == ^org.id)

      assert [] =
               Observability.list_audit_logs(org.id,
                 action: "org_member.granted",
                 resource_type: "org_member"
               )
    end

    test "enforces allowed_domains" do
      org = org!()
      sso!(org, %{allowed_domains: ["allowed.test"]})

      OIDC.Fake.script_claims(%{
        "sub" => "x",
        "email" => "user@blocked.test",
        "email_verified" => true
      })

      assert {:error, :domain_not_allowed} =
               Auth.callback(org.id, %{"code" => "c"}, code_verifier: "v")

      OIDC.Fake.script_claims(%{
        "sub" => "y",
        "email" => "user@allowed.test",
        "email_verified" => true
      })

      assert {:ok, _} = Auth.callback(org.id, %{"code" => "c"}, code_verifier: "v")
    end

    test "rejects unverified emails" do
      org = org!()
      sso!(org)

      for bad_verified <- [false, nil, "false", "true"] do
        OIDC.Fake.script_claims(%{
          "sub" => "x",
          "email" => "u@example.test",
          "email_verified" => bad_verified
        })

        assert {:error, :email_not_verified} =
                 Auth.callback(org.id, %{"code" => "c"}, code_verifier: "v")
      end

      OIDC.Fake.script_claims(%{
        "email" => "u@example.test",
        "email_verified" => true
      })

      assert {:error, :missing_subject} =
               Auth.callback(org.id, %{"code" => "c"}, code_verifier: "v")
    end

    test "isolates OIDC login from users in another organization (prevents cross-org takeover)" do
      victim_org = org!()
      attacker_org = org!()
      sso!(attacker_org, %{issuer: "https://evil-idp.example.test"})

      victim =
        %User{}
        |> User.changeset(%{email: "ceo@victim.test", name: "Victim CEO"})
        |> Repo.insert!()

      %OrgMembership{}
      |> OrgMembership.changeset(%{org_id: victim_org.id, user_id: victim.id, role: "owner"})
      |> Repo.insert!()

      OIDC.Fake.script_claims(%{
        "sub" => "attacker-sub-1",
        "email" => "ceo@victim.test",
        "email_verified" => true,
        "name" => "Impersonator"
      })

      assert {:ok, %{user: isolated_user}} =
               Auth.callback(attacker_org.id, %{"code" => "c"}, code_verifier: "v")

      # Never logs into victim's user account or adds victim to attacker_org
      assert isolated_user.id != victim.id
      assert isolated_user.email == nil
      assert Repo.get_by(OrgMembership, org_id: attacker_org.id, user_id: victim.id) == nil
      assert Repo.get_by(OrgMembership, org_id: attacker_org.id, user_id: isolated_user.id)

      identity =
        Repo.get_by!(OrgSsoIdentity,
          org_id: attacker_org.id,
          provider: "generic_oidc",
          provider_subject_type: "sub",
          provider_subject: "https://evil-idp.example.test attacker-sub-1"
        )

      assert identity.user_id == isolated_user.id
      assert identity.email == "ceo@victim.test"

      # Subsequent login with the same issuer + sub reuses the isolated org user
      OIDC.Fake.script_claims(%{
        "sub" => "attacker-sub-1",
        "email" => "ceo@victim.test",
        "email_verified" => true
      })

      assert {:ok, %{user: repeat_user}} =
               Auth.callback(attacker_org.id, %{"code" => "c2"}, code_verifier: "v")

      assert repeat_user.id == isolated_user.id
    end

    test "prevents pre-squatting cross-org takeover when OIDC user is created before victim org invites email" do
      attacker_org = org!()
      victim_org = org!()
      sso!(attacker_org, %{issuer: "https://attacker-idp.example.test"})

      # 1. Attacker pre-squats future@victim.test via OIDC in attacker_org
      OIDC.Fake.script_claims(%{
        "sub" => "squat-sub",
        "email" => "future@victim.test",
        "email_verified" => true,
        "name" => "Squatter"
      })

      assert {:ok, %{user: attacker_user}} =
               Auth.callback(attacker_org.id, %{"code" => "c1"}, code_verifier: "v")

      assert attacker_user.email == nil

      # 2. Victim org later creates/invites future@victim.test
      victim =
        %User{}
        |> User.changeset(%{email: "future@victim.test", name: "Real Victim"})
        |> Repo.insert!()

      %OrgMembership{}
      |> OrgMembership.changeset(%{org_id: victim_org.id, user_id: victim.id, role: "owner"})
      |> Repo.insert!()

      assert victim.id != attacker_user.id

      # 3. Attacker logs in again via attacker_org OIDC -> still gets isolated user, never victim
      OIDC.Fake.script_claims(%{
        "sub" => "squat-sub",
        "email" => "future@victim.test",
        "email_verified" => true
      })

      assert {:ok, %{user: repeat_user}} =
               Auth.callback(attacker_org.id, %{"code" => "c2"}, code_verifier: "v")

      assert repeat_user.id == attacker_user.id
      assert repeat_user.id != victim.id
    end

    test "scopes SSO session to issuing org even when user also belongs to another org (no DoS lockout)" do
      org_a = org!()
      org_b = org!()
      sso!(org_a, %{issuer: "https://idp-a.example.test"})

      OIDC.Fake.script_claims(%{
        "sub" => "bound-sub",
        "email" => "member@example.test",
        "email_verified" => true
      })

      assert {:ok, %{user: user, session: session1}} =
               Auth.callback(org_a.id, %{"code" => "c1"}, code_verifier: "v")

      assert session1.sso_org_id == org_a.id
      assert Sessions.allows_org?(session1, org_a.id)
      refute Sessions.allows_org?(session1, org_b.id)

      # Another org unilaterally invites the user: org_a SSO still works without lockout,
      # and the issued session remains strictly scoped to org_a.
      %OrgMembership{}
      |> OrgMembership.changeset(%{org_id: org_b.id, user_id: user.id, role: "member"})
      |> Repo.insert!()

      OIDC.Fake.script_claims(%{
        "sub" => "bound-sub",
        "email" => "member@example.test",
        "email_verified" => true
      })

      assert {:ok, %{user: repeat_user, session: session2}} =
               Auth.callback(org_a.id, %{"code" => "c2"}, code_verifier: "v")

      assert repeat_user.id == user.id
      assert session2.sso_org_id == org_a.id
      assert Sessions.allows_org?(session2, org_a.id)
      refute Sessions.allows_org?(session2, org_b.id)
    end

    test "allows org owner and multi-org users to bind OIDC, rejects same-issuer sub swap, and rebinds on issuer rotation" do
      org = org!()
      other_org = org!()
      conn = sso!(org, %{issuer: "https://idp.example.test"})

      # 1. Org owner can bind and log in via their org's OIDC (no lockout)
      owner =
        %User{}
        |> User.changeset(%{email: "owner@example.test", name: "Owner"})
        |> Repo.insert!()

      %OrgMembership{}
      |> OrgMembership.changeset(%{org_id: org.id, user_id: owner.id, role: "owner"})
      |> Repo.insert!()

      assert {:ok, bound_owner} =
               Auth.provision_from_claims(conn, %{
                 "sub" => "owner-sub-1",
                 "email" => "owner@example.test",
                 "email_verified" => true
               })

      assert bound_owner.id == owner.id

      # 2. Multi-org user can still bind in org (session is org-scoped at Auth.callback)
      multi_org_user =
        %User{}
        |> User.changeset(%{email: "shared@example.test", name: "Shared"})
        |> Repo.insert!()

      %OrgMembership{}
      |> OrgMembership.changeset(%{org_id: org.id, user_id: multi_org_user.id, role: "member"})
      |> Repo.insert!()

      %OrgMembership{}
      |> OrgMembership.changeset(%{
        org_id: other_org.id,
        user_id: multi_org_user.id,
        role: "member"
      })
      |> Repo.insert!()

      assert {:ok, bound_multi} =
               Auth.provision_from_claims(conn, %{
                 "sub" => "shared-sub",
                 "email" => "shared@example.test",
                 "email_verified" => true
               })

      assert bound_multi.id == multi_org_user.id

      # 3. Same issuer with different sub for same email is rejected
      assert {:error, :sso_identity_mismatch} =
               Auth.provision_from_claims(conn, %{
                 "sub" => "owner-sub-2",
                 "email" => "owner@example.test",
                 "email_verified" => true
               })

      # 4. Also provision an email: nil OIDC-only member under the first issuer
      assert {:ok, oidc_only_member} =
               Auth.provision_from_claims(conn, %{
                 "sub" => "jit-sub-1",
                 "email" => "jit-member@example.test",
                 "email_verified" => true,
                 "name" => "JIT Member"
               })

      assert oidc_only_member.email == nil

      # Same issuer with different sub for email: nil member is rejected
      assert {:error, :sso_identity_mismatch} =
               Auth.provision_from_claims(conn, %{
                 "sub" => "jit-sub-2",
                 "email" => "jit-member@example.test",
                 "email_verified" => true
               })

      # 5. Owner rotates issuer -> both email-backed owner and email: nil member smoothly rebind to same user.id
      rotated_conn = %{conn | issuer: "https://new-idp.example.test"}

      assert {:ok, rebound_owner} =
               Auth.provision_from_claims(rotated_conn, %{
                 "sub" => "new-owner-sub",
                 "email" => "owner@example.test",
                 "email_verified" => true
               })

      assert rebound_owner.id == owner.id

      assert {:ok, rebound_jit} =
               Auth.provision_from_claims(rotated_conn, %{
                 "sub" => "new-jit-sub",
                 "email" => "jit-member@example.test",
                 "email_verified" => true
               })

      assert rebound_jit.id == oidc_only_member.id

      assert Repo.get_by!(OrgSsoIdentity,
               org_id: org.id,
               user_id: oidc_only_member.id,
               provider: "generic_oidc",
               provider_subject_type: "sub",
               provider_subject: "https://new-idp.example.test new-jit-sub"
             )
    end

    test "errors when the token response carries no id_token" do
      org = org!()
      sso!(org)
      OIDC.Fake.script_token(%{"access_token" => "only-access"})
      assert {:error, :no_id_token} = Auth.callback(org.id, %{"code" => "c"}, code_verifier: "v")
    end
  end

  describe "callback/3 (Feishu subject-first identity flow)" do
    test "provisions a user with no email using the stable Feishu subject" do
      org = org!()
      sso!(org, %{provider: "feishu", issuer: nil, client_id: "feishu-app"})

      Feishu.Fake.script_identity(%{
        "user_id" => "feishu-user-phone-only",
        "mobile" => "+10000000001",
        "display_name" => "Feishu Phone User",
        "profile" => %{"tenant_key" => "fake-tenant"}
      })

      assert {:ok, %{user: user, token: token, session: session}} =
               Auth.callback(org.id, %{"code" => "feishu-code"}, device: "web")

      assert user.email == nil
      assert user.name == "Feishu Phone User"
      assert session.user_id == user.id
      assert {:ok, ^user} = Auth.authenticate_session(token) |> normalize_user(user)

      identity =
        Repo.get_by!(OrgSsoIdentity,
          org_id: org.id,
          provider: "feishu",
          provider_subject_type: "user_id",
          provider_subject: "feishu-user-phone-only"
        )

      assert identity.user_id == user.id
      assert identity.email == nil
      assert identity.mobile == "+10000000001"
      assert identity.display_name == "Feishu Phone User"

      membership = Repo.get_by!(OrgMembership, org_id: org.id, user_id: user.id)
      assert membership.role == "member"

      assert [audit] =
               Observability.list_audit_logs(org.id,
                 action: "org_member.granted",
                 resource_type: "org_member"
               )

      assert audit.actor_user_id == user.id
      assert audit.actor_label == "Feishu Phone User"
      assert audit.resource_id == user.id
      assert audit.metadata["source"] == "sso_jit"
      assert audit.metadata["provider"] == "feishu"
      assert audit.metadata["new_role"] == "member"
      refute inspect(audit.metadata) =~ "feishu-user-phone-only"
      refute inspect(audit.metadata) =~ "+10000000001"
    end

    test "reuses the org-scoped Feishu identity instead of matching by mobile" do
      org = org!()
      sso!(org, %{provider: "feishu", issuer: nil, client_id: "feishu-app"})

      Feishu.Fake.script_identity(%{
        "user_id" => "feishu-user-reuse",
        "mobile" => "+10000000002",
        "display_name" => "First Name"
      })

      assert {:ok, %{user: first}} = Auth.callback(org.id, %{"code" => "first"})

      Feishu.Fake.script_identity(%{
        "user_id" => "feishu-user-reuse",
        "mobile" => "+10000000003",
        "display_name" => "Second Name"
      })

      assert {:ok, %{user: second}} = Auth.callback(org.id, %{"code" => "second"})
      assert second.id == first.id

      identities =
        Repo.all(
          from i in OrgSsoIdentity,
            where: i.org_id == ^org.id and i.provider_subject == "feishu-user-reuse"
        )

      assert length(identities) == 1
      assert hd(identities).mobile == "+10000000003"
    end

    test "does not merge different Feishu subjects that share a mobile number" do
      org = org!()
      sso!(org, %{provider: "feishu", issuer: nil, client_id: "feishu-app"})

      Feishu.Fake.script_identity(%{
        "user_id" => "feishu-subject-a",
        "mobile" => "+10000000004",
        "display_name" => "Subject A"
      })

      assert {:ok, %{user: first}} = Auth.callback(org.id, %{"code" => "first"})

      Feishu.Fake.script_identity(%{
        "user_id" => "feishu-subject-b",
        "mobile" => "+10000000004",
        "display_name" => "Subject B"
      })

      assert {:ok, %{user: second}} = Auth.callback(org.id, %{"code" => "second"})
      assert second.id != first.id

      identities =
        Repo.all(
          from i in OrgSsoIdentity,
            where: i.org_id == ^org.id and i.mobile == "+10000000004",
            order_by: [asc: i.provider_subject]
        )

      assert Enum.map(identities, & &1.provider_subject) == [
               "feishu-subject-a",
               "feishu-subject-b"
             ]
    end

    test "stores Feishu contact email on the SSO identity without matching global users" do
      org = org!()
      sso!(org, %{provider: "feishu", issuer: nil, client_id: "feishu-app"})

      existing =
        %User{}
        |> User.changeset(%{email: "shared@example.test", name: "Existing OIDC User"})
        |> Repo.insert!()

      Feishu.Fake.script_identity(%{
        "user_id" => "feishu-user-email-contact",
        "email" => "Shared@Example.test",
        "mobile" => "+10000000005",
        "display_name" => "Feishu Contact User"
      })

      assert {:ok, %{user: feishu_user}} = Auth.callback(org.id, %{"code" => "feishu-code"})
      assert feishu_user.id != existing.id
      assert feishu_user.email == nil
      assert feishu_user.name == "Feishu Contact User"

      identity =
        Repo.get_by!(OrgSsoIdentity,
          org_id: org.id,
          provider: "feishu",
          provider_subject_type: "user_id",
          provider_subject: "feishu-user-email-contact"
        )

      assert identity.user_id == feishu_user.id
      assert identity.email == "shared@example.test"
      assert identity.mobile == "+10000000005"
    end

    test "rejects Feishu identities from a different configured tenant" do
      org = org!()

      sso!(org, %{
        provider: "feishu",
        issuer: nil,
        client_id: "feishu-app",
        provider_config: %{"tenant_key" => "expected-tenant"}
      })

      Feishu.Fake.script_identity(%{
        "user_id" => "feishu-wrong-tenant",
        "mobile" => "+10000000006",
        "display_name" => "Wrong Tenant",
        "profile" => %{"tenant_key" => "other-tenant"}
      })

      assert {:error, :feishu_tenant_mismatch} =
               Auth.callback(org.id, %{"code" => "feishu-code"})

      assert [event] = Observability.list_events(org.id, domain: "sso")
      assert event.event_type == "sso.login.failed"
      assert event.reason_class == "feishu_tenant_mismatch"
      assert event.evidence["provider"] == "feishu"
      assert event.evidence["stage"] == "callback"
      refute inspect(event) =~ "other-tenant"
      refute inspect(event) =~ "+10000000006"

      refute Repo.get_by(OrgSsoIdentity,
               org_id: org.id,
               provider: "feishu",
               provider_subject: "feishu-wrong-tenant"
             )

      assert [] = Repo.all(from m in OrgMembership, where: m.org_id == ^org.id)
    end

    test "rejects new Feishu users when provisioning policy requires an existing identity" do
      org = org!()

      sso!(org, %{
        provider: "feishu",
        issuer: nil,
        client_id: "feishu-app",
        provider_config: %{"provisioning_policy" => "existing_identity"}
      })

      Feishu.Fake.script_identity(%{
        "user_id" => "feishu-not-linked",
        "mobile" => "+10000000007",
        "display_name" => "Not Linked"
      })

      assert {:error, :feishu_provisioning_policy_rejected} =
               Auth.callback(org.id, %{"code" => "feishu-code"})

      refute Repo.get_by(OrgSsoIdentity,
               org_id: org.id,
               provider: "feishu",
               provider_subject: "feishu-not-linked"
             )

      assert [] = Repo.all(from m in OrgMembership, where: m.org_id == ^org.id)
    end

    test "allows a pre-linked Feishu identity when provisioning policy requires it" do
      org = org!()

      sso!(org, %{
        provider: "feishu",
        issuer: nil,
        client_id: "feishu-app",
        provider_config: %{"provisioning_policy" => "existing_identity"}
      })

      user =
        %User{}
        |> User.changeset(%{name: "Prelinked User", status: "active"})
        |> Repo.insert!()

      %OrgSsoIdentity{}
      |> OrgSsoIdentity.changeset(%{
        org_id: org.id,
        user_id: user.id,
        provider: "feishu",
        provider_subject_type: "user_id",
        provider_subject: "feishu-prelinked",
        mobile: "+10000000008",
        display_name: "Prelinked User"
      })
      |> Repo.insert!()

      Feishu.Fake.script_identity(%{
        "user_id" => "feishu-prelinked",
        "mobile" => "+10000000009",
        "display_name" => "Prelinked Updated"
      })

      assert {:ok, %{user: logged_in}} = Auth.callback(org.id, %{"code" => "feishu-code"})
      assert logged_in.id == user.id

      identity =
        Repo.get_by!(OrgSsoIdentity,
          org_id: org.id,
          provider: "feishu",
          provider_subject: "feishu-prelinked"
        )

      assert identity.user_id == user.id
      assert identity.mobile == "+10000000009"

      membership = Repo.get_by!(OrgMembership, org_id: org.id, user_id: user.id)
      assert membership.role == "member"
    end

    test "rejects Feishu identities with no stable subject" do
      org = org!()
      sso!(org, %{provider: "feishu", issuer: nil, client_id: "feishu-app"})

      Feishu.Fake.script_identity(%{
        "mobile" => "+10000000004",
        "display_name" => "No Stable Subject"
      })

      assert {:error, :missing_provider_subject} =
               Auth.callback(org.id, %{"code" => "feishu-code"})
    end
  end

  describe "callback/3 (Lark identity flow)" do
    test "provisions a user with no email on the Lark subject and audits the membership" do
      org = org!()
      sso!(org, %{provider: "lark", issuer: nil, client_id: "cli_lark"})

      Lark.Fake.script_identity(%{
        "union_id" => "on-lark-first",
        "open_id" => "ou-lark-first",
        "display_name" => "Lark First",
        "profile" => %{"tenant_key" => "lark-tenant"}
      })

      assert {:ok, %{user: user, token: token}} =
               Auth.callback(org.id, %{"code" => "lark-code"}, device: "web")

      assert user.email == nil
      assert user.name == "Lark First"
      assert {:ok, _session} = Sessions.fetch(token)

      identity =
        Repo.get_by!(OrgSsoIdentity,
          org_id: org.id,
          provider: "lark",
          provider_subject_type: "union_id",
          provider_subject: "on-lark-first"
        )

      assert identity.user_id == user.id
      assert identity.provider_profile == %{"tenant_key" => "lark-tenant"}

      membership = Repo.get_by!(OrgMembership, org_id: org.id, user_id: user.id)
      assert membership.role == "member"

      assert [audit] = Observability.list_audit_logs(org.id, action: "org_member.granted")
      assert audit.metadata["provider"] == "lark"
      assert audit.metadata["source"] == "sso_jit"
      refute inspect(audit.metadata) =~ "on-lark-first"
    end

    test "signs the same Lark subject in as the same user and updates the contact data" do
      org = org!()
      sso!(org, %{provider: "lark", issuer: nil, client_id: "cli_lark"})

      Lark.Fake.script_identity(%{"union_id" => "lark-user-reuse", "display_name" => "Reuse"})
      assert {:ok, %{user: first}} = Auth.callback(org.id, %{"code" => "lark-code"})

      Lark.Fake.script_identity(%{
        "union_id" => "lark-user-reuse",
        # A `user_id` that a contact scope adds later is not the key.
        "user_id" => "employee-7",
        "email" => "Reuse@Lark.Test",
        "display_name" => "Reuse Renamed"
      })

      assert {:ok, %{user: second}} = Auth.callback(org.id, %{"code" => "lark-code"})
      assert second.id == first.id
      assert second.email == nil
      assert second.name == "Reuse"

      assert [identity] = Repo.all(from i in OrgSsoIdentity, where: i.org_id == ^org.id)
      assert identity.provider_subject_type == "union_id"
      assert identity.email == "reuse@lark.test"
      assert identity.display_name == "Reuse Renamed"
    end

    test "a Lark identity is not the Feishu identity with the same subject" do
      org = org!()
      sso!(org, %{provider: "lark", issuer: nil, client_id: "cli_lark"})

      feishu_user = %User{} |> User.changeset(%{name: "Feishu Person"}) |> Repo.insert!()

      %OrgSsoIdentity{}
      |> OrgSsoIdentity.changeset(%{
        org_id: org.id,
        user_id: feishu_user.id,
        provider: "feishu",
        provider_subject_type: "user_id",
        provider_subject: "shared-subject"
      })
      |> Repo.insert!()

      Lark.Fake.script_identity(%{
        "union_id" => "shared-subject",
        "display_name" => "Lark Person"
      })

      assert {:ok, %{user: lark_user}} = Auth.callback(org.id, %{"code" => "lark-code"})
      assert lark_user.id != feishu_user.id

      assert Repo.get_by!(OrgSsoIdentity, org_id: org.id, provider: "lark").user_id ==
               lark_user.id
    end

    test "rejects a Lark user of another tenant when the connection is bound to a tenant" do
      org = org!()

      sso!(org, %{
        provider: "lark",
        issuer: nil,
        client_id: "cli_lark",
        provider_config: %{"tenant_key" => "expected-tenant"}
      })

      Lark.Fake.script_identity(%{
        "union_id" => "on-lark-wrong-tenant",
        "mobile" => "+10000000016",
        "profile" => %{"tenant_key" => "other-tenant"}
      })

      assert {:error, :lark_tenant_mismatch} = Auth.callback(org.id, %{"code" => "lark-code"})

      assert [event] = Observability.list_events(org.id, domain: "sso")
      assert event.event_type == "sso.login.failed"
      assert event.reason_class == "lark_tenant_mismatch"
      assert event.evidence["provider"] == "lark"
      refute inspect(event) =~ "other-tenant"
      refute inspect(event) =~ "+10000000016"

      assert [] = Repo.all(from i in OrgSsoIdentity, where: i.org_id == ^org.id)
      assert [] = Repo.all(from m in OrgMembership, where: m.org_id == ^org.id)

      Lark.Fake.script_identity(%{
        "union_id" => "on-lark-right-tenant",
        "profile" => %{"tenant_key" => "expected-tenant"}
      })

      assert {:ok, _session} = Auth.callback(org.id, %{"code" => "lark-code"})
    end

    test "the linked-only policy admits a linked Lark identity and no other" do
      org = org!()

      sso!(org, %{
        provider: "lark",
        issuer: nil,
        client_id: "cli_lark",
        provider_config: %{"provisioning_policy" => "existing_identity"}
      })

      linked = %User{} |> User.changeset(%{name: "Linked"}) |> Repo.insert!()

      %OrgSsoIdentity{}
      |> OrgSsoIdentity.changeset(%{
        org_id: org.id,
        user_id: linked.id,
        provider: "lark",
        provider_subject_type: "union_id",
        provider_subject: "on-lark-linked"
      })
      |> Repo.insert!()

      Lark.Fake.script_identity(%{"union_id" => "on-lark-stranger"})

      assert {:error, :lark_provisioning_policy_rejected} =
               Auth.callback(org.id, %{"code" => "lark-code"})

      refute Repo.get_by(OrgSsoIdentity, org_id: org.id, provider_subject: "on-lark-stranger")

      Lark.Fake.script_identity(%{"union_id" => "on-lark-linked"})
      assert {:ok, %{user: user}} = Auth.callback(org.id, %{"code" => "lark-code"})
      assert user.id == linked.id
    end

    test "rejects a Lark identity with no subject, and a Lark profile on another provider" do
      org = org!()
      conn = sso!(org, %{provider: "lark", issuer: nil, client_id: "cli_lark"})

      Lark.Fake.script_identity(%{"mobile" => "+10000000014", "display_name" => "No Subject"})

      assert {:error, :missing_provider_subject} =
               Auth.callback(org.id, %{"code" => "lark-code"})

      assert {:error, :not_lark_sso_connection} =
               Auth.provision_from_lark_identity(%{conn | provider: "feishu"}, %{
                 "union_id" => "on-lark-any"
               })
    end
  end

  describe "authenticate_session/1" do
    test "resolves an active user from a valid token" do
      user = %User{} |> User.changeset(%{email: "a@b.test"}) |> Repo.insert!()
      {:ok, %{token: token}} = Sessions.create(user)
      assert {:ok, got} = Auth.authenticate_session(token)
      assert got.id == user.id
    end

    test "rejects an unknown token and a suspended user" do
      assert {:error, :unauthenticated} = Auth.authenticate_session("bad")

      user =
        %User{} |> User.changeset(%{email: "susp@b.test", status: "suspended"}) |> Repo.insert!()

      {:ok, %{token: token}} = Sessions.create(user)
      assert {:error, :unauthenticated} = Auth.authenticate_session(token)
    end
  end

  describe "authenticate_api_key/1 + logout/1" do
    test "creates an API key and returns the raw token only once" do
      org = org!()

      assert {:ok, %{token: token, api_key: api_key}} =
               Auth.create_api_key(org.id, %{
                 "name" => "mac-mini",
                 "scopes" => ["runners:write"]
               })

      assert String.starts_with?(token, "bft_")
      assert api_key.name == "mac-mini"
      assert api_key.key_hash == Sessions.hash_token(token)
      assert api_key.scopes == ["runners:write"]
      refute inspect(api_key) =~ token

      assert [%ApiKey{id: id, key_hash: key_hash}] = Auth.list_api_keys(org.id)
      assert id == api_key.id
      assert key_hash == Sessions.hash_token(token)
      refute inspect(Auth.list_api_keys(org.id)) =~ token

      assert {:ok, %{org_id: oid, scopes: ["runners:write"]}} =
               Auth.authenticate_api_key(token)

      assert oid == org.id
    end

    test "revokes an API key by org" do
      org = org!()
      other_org = org!()
      {:ok, %{token: token, api_key: api_key}} = Auth.create_api_key(org.id, %{"name" => "mac"})

      assert {:error, :not_found} = Auth.revoke_api_key(other_org.id, api_key.id)
      assert {:ok, revoked} = Auth.revoke_api_key(org.id, api_key.id)
      assert revoked.revoked_at
      assert {:error, :unauthenticated} = Auth.authenticate_api_key(token)
    end

    test "creates and revokes API key audit without exposing the raw token" do
      org = org!()

      assert {:ok, %{token: token, api_key: api_key}} =
               Auth.create_api_key(
                 org.id,
                 %{
                   "name" => "mac",
                   "scopes" => ["runners:write"]
                 },
                 actor_label: "owner@example.com"
               )

      assert [created] = Observability.list_audit_logs(org.id, action: "api_key.created")
      assert created.resource_id == api_key.id
      assert created.metadata["scopes"] == ["runners:write"]
      refute inspect(created) =~ token
      refute inspect(created) =~ api_key.key_hash

      assert {:ok, _revoked} =
               Auth.revoke_api_key(org.id, api_key.id, actor_label: "owner@example.com")

      assert [revoked] = Observability.list_audit_logs(org.id, action: "api_key.revoked")
      assert revoked.resource_id == api_key.id
      assert revoked.redacted_diff["revoked_at"]["to"]
      refute inspect(revoked) =~ token
      refute inspect(revoked) =~ api_key.key_hash
    end

    test "rotates an active API key and revokes the old token" do
      org = org!()
      other_org = org!()

      assert {:ok, %{token: old_token, api_key: old_key}} =
               Auth.create_api_key(org.id, %{
                 "name" => "mac",
                 "scopes" => ["runners:write"]
               })

      assert {:error, :not_found} = Auth.rotate_api_key(other_org.id, old_key.id)

      assert {:ok, %{token: new_token, api_key: new_key, revoked_api_key: revoked}} =
               Auth.rotate_api_key(
                 org.id,
                 old_key.id,
                 %{"name" => "mac replacement"},
                 actor_label: "owner@example.com",
                 request_id: "req_api_key_rotate"
               )

      assert new_token != old_token
      assert new_key.id != old_key.id
      assert new_key.name == "mac replacement"
      assert new_key.scopes == ["runners:write"]
      assert revoked.id == old_key.id
      assert revoked.revoked_at

      assert {:error, :unauthenticated} = Auth.authenticate_api_key(old_token)

      assert {:ok, %{org_id: org_id, scopes: ["runners:write"]}} =
               Auth.authenticate_api_key(new_token)

      assert org_id == org.id
      refute inspect(Auth.list_api_keys(org.id)) =~ new_token

      assert [rotated] = Observability.list_audit_logs(org.id, action: "api_key.rotated")
      assert rotated.resource_id == new_key.id
      assert rotated.request_id == "req_api_key_rotate"
      assert rotated.metadata["old_key_id"] == old_key.id
      assert rotated.metadata["replacement_key_id"] == new_key.id
      assert rotated.metadata["scopes"] == ["runners:write"]
      assert rotated.metadata["old_key_revoked"] == "true"
      assert rotated.redacted_diff["credential"] == %{"from" => old_key.id, "to" => new_key.id}
      assert rotated.redacted_diff["revoked_at"]["to"]
      refute inspect(rotated) =~ old_token
      refute inspect(rotated) =~ new_token
      refute inspect(rotated) =~ old_key.key_hash
      refute inspect(rotated) =~ new_key.key_hash

      assert {:error, :revoked} = Auth.rotate_api_key(org.id, old_key.id)
    end

    test "resolves an active key to its org and scopes" do
      org = org!()
      raw = "key-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      %ApiKey{}
      |> ApiKey.changeset(%{
        org_id: org.id,
        name: "ci",
        key_hash: Sessions.hash_token(raw),
        scopes: ["projects:read"]
      })
      |> Repo.insert!()

      assert {:ok, %{org_id: oid, scopes: ["projects:read"]}} = Auth.authenticate_api_key(raw)
      assert oid == org.id
    end

    test "rejects unknown and revoked keys" do
      assert {:error, :unauthenticated} = Auth.authenticate_api_key("nope")

      org = org!()
      raw = "rev-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      %ApiKey{}
      |> ApiKey.changeset(%{
        org_id: org.id,
        key_hash: Sessions.hash_token(raw),
        revoked_at: SystemsClock.utc_now()
      })
      |> Repo.insert!()

      assert {:error, :unauthenticated} = Auth.authenticate_api_key(raw)
    end

    test "logout revokes the session" do
      user = %User{} |> User.changeset(%{email: "lo@b.test"}) |> Repo.insert!()
      {:ok, %{token: token}} = Sessions.create(user)
      assert :ok = Auth.logout(token)
      assert {:error, :unauthenticated} = Auth.authenticate_session(token)
    end
  end

  # authenticate_session returns {:ok, %User{}}; align with the bound `user`
  # struct (which may differ in loaded assocs) by comparing ids.
  defp normalize_user({:ok, got}, expected) do
    if got.id == expected.id, do: {:ok, expected}, else: {:ok, got}
  end
end
