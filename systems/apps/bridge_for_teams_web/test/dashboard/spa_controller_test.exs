defmodule BridgeForTeamsWeb.Dashboard.SPAControllerTest do
  use BridgeForTeamsWeb.DashboardCase, async: false

  test "anonymous visitors are sent to the login page", %{conn: conn} do
    assert conn |> get(~p"/") |> redirected_to() =~ "/login"
  end

  describe "signed-in users" do
    setup :register_and_log_in_user

    test "the dashboard pages serve the React app with the CSRF token",
         %{conn: conn, org: org} do
      project = bare_project_fixture(org)

      for path <- [
            ~p"/",
            ~p"/orgs",
            ~p"/orgs/#{org.slug}",
            ~p"/orgs/#{org.slug}/projects",
            ~p"/orgs/#{org.slug}/projects/#{project.id}",
            ~p"/orgs/#{org.slug}/projects/#{project.id}/plugins",
            ~p"/orgs/#{org.slug}/projects/#{project.id}/plugins/linear",
            ~p"/orgs/#{org.slug}/projects/#{project.id}/skills",
            ~p"/orgs/#{org.slug}/projects/#{project.id}/connections",
            ~p"/orgs/#{org.slug}/projects/#{project.id}/integrations",
            ~p"/orgs/#{org.slug}/projects/#{project.id}/tasks/cnv1_task",
            ~p"/orgs/#{org.slug}/plugins",
            ~p"/orgs/#{org.slug}/meetings",
            ~p"/orgs/#{org.slug}/meetings/past",
            ~p"/orgs/#{org.slug}/meetings/settings",
            ~p"/orgs/#{org.slug}/daily-brief",
            ~p"/orgs/#{org.slug}/data-policy",
            ~p"/orgs/#{org.slug}/operations",
            ~p"/orgs/#{org.slug}/operations/events",
            ~p"/orgs/#{org.slug}/members",
            ~p"/orgs/#{org.slug}/fin",
            ~p"/orgs/#{org.slug}/settings",
            ~p"/orgs/#{org.slug}/settings/models",
            ~p"/orgs/#{org.slug}/settings/models/templates",
            ~p"/orgs/#{org.slug}/settings/subscriptions",
            ~p"/orgs/#{org.slug}/settings/sso",
            ~p"/orgs/#{org.slug}/settings/integrations",
            ~p"/orgs/#{org.slug}/settings/oauth",
            ~p"/orgs/#{org.slug}/settings/composio",
            ~p"/orgs/#{org.slug}/settings/signal",
            ~p"/orgs/#{org.slug}/settings/feishu",
            ~p"/cli/device-login",
            ~p"/cli/device-login/ABCD2345"
          ] do
        html = conn |> get(path) |> html_response(200)

        assert html =~ ~s(<div id="root"></div>)
        assert html =~ ~s(<meta name="csrf-token" content=")
        assert html =~ ~s(<meta name="bft-locale" content="en" />)
      end
    end

    test "escapes the flash message", %{conn: conn} do
      html =
        conn
        |> init_test_session(%{"phoenix_flash" => %{"info" => ~s(Agent Swarm "<b>" archived.)}})
        |> get(~p"/")
        |> html_response(200)

      assert html =~
               ~s(<meta name="bft-flash" data-kind="info" content="Agent Swarm &quot;&lt;b&gt;&quot; archived." />)
    end
  end

  test "users who have not finished onboarding are sent there first", %{conn: conn} do
    %{org: org, user: user} = org_with_owner_fixture()
    project = bare_project_fixture(org)
    conn = log_in_user(conn, user, onboarded: false)

    assert conn |> get(~p"/") |> redirected_to() == "/onboarding"
    assert conn |> get(~p"/orgs/#{org.slug}") |> redirected_to() == "/onboarding?org=#{org.slug}"

    html =
      conn
      |> get(~p"/orgs/#{org.slug}/projects/#{project.id}/stillfail")
      |> html_response(200)

    assert html =~ ~s(<div id="root"></div>)
  end

  describe "invite-created org owners who have not finished onboarding" do
    test "redirect / and /orgs/:org paths back to /onboarding/team?org=<slug> until completed", %{
      conn: conn
    } do
      %{user: user, org: org} = redeem_invite_owner_fixture()
      conn = log_in_user(conn, user, onboarded: false)
      expected = "/onboarding/team?org=#{org.slug}"

      assert conn |> get(~p"/") |> redirected_to() == expected
      assert conn |> get(~p"/orgs/#{org.slug}") |> redirected_to() == expected
      assert conn |> get(~p"/orgs/#{org.slug}/settings") |> redirected_to() == expected

      complete_onboarding(user)

      assert conn |> get(~p"/") |> html_response(200) =~ ~s(<div id="root"></div>)
      assert conn |> get(~p"/orgs/#{org.slug}") |> html_response(200) =~ ~s(<div id="root"></div>)
    end

    test "do not cross-redirect when visiting another non-invite org", %{conn: conn} do
      %{user: user, org: invite_org} = redeem_invite_owner_fixture()
      other_org = org_fixture()
      {:ok, _} = BridgeForTeams.Memberships.put_org_member(other_org.id, user.id, "owner")
      conn = log_in_user(conn, user, onboarded: false)

      assert conn |> get(~p"/orgs/#{other_org.slug}") |> redirected_to() ==
               "/onboarding?org=#{other_org.slug}"

      assert conn |> get(~p"/orgs/#{invite_org.slug}") |> redirected_to() ==
               "/onboarding/team?org=#{invite_org.slug}"
    end

    test "fall back to personal onboarding when demoted or removed from the invite org", %{
      conn: conn
    } do
      %{user: user, org: org} = redeem_invite_owner_fixture()
      co_owner = user_fixture()
      {:ok, _} = BridgeForTeams.Memberships.put_org_member(org.id, co_owner.id, "owner")
      {:ok, _} = BridgeForTeams.Memberships.put_org_member(org.id, user.id, "member")

      conn = log_in_user(conn, user, onboarded: false)

      assert conn |> get(~p"/") |> redirected_to() == "/onboarding"

      assert conn |> get(~p"/orgs/#{org.slug}") |> redirected_to() ==
               "/onboarding?org=#{org.slug}"

      :ok = BridgeForTeams.Memberships.remove_org_member(org.id, user.id)

      assert conn |> get(~p"/") |> redirected_to() == "/onboarding"

      assert conn |> get(~p"/orgs/#{org.slug}") |> redirected_to() ==
               "/onboarding?org=#{org.slug}"
    end

    test "do not leak another invite org slug under an SSO session scoped to another org", %{
      conn: conn
    } do
      %{user: user, org: org_a} = redeem_invite_owner_fixture()
      org_b = org_fixture()
      {:ok, _} = BridgeForTeams.Memberships.put_org_member(org_b.id, user.id, "owner")

      sso_b_conn = log_in_sso_user(conn, user, org_b)

      root_location = sso_b_conn |> get(~p"/") |> redirected_to()
      assert root_location == "/onboarding"
      refute root_location =~ org_a.slug

      query_location = sso_b_conn |> get("/?org=#{org_a.slug}") |> redirected_to()
      assert query_location == "/onboarding"
      refute query_location =~ org_a.slug

      sso_a_conn = log_in_sso_user(conn, user, org_a)

      assert sso_a_conn |> get(~p"/") |> redirected_to() ==
               "/onboarding/team?org=#{org_a.slug}"
    end

    test "follow renamed org slugs and do not match a separate org reusing the old slug", %{
      conn: conn
    } do
      %{user: user, org: org} = redeem_invite_owner_fixture()
      old_slug = org.slug
      new_slug = "renamed-#{SystemsRuntime.Proc.unique_integer([:positive, :monotonic])}"
      {:ok, _renamed} = BridgeForTeams.Orgs.update_org(org, %{"slug" => new_slug})

      conn = log_in_user(conn, user, onboarded: false)

      assert conn |> get(~p"/") |> redirected_to() == "/onboarding/team?org=#{new_slug}"

      assert conn |> get(~p"/orgs/#{new_slug}") |> redirected_to() ==
               "/onboarding/team?org=#{new_slug}"

      assert conn |> get(~p"/orgs/#{old_slug}") |> redirected_to() ==
               "/onboarding?org=#{old_slug}"

      reused_org = org_fixture(%{name: "Reused Org", slug: old_slug})
      {:ok, _} = BridgeForTeams.Memberships.put_org_member(reused_org.id, user.id, "owner")

      assert conn |> get(~p"/orgs/#{old_slug}") |> redirected_to() ==
               "/onboarding?org=#{old_slug}"

      assert conn |> get(~p"/") |> redirected_to() == "/onboarding/team?org=#{new_slug}"
    end

    test "handle root /?org= queries and keep POST /onboarding/restart on /onboarding", %{
      conn: conn
    } do
      %{user: user, org: invite_org} = redeem_invite_owner_fixture()
      other_org = org_fixture()
      {:ok, _} = BridgeForTeams.Memberships.put_org_member(other_org.id, user.id, "owner")
      conn = log_in_user(conn, user, onboarded: false)

      assert conn |> get("/?org=#{invite_org.slug}") |> redirected_to() ==
               "/onboarding/team?org=#{invite_org.slug}"

      assert conn |> get("/?org=#{other_org.slug}") |> redirected_to() ==
               "/onboarding?org=#{other_org.slug}"

      assert conn |> post(~p"/onboarding/restart") |> redirected_to() == "/onboarding"
    end
  end

  defp log_in_sso_user(conn, user, org) do
    {:ok, %{token: token}} = BridgeForTeams.Auth.Sessions.create(user, sso_org_id: org.id)

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(BridgeForTeamsWeb.Dashboard.Auth.session_token_key(), token)
  end

  defp redeem_invite_owner_fixture do
    suffix = SystemsRuntime.Proc.unique_integer([:positive, :monotonic])
    slug = "invite-org-#{suffix}"

    {:ok, %{code: code}} =
      BridgeForTeams.OrgCreationInvites.create_invite_code(
        org_name: "Invite Org #{suffix}",
        org_slug: slug
      )

    {:ok, redeemed} =
      BridgeForTeams.OrgCreationInvites.redeem_invite_code(code, %{
        email: "invite-owner-#{suffix}@example.com",
        name: "Invite Owner"
      })

    redeemed
  end
end
