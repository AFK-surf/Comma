defmodule BridgeForTeamsWeb.Dashboard.AuthControllerTest do
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: [
      "Elixir.BridgeForTeams",
      "Elixir.BridgeForTeamsWeb"
    ]

  alias BridgeForTeams.{
    AccountRecovery,
    Accounts,
    Auth,
    Memberships,
    Observability,
    OrgCreationInvites,
    Orgs,
    Repo
  }

  alias BridgeForTeams.Auth.{Feishu, Lark, OIDC}
  alias BridgeForTeams.Auth.Sessions
  alias BridgeForTeams.LoginLinks.Delivery.Fake, as: FakeDelivery
  alias BridgeForTeams.Schema.{OrgMembership, OrgSsoIdentity, User}
  alias BridgeForTeamsWeb.Dashboard.Auth, as: DashAuth

  setup do
    previous = SystemsRuntime.get_env(:bridge_for_teams_web, :public_base_url)
    previous_impersonator = SystemsRuntime.get_env(:bridge_for_teams_web, :impersonator_org_slug)

    on_exit(fn ->
      if previous do
        SystemsRuntime.put_env(:bridge_for_teams_web, :public_base_url, previous)
      else
        SystemsRuntime.delete_env(:bridge_for_teams_web, :public_base_url)
      end

      if previous_impersonator do
        SystemsRuntime.put_env(
          :bridge_for_teams_web,
          :impersonator_org_slug,
          previous_impersonator
        )
      else
        SystemsRuntime.delete_env(:bridge_for_teams_web, :impersonator_org_slug)
      end
    end)
  end

  test "OIDC callback rejects mismatched state", %{conn: conn} do
    org = org_fixture()

    {:ok, _sso} =
      Orgs.upsert_sso_connection(org.id, %{
        "issuer" => "https://idp.test",
        "client_id" => "client-state",
        "client_secret" => "secret",
        "default_role" => "member"
      })

    OIDC.Fake.script_claims(%{
      "sub" => "state-user",
      "email" => "state-user@example.com",
      "email_verified" => true,
      "name" => "State User"
    })

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{
        oidc_org_id: org.id,
        oidc_state: "expected-state",
        oidc_code_verifier: "verifier"
      })
      |> get("/auth/callback", %{"code" => "authcode", "state" => "wrong-state"})

    assert redirected_to(conn) == "/login"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Sign-in failed. Please try again."
    assert is_nil(Plug.Conn.get_session(conn, DashAuth.session_token_key()))
    assert {:error, :not_found} = Accounts.get_user_by_email("state-user@example.com")

    assert [event] = Observability.list_events(org.id, domain: "sso")
    assert event.event_type == "sso.login.failed"
    assert event.reason_class == "invalid_state"
    assert event.evidence["stage"] == "state"
    assert event.evidence["provider"] == "generic_oidc"
    refute inspect(event) =~ "wrong-state"
  end

  test "OIDC callback accepts matching state and creates a dashboard session", %{conn: conn} do
    org = org_fixture()

    {:ok, _sso} =
      Orgs.upsert_sso_connection(org.id, %{
        "issuer" => "https://idp.test",
        "client_id" => "client-state-ok",
        "client_secret" => "secret",
        "default_role" => "member"
      })

    OIDC.Fake.script_claims(%{
      "sub" => "state-ok-user",
      "email" => "state-ok-user@example.com",
      "email_verified" => true,
      "name" => "State OK User"
    })

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{
        oidc_org_id: org.id,
        oidc_state: "expected-state",
        oidc_code_verifier: "verifier"
      })
      |> get("/auth/callback", %{"code" => "authcode", "state" => "expected-state"})

    assert_remember_login_org_page(conn, org)
    assert {:error, :not_found} = Accounts.get_user_by_email("state-ok-user@example.com")

    identity =
      Repo.get_by!(OrgSsoIdentity,
        org_id: org.id,
        provider: "generic_oidc",
        provider_subject_type: "sub",
        provider_subject: "https://idp.test state-ok-user"
      )

    assert identity.email == "state-ok-user@example.com"
    user = Repo.get!(User, identity.user_id)
    assert user.email == nil
    assert {:ok, "member"} = Memberships.org_role(org.id, user.id)

    token = Plug.Conn.get_session(conn, DashAuth.session_token_key())
    assert {:ok, %{user_id: user_id}} = Sessions.fetch(token)
    assert user_id == user.id
  end

  test "invite signup creates org, owner account, and dashboard session", %{conn: conn} do
    {:ok, %{code: code}} =
      OrgCreationInvites.create_invite_code(
        org_name: "Founder Co",
        org_slug: "founder-co"
      )

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> post("/signup", %{
        "signup" => %{
          "invite_code" => code,
          "email" => "founder@example.com",
          "name" => "Founder",
          "org_name" => "Forged Co",
          "org_slug" => "forged-co"
        }
      })

    assert redirected_to(conn) == "/onboarding/team?org=founder-co"
    assert Phoenix.Flash.get(conn.assigns.flash, :info) == "Organization created."

    assert {:ok, user} = Accounts.get_user_by_email("founder@example.com")
    assert {:ok, org} = Orgs.get_org_by_slug("founder-co")
    assert org.name == "Founder Co"
    assert {:error, :not_found} = Orgs.get_org_by_slug("forged-co")
    assert {:ok, "owner"} = Memberships.org_role(org.id, user.id)

    token = Plug.Conn.get_session(conn, DashAuth.session_token_key())
    assert {:ok, %{user_id: user_id}} = Sessions.fetch(token)
    assert user_id == user.id

    assert [invite_audit] =
             Observability.list_audit_logs(org.id,
               action: "org_creation_invite.redeemed"
             )

    assert invite_audit.actor_user_id == user.id
    assert invite_audit.resource_type == "organization"
    assert invite_audit.resource_id == org.id
    assert invite_audit.resource_label == "Founder Co"
    assert invite_audit.result == "ok"
    assert invite_audit.metadata["source"] == "signup"
    refute inspect(invite_audit.metadata) =~ code

    assert [member_audit] =
             Observability.list_audit_logs(org.id,
               action: "org_member.granted",
               resource_type: "org_member"
             )

    assert member_audit.actor_user_id == user.id
    assert member_audit.resource_id == user.id
    assert member_audit.request_id == invite_audit.request_id
  end

  test "invite signup keeps the form public and rejects bad codes", %{conn: conn} do
    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> post("/signup", %{
        "signup" => %{
          "invite_code" => "missing-code",
          "email" => "founder@example.com",
          "org_name" => "Founder Co",
          "org_slug" => "founder-co"
        }
      })

    assert html_response(conn, 200) =~ "Invite code or signup details could not be used."
    assert {:error, :not_found} = Accounts.get_user_by_email("founder@example.com")
    assert {:error, :not_found} = Orgs.get_org_by_slug("founder-co")
  end

  test "recovery link signs into an existing account once", %{conn: conn} do
    user = user_fixture(email: "recover-web@example.com")
    {:ok, %{token: recovery_token}} = AccountRecovery.create_recovery_link(user)

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> get("/auth/recovery", %{"token" => recovery_token})

    assert redirected_to(conn) == "/"
    assert Phoenix.Flash.get(conn.assigns.flash, :info) == "Signed in with recovery link."

    session_token = Plug.Conn.get_session(conn, DashAuth.session_token_key())
    assert {:ok, %{user_id: user_id}} = Sessions.fetch(session_token)
    assert user_id == user.id

    conn =
      Phoenix.ConnTest.build_conn()
      |> Phoenix.ConnTest.init_test_session(%{})
      |> get("/auth/recovery", %{"token" => recovery_token})

    assert redirected_to(conn) == "/login"

    assert Phoenix.Flash.get(conn.assigns.flash, :error) ==
             "Recovery link is invalid, expired, or already used."

    refute Plug.Conn.get_session(conn, DashAuth.session_token_key())
  end

  test "impersonator org admin can switch dashboard session to any user", %{conn: conn} do
    org = org_fixture(slug: "impersonators")
    admin = user_fixture(email: "admin@example.com")
    target = user_fixture(email: "target@example.com")
    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    SystemsRuntime.put_env(:bridge_for_teams_web, :impersonator_org_slug, org.slug)

    conn =
      conn
      |> log_in_user(admin)
      |> post("/impersonate", %{"impersonate" => %{"target" => target.email}})

    assert redirected_to(conn) == "/"
    assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Now impersonating target@example.com"

    token = Plug.Conn.get_session(conn, DashAuth.session_token_key())
    assert {:ok, %{user_id: target_id}} = Sessions.fetch(token)
    assert target_id == target.id

    assert [audit] =
             Observability.list_audit_logs(org.id, action: "user.impersonation.started")

    assert audit.actor_user_id == admin.id
    assert audit.resource_type == "user"
    assert audit.resource_id == target.id
    assert audit.resource_label == "Impersonated user"
    assert audit.result == "ok"
    assert audit.metadata["target_lookup"] == "email"
    assert audit.metadata["target_configured"] in [true, "true"]
    assert audit.metadata["target_found"] in [true, "true"]
    refute inspect(audit) =~ "target@example.com"

    assert [event] = Observability.list_events(org.id, audit_log_id: audit.id)
    assert event.domain == "audit"
    assert event.event_type == "audit.user.impersonation.started"
    assert event.correlation_id == audit.request_id
  end

  test "ordinary member of impersonator org cannot impersonate", %{conn: conn} do
    org = org_fixture(slug: "impersonators")
    member = user_fixture(email: "member@example.com")
    target = user_fixture(email: "target@example.com")
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    SystemsRuntime.put_env(:bridge_for_teams_web, :impersonator_org_slug, org.slug)

    conn =
      conn
      |> log_in_user(member)
      |> post("/impersonate", %{"impersonate" => %{"target" => target.email}})

    assert redirected_to(conn) == "/"

    token = Plug.Conn.get_session(conn, DashAuth.session_token_key())
    assert {:ok, %{user_id: member_id}} = Sessions.fetch(token)
    assert member_id == member.id

    assert [audit] =
             Observability.list_audit_logs(org.id,
               action: "user.impersonation.started",
               result: "denied"
             )

    assert audit.actor_user_id == member.id
    assert audit.resource_type == "user"
    assert audit.resource_label == "Impersonation target"
    assert audit.reason_class == "forbidden"
    assert audit.metadata["surface"] == "impersonation"
    assert audit.metadata["target_lookup"] == "email"
    assert audit.metadata["target_configured"] in [true, "true"]
    refute inspect(audit) =~ "target@example.com"
  end

  test "impersonation route is hidden when no impersonator org is configured", %{conn: conn} do
    SystemsRuntime.delete_env(:bridge_for_teams_web, :impersonator_org_slug)
    user = user_fixture(email: "admin@example.com")

    conn =
      conn
      |> log_in_user(user)
      |> get("/impersonate")

    assert conn.status == 404
  end

  test "OIDC callback returns to a local device-login path after login", %{conn: conn} do
    org = org_with_sso!()
    return_to = "/cli/device-login/ABCDEFGH"

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> post("/auth/start", %{"org_slug" => org.slug, "return_to" => return_to})

    location = redirected_to(conn)
    assert %{"state" => state} = URI.decode_query(URI.parse(location).query)

    conn =
      conn
      |> recycle()
      |> get("/auth/callback", %{"code" => "authcode", "state" => state})

    assert redirected_to(conn) == return_to
    assert get_session(conn, DashAuth.session_token_key())
  end

  test "OIDC callback ignores external return_to values", %{conn: conn} do
    org = org_with_sso!()

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> post("/auth/start", %{
        "org_slug" => org.slug,
        "return_to" => "https://evil.example.com/cli/device-login/ABCDEFGH"
      })

    location = redirected_to(conn)
    assert %{"state" => state} = URI.decode_query(URI.parse(location).query)

    conn =
      conn
      |> recycle()
      |> get("/auth/callback", %{"code" => "authcode", "state" => state})

    assert_remember_login_org_page(conn, org)
    assert get_session(conn, DashAuth.session_token_key())
  end

  test "Feishu callback completes dashboard login for a phone-only user", %{conn: conn} do
    org = org_with_feishu_sso!("feishu-phone-controller")

    Feishu.Fake.script_identity(%{
      "user_id" => "feishu-controller-phone-only",
      "mobile" => "+10000000005",
      "display_name" => "Feishu Phone Controller",
      "profile" => %{"source" => "dashboard-fake"}
    })

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> post("/auth/start", %{"org_slug" => org.slug})

    assert %{"state" => state} = URI.decode_query(URI.parse(redirected_to(conn)).query)

    conn =
      conn
      |> recycle()
      |> get("/auth/callback", %{"code" => "feishu-code", "state" => state})

    assert_remember_login_org_page(conn, org)
    token = get_session(conn, DashAuth.session_token_key())
    assert is_binary(token)

    assert {:ok, user} = Auth.authenticate_session(token)
    assert user.email == nil
    assert user.name == "Feishu Phone Controller"

    identity =
      Repo.get_by!(OrgSsoIdentity,
        org_id: org.id,
        provider: "feishu",
        provider_subject_type: "user_id",
        provider_subject: "feishu-controller-phone-only"
      )

    assert identity.user_id == user.id
    assert identity.email == nil
    assert identity.mobile == "+10000000005"

    membership = Repo.get_by!(OrgMembership, org_id: org.id, user_id: user.id)
    assert membership.role == "member"
  end

  test "Lark sign-in starts from the organization's login page and ends in a session", %{
    conn: conn
  } do
    org = org_fixture()

    {:ok, _sso} =
      Orgs.upsert_sso_connection(org.id, %{
        "provider" => "lark",
        "client_id" => "cli_lark_controller",
        "client_secret" => "secret",
        "default_role" => "admin"
      })

    login = conn |> get("/login", %{"o" => org.slug}) |> html_response(200)
    assert login =~ "Sign in with Lark"
    refute login =~ "Continue with SSO"

    Lark.Fake.script_identity(%{
      "union_id" => "on-lark-controller",
      "open_id" => "ou-lark-controller",
      "display_name" => "Lark Controller",
      "profile" => %{"source" => "dashboard-fake"}
    })

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> post("/auth/start", %{"org_slug" => org.slug})

    location = redirected_to(conn)
    assert location =~ "https://lark.test/oauth/authorize?"
    assert %{"state" => state} = URI.decode_query(URI.parse(location).query)

    conn =
      conn
      |> recycle()
      |> get("/auth/callback", %{"code" => "lark-code", "state" => state})

    assert_remember_login_org_page(conn, org)
    token = get_session(conn, DashAuth.session_token_key())

    assert {:ok, user} = Auth.authenticate_session(token)
    assert user.email == nil
    assert user.name == "Lark Controller"

    identity =
      Repo.get_by!(OrgSsoIdentity,
        org_id: org.id,
        provider: "lark",
        provider_subject_type: "union_id",
        provider_subject: "on-lark-controller"
      )

    assert identity.user_id == user.id
    assert Repo.get_by!(OrgMembership, org_id: org.id, user_id: user.id).role == "admin"
  end

  test "the login page of an organization on another provider keeps the SSO button", %{
    conn: conn
  } do
    org = org_with_feishu_sso!("feishu-login-label")

    login = conn |> get("/login", %{"o" => org.slug}) |> html_response(200)
    assert login =~ "Continue with SSO"
    refute login =~ "Sign in with Lark"
  end

  test "unauthenticated org path redirect carries org slug and return_to to login", %{conn: conn} do
    org = org_fixture(name: "Acme Corp")
    target = "/orgs/#{org.slug}/projects/some-id/connections?section=slack"

    redirect_conn = get(conn, target)
    location = redirected_to(redirect_conn, 302)
    uri = URI.parse(location)

    assert uri.path == "/login"
    assert URI.decode_query(uri.query) == %{"o" => org.slug, "return_to" => target}

    html = redirect_conn |> recycle() |> get(location) |> html_response(200)
    assert html =~ ~s(action="/auth/start")
    assert html =~ org.name
    assert html =~ ~s(type="hidden" name="org_slug" value="#{org.slug}")
    refute Regex.match?(~r/<input[^>]*type="text"[^>]*name="org_slug"/s, html)
  end

  test "SSO org deep link keeps email recovery slugless and delivers workspace links", %{
    conn: conn
  } do
    FakeDelivery.set_listener(self())
    on_exit(fn -> FakeDelivery.set_listener(nil) end)

    org = org_with_sso!()
    user = user_fixture(email: "sso-recover@example.com")
    {:ok, _} = Memberships.put_org_member(org.id, user.id, "member")
    target = "/orgs/#{org.slug}/projects/some-id/connections?section=slack"

    redirect_conn = get(conn, target)
    location = redirected_to(redirect_conn, 302)
    login_html = redirect_conn |> recycle() |> get(location) |> html_response(200)

    assert [_, raw_href] = Regex.run(~r/href="(\/auth\/email[^"]*)"/, login_html)
    email_href = String.replace(raw_href, "&amp;", "&")
    email_uri = URI.parse(email_href)
    assert email_uri.path == "/auth/email"
    assert URI.decode_query(email_uri.query || "") == %{"return_to" => target}

    email_conn = redirect_conn |> recycle() |> get(email_href)
    email_html = html_response(email_conn, 200)
    refute email_html =~ ~s(name="org_slug")

    send_conn =
      email_conn
      |> recycle()
      |> post("/auth/email/send", %{"email" => user.email, "return_to" => target})

    assert redirected_to(send_conn, 302) == email_href

    settle_receive({:workspace_links_delivered, %{email: delivered_email, entries: entries}})
    assert delivered_email == user.email
    assert Enum.any?(entries, &(&1.org_slug == org.slug and &1.kind == :sso))
  end

  test "login page infers org from return_to when o is omitted and respects explicit o", %{
    conn: conn
  } do
    org = org_fixture(name: "Path Org")
    other = org_fixture(name: "Explicit Org")
    return_to = "/orgs/#{org.slug}/projects"

    inferred = conn |> get("/login", %{"return_to" => return_to}) |> html_response(200)
    assert inferred =~ org.name
    assert inferred =~ ~s(type="hidden" name="org_slug" value="#{org.slug}")
    assert inferred =~ ~s(data-disabled="true")

    explicit =
      conn
      |> recycle()
      |> get("/login", %{"o" => other.slug, "return_to" => return_to})
      |> html_response(200)

    assert explicit =~ other.name
    assert explicit =~ ~s(type="hidden" name="org_slug" value="#{other.slug}")
    refute explicit =~ org.name
  end

  test "unknown org path falls back to the standard org slug input", %{conn: conn} do
    redirect_conn = get(conn, "/orgs/no-such-org/projects")
    location = redirected_to(redirect_conn, 302)

    html = redirect_conn |> recycle() |> get(location) |> html_response(200)
    assert html =~ ~s(action="/auth/start")
    assert Regex.match?(~r/<input[^>]*type="text"[^>]*name="org_slug"/s, html)
    refute html =~ ~s(type="hidden" name="org_slug")
    assert html =~ ~s(data-disabled="true")
  end

  test "non-org, invalid UTF-8, and traversal return_to paths do not infer an org slug", %{
    conn: conn
  } do
    for path <- [
          "/orgs",
          "/cli/device-login/ABCDEFGH",
          "https://evil.example.com/orgs/foo",
          "/orgs/%ZZ/projects",
          "/orgs/%FF/projects",
          "/orgs/%2e%2e/projects",
          "/orgs/foo%2Fbar/projects"
        ] do
      assert DashAuth.org_slug_from_return_to(path) == nil
    end

    invalid_utf8_html =
      conn |> get("/login", %{"return_to" => "/orgs/%FF/projects"}) |> html_response(200)

    assert Regex.match?(~r/<input[^>]*type="text"[^>]*name="org_slug"/s, invalid_utf8_html)
    assert invalid_utf8_html =~ ~s(data-disabled="false")

    redirect_conn = conn |> recycle() |> get("/cli/device-login/ABCDEFGH")
    uri = URI.parse(redirected_to(redirect_conn, 302))
    assert uri.path == "/login"
    assert URI.decode_query(uri.query) == %{"return_to" => "/cli/device-login/ABCDEFGH"}
  end

  test "SSO-less org fallback to email login preserves o and return_to on back link", %{
    conn: conn
  } do
    org = org_fixture()
    return_to = "/orgs/#{org.slug}/projects"

    fallback_conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> post("/auth/start", %{"org_slug" => org.slug, "return_to" => return_to})

    fallback_location = redirected_to(fallback_conn, 302)
    fallback_uri = URI.parse(fallback_location)
    assert fallback_uri.path == "/auth/email"
    assert URI.decode_query(fallback_uri.query) == %{"o" => org.slug, "return_to" => return_to}

    html = fallback_conn |> recycle() |> get(fallback_location) |> html_response(200)
    expected_href = "/login?" <> URI.encode_query(%{"o" => org.slug, "return_to" => return_to})
    assert html =~ ~s(href="#{Plug.HTML.html_escape(expected_href)}")
  end

  defp org_with_sso! do
    org = org_fixture()

    {:ok, _sso} =
      Orgs.upsert_sso_connection(org.id, %{
        "issuer" => "https://idp.test",
        "client_id" => "client-state",
        "client_secret" => "secret",
        "default_role" => "member"
      })

    org
  end

  defp assert_remember_login_org_page(conn, org) do
    assert_remember_login_orgs_page(conn, [org])
  end

  defp assert_remember_login_orgs_page(conn, orgs) do
    html = html_response(conn, 200)

    assert html =~ ~s(id="remember-login-orgs")
    assert html =~ ~s(data-storage-key="bridge_for_teams:login_orgs")
    assert html =~ ~s(data-login-orgs=)

    for org <- orgs do
      assert html =~ org.slug
      assert html =~ org.name

      if org.icon do
        assert html =~ org.icon
      end
    end

    assert html =~ "localStorage.setItem"
    assert html =~ "window.location.replace"

    html
  end

  defp org_with_feishu_sso!(client_id) do
    org = org_fixture()

    {:ok, _sso} =
      Orgs.upsert_sso_connection(org.id, %{
        "provider" => "feishu",
        "client_id" => client_id,
        "client_secret" => "secret",
        "default_role" => "member",
        "provider_config" => %{"scope" => "contact:user.base:readonly"}
      })

    org
  end

  describe "SSO session org-scoping invariant (sso_org_id)" do
    test "org A SSO session cannot list, access, approve CLI grants for, or impersonate via org B" do
      org_a = org_fixture()
      org_b = org_fixture()

      {:ok, _sso} =
        Orgs.upsert_sso_connection(org_a.id, %{
          "issuer" => "https://idp-a.example.test",
          "client_id" => "client-a",
          "client_secret" => "secret-a",
          "default_role" => "member"
        })

      # Org A invites victim@corp.test first, then victim logs in via Org A OIDC
      {:ok, user} = Accounts.create_user(%{email: "victim@corp.test", name: "Victim"})
      {:ok, _} = Memberships.put_org_member(org_a.id, user.id, "owner")

      OIDC.Fake.script_claims(%{
        "sub" => "victim-sub-a",
        "email" => "victim@corp.test",
        "email_verified" => true
      })

      callback_conn =
        build_conn()
        |> Phoenix.ConnTest.init_test_session(%{
          oidc_org_id: org_a.id,
          oidc_state: "st-a",
          oidc_code_verifier: "ver-a"
        })
        |> get("/auth/callback", %{"code" => "code-a", "state" => "st-a"})

      sso_token = Plug.Conn.get_session(callback_conn, DashAuth.session_token_key())
      assert {:ok, %{sso_org_id: sso_org_id}} = Sessions.fetch(sso_token)
      assert sso_org_id == org_a.id

      # Later, Org B also invites victim@corp.test as owner
      {:ok, _} = Memberships.put_org_member(org_b.id, user.id, "owner")

      sso_conn =
        build_conn()
        |> Phoenix.ConnTest.init_test_session(%{DashAuth.session_token_key() => sso_token})

      # 1. /dashboard/api/v1/session lists ONLY org_a
      session_body =
        sso_conn
        |> get("/dashboard/api/v1/session")
        |> json_response(200)

      assert Enum.map(session_body["data"]["orgs"], & &1["slug"]) == [org_a.slug]

      # 2. Org A API works, Org B API returns 404 org_not_found
      assert %{"ok" => true} =
               sso_conn
               |> get("/dashboard/api/v1/orgs/#{org_a.slug}/context")
               |> json_response(200)

      assert %{"error" => %{"code" => "org_not_found"}} =
               sso_conn
               |> get("/dashboard/api/v1/orgs/#{org_b.slug}/context")
               |> json_response(404)

      # 3. Org B browser page returns 404
      assert response(sso_conn |> get("/orgs/#{org_b.slug}"), 404)

      # 4. CLI device login approval only lists org_a and refuses granting org_b
      {:ok, %{authorization: device_auth}} =
        BridgeForTeams.CLI.Login.start_device_authorization(%{"client_name" => "cli-test"})

      cli_show =
        sso_conn
        |> get("/dashboard/api/v1/cli/device-login/#{device_auth.user_code}")
        |> json_response(200)

      assert Enum.map(cli_show["data"]["orgs"], & &1["id"]) == [org_a.id]

      assert %{"error" => %{"code" => "forbidden"}} =
               sso_conn
               |> post("/dashboard/api/v1/cli/device-login/#{device_auth.user_code}/approve", %{
                 "org_ids" => [org_b.id]
               })
               |> json_response(403)

      # 5. Impersonation configured for org_b is refused for org_a SSO session
      SystemsRuntime.put_env(:bridge_for_teams_web, :impersonator_org_slug, org_b.slug)
      imp_conn = sso_conn |> get("/impersonate")
      assert redirected_to(imp_conn) == "/"

      # 6. /signup/teams chooser shows only org_a, not org_b
      chooser_html = sso_conn |> get("/signup/teams") |> html_response(200)
      assert chooser_html =~ org_a.slug
      refute chooser_html =~ org_b.slug

      # 7. Non-SSO session (sso_org_id: nil) still sees and accesses both orgs
      {:ok, %{token: non_sso_token}} = Sessions.create(user, device: "email")

      non_sso_conn =
        build_conn()
        |> Phoenix.ConnTest.init_test_session(%{DashAuth.session_token_key() => non_sso_token})

      non_sso_session =
        non_sso_conn
        |> get("/dashboard/api/v1/session")
        |> json_response(200)

      assert Enum.sort(Enum.map(non_sso_session["data"]["orgs"], & &1["slug"])) ==
               Enum.sort([org_a.slug, org_b.slug])

      assert %{"ok" => true} =
               non_sso_conn
               |> get("/dashboard/api/v1/orgs/#{org_b.slug}/context")
               |> json_response(200)
    end
  end
end
