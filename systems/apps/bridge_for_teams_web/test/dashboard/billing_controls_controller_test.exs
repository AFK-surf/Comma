defmodule BridgeForTeamsWeb.Dashboard.BillingControlsControllerTest do
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BillingCore.OrgBillingControls
  alias BridgeForTeams.{Memberships, Observability}

  setup :register_and_log_in_user

  setup %{org: org} do
    %{path: ~p"/dashboard/api/v1/orgs/#{org.slug}/billing/controls"}
  end

  test "GET leaves a new org without a pool and PATCH creates one with audit", %{
    conn: conn,
    org: org,
    path: path
  } do
    assert {:error, :not_found} = OrgBillingControls.get(org.id)

    assert %{
             "daily_spend_cap_credits" => nil,
             "monthly_spend_cap_credits" => nil,
             "daily_used_credits" => 0,
             "monthly_used_credits" => 0,
             "alert_thresholds_pct" => [50, 80, 100],
             "alert_channels" => %{
               "email" => true,
               "slack" => false,
               "feishu" => false,
               "lark" => false
             },
             "alert_targets" => targets,
             "recent_alerts" => []
           } = conn |> get(path) |> json_response(200)

    assert targets == %{}
    assert {:error, :not_found} = OrgBillingControls.get(org.id)

    admin = user_fixture(%{email: "lin@example.com"})
    assert {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    admin_conn = log_in_user(conn, admin)

    assert %{
             "daily_spend_cap_credits" => 500,
             "monthly_spend_cap_credits" => 3_000,
             "alert_thresholds_pct" => [50, 100],
             "alert_channels" => %{
               "email" => true,
               "slack" => false,
               "feishu" => true,
               "lark" => true
             },
             "alert_targets" => %{"extra_emails" => ["ops@example.com"]}
           } =
             admin_conn
             |> patch(path, %{
               "daily_spend_cap_credits" => 500,
               "monthly_spend_cap_credits" => 3_000,
               "alert_thresholds_pct" => [100, 50, 100],
               "alert_channels" => %{"feishu" => true, "lark" => true},
               "alert_targets" => %{"extra_emails" => ["ops@example.com"]}
             })
             |> json_response(200)

    assert [audit] = Observability.list_audit_logs(org.id, action: "billing_controls.updated")
    assert audit.actor_user_id == admin.id
    assert "daily_spend_cap_credits" in audit.metadata["fields"]

    assert {:ok, %{daily_spend_cap_credits: 500, monthly_spend_cap_credits: 3_000}} =
             OrgBillingControls.get(org.id)

    assert %{"daily_spend_cap_credits" => nil, "monthly_spend_cap_credits" => 3_000} =
             conn |> patch(path, %{"daily_spend_cap_credits" => nil}) |> json_response(200)
  end

  test "members and other organizations cannot access billing controls", %{
    conn: conn,
    org: org,
    path: path
  } do
    member = user_fixture()
    assert {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    %{user: outsider} = org_with_owner_fixture()

    for {user, status} <- [{member, 403}, {outsider, 404}] do
      session = log_in_user(conn, user)
      assert session |> get(path) |> response(status)
      assert session |> patch(path, %{"daily_spend_cap_credits" => 1}) |> response(status)
    end

    assert %{"daily_spend_cap_credits" => nil} = conn |> get(path) |> json_response(200)
  end

  test "invalid inputs leave controls and audit history intact", %{
    conn: conn,
    org: org,
    path: path
  } do
    for {field, value} <- [
          {"daily_spend_cap_credits", 0},
          {"monthly_spend_cap_credits", 9_223_372_036_854_775_808},
          {"alert_thresholds_pct", [0, 101]},
          {"alert_thresholds_pct", Enum.to_list(1..11)},
          {"alert_channels", %{"sms" => true}},
          {"alert_channels", %{"lark" => "true"}},
          {"alert_targets", %{"extra_emails" => ["lin@example.com,other@example.com"]}}
        ] do
      assert %{"error" => "invalid_field", "field" => ^field} =
               conn |> patch(path, %{field => value}) |> json_response(400)
    end

    assert %{"alert_thresholds_pct" => [50, 80, 100], "daily_spend_cap_credits" => nil} =
             conn |> get(path) |> json_response(200)

    assert {:error, :not_found} = OrgBillingControls.get(org.id)
    assert [] = Observability.list_audit_logs(org.id, action: "billing_controls.updated")
  end
end
