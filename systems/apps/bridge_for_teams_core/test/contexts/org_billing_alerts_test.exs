defmodule BridgeForTeams.OrgBillingAlertsTest do
  use BridgeForTeams.DataCase, async: false

  alias BillingCore.{OrgBillingControls, TeamWorkspacePools}
  alias BridgeForTeams.{Accounts, Memberships, OrgBillingAlerts, Orgs, Projects, TestBandit}

  @at ~U[2026-12-17 14:00:00Z]

  defmodule IM do
    def daily_brief_post(request) do
      Agent.update(BridgeForTeams.OrgBillingAlertsTest, &[request | &1])

      if request.provider == "lark" and request.card["header"]["title"]["content"] =~ "80%" do
        {:error, {:upstream, "private provider failure"}}
      else
        {:ok, %{message_id: "m-test"}}
      end
    end
  end

  defmodule Postmark do
    import Plug.Conn

    def init(opts), do: opts

    def call(%{method: "POST", request_path: "/email"} = conn, _opts) do
      {:ok, body, conn} = read_body(conn)
      token = get_req_header(conn, "x-postmark-server-token")

      Agent.update(
        BridgeForTeams.OrgBillingAlertsTest,
        &[Map.put(Jason.decode!(body), "test_token", token) | &1]
      )

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, ~s({"ErrorCode":0,"MessageID":"email-test"}))
    end
  end

  setup do
    start_supervised!(%{
      id: __MODULE__,
      start: {Agent, :start_link, [fn -> [] end, [name: __MODULE__]]}
    })

    %{url: url} = TestBandit.start_supervised!(plug: Postmark, ip: {127, 0, 0, 1})
    configure(:salix_store, :postmark_base_url, url)
    configure(:bridge_for_teams_core, :teams_postmark_server_token, "test-teams-token")
    configure(:bridge_for_teams_core, :teams_from_email, "billing@example.com")

    {:ok, org} =
      Orgs.create_org(%{name: "Example", slug: "billing-alerts"}, billing_tier: :self_serve)

    {:ok, _} = TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id)

    for {role, email} <- [
          {"owner", "owner@example.com"},
          {"admin", "lin@example.com"},
          {"member", "member@example.com"}
        ] do
      {:ok, user} = Accounts.create_user(%{email: email, name: role})
      {:ok, _} = Memberships.put_org_member(org.id, user.id, role)
    end

    {:ok, project} = Projects.create_project(org.id, %{name: "Finance"})
    configure(:bridge_for_teams_core, :salix_client, IM)

    assert {:ok, _} =
             OrgBillingControls.update(org.id, %{
               "daily_spend_cap_credits" => 100_000_000,
               "monthly_spend_cap_credits" => 200_000_000,
               "alert_channels" => %{"slack" => true, "feishu" => true, "lark" => true},
               "alert_targets" => %{
                 "slack_channel_id" => "CSLACK",
                 "feishu_chat_id" => "oc_feishu",
                 "lark_chat_id" => "oc_lark",
                 "slack_connect_id" => "imc_slack",
                 "feishu_connect_id" => "imc_feishu",
                 "lark_connect_id" => "imc_lark",
                 "extra_emails" => ["ops@example.com", "lin@example.com"]
               }
             })

    %{org: org, project: project}
  end

  test "concurrent evaluations send each crossed limit once on each channel", %{
    org: org,
    project: project
  } do
    payload = %{org_id: org.id, metered_at: @at}
    assert :ok = OrgBillingAlerts.evaluate_after_charge(payload)
    assert [] = requests()

    ledger(org, "first", 50_000_000)
    assert :ok = OrgBillingAlerts.evaluate_after_charge(payload)
    assert length(requests()) == 4

    # The amounts are said in US dollars, as the console says them.
    assert Enum.any?(requests(), fn
             %{provider: "slack", text: text} ->
               text == "Your organization used $50 of $100 for 2026-12-17 UTC."

             _ ->
               false
           end)

    ledger(org, "second", 30_000_000)

    results =
      SystemsClock.async_stream(
        1..8,
        fn _ ->
          OrgBillingAlerts.evaluate_after_charge(payload)
        end
      )

    assert Enum.to_list(results) == List.duplicate({:ok, :ok}, 8)

    assert length(requests()) == 8

    ledger(org, "third", 20_000_000)
    assert :ok = OrgBillingAlerts.evaluate_after_charge(payload)
    assert :ok = OrgBillingAlerts.evaluate_after_charge(payload)

    # Three daily warnings plus the daily cutoff and the first monthly warning.
    assert length(requests()) == 20
    assert {:ok, %{recent_alerts: alerts}} = OrgBillingControls.status(org.id)
    assert length(alerts) == 20

    assert Enum.frequencies_by(alerts, & &1["alert_kind"]) == %{
             "daily_threshold" => 12,
             "daily_cap_exceeded" => 4,
             "monthly_threshold" => 4
           }

    assert [%{"channel" => "lark", "threshold_pct" => 80, "error" => "provider_rejected"}] =
             Enum.filter(alerts, &(&1["status"] == "failed"))

    assert Enum.count(requests(), &Map.has_key?(&1, "To")) == 5

    assert Enum.any?(requests(), fn
             %{"To" => to, "Subject" => subject, "test_token" => ["test-teams-token"]} ->
               Enum.sort(String.split(to, ",")) ==
                 ~w(lin@example.com ops@example.com owner@example.com) and
                 subject =~ "50%"

             _ ->
               false
           end)

    for {provider, channel, connect_id} <- [
          {"slack", "CSLACK", "imc_slack"},
          {"feishu", "oc_feishu", "imc_feishu"},
          {"lark", "oc_lark", "imc_lark"}
        ] do
      posts = Enum.filter(requests(), &(&1[:provider] == provider))
      assert length(posts) == 5

      assert Enum.all?(posts, fn request ->
               request.tenant_id == org.salix_tenant_id and
                 request.group_id == project.salix_group_id and
                 request.channel_id == channel and request.connect_id == connect_id
             end)

      for post <- posts do
        if provider == "slack" do
          assert %{blocks: [_header, _body], text: "Your organization used " <> _} = post
        else
          assert %{card: %{"header" => _, "elements" => [%{"tag" => "markdown"}]}} = post
        end
      end
    end
  end

  test "alert amounts read in US dollars, cents only where not whole" do
    assert OrgBillingAlerts.usd(500_000_000) == "$500"
    assert OrgBillingAlerts.usd(12_500_000) == "$12.50"
    assert OrgBillingAlerts.usd(1_234_000_000) == "$1,234"
    assert OrgBillingAlerts.usd(5_000) == "$0.01"
    assert OrgBillingAlerts.usd(0) == "$0"
  end

  test "auto top-up failures reuse channel deduplication without exposing payment errors", %{
    org: org
  } do
    assert {:ok, _} =
             OrgBillingControls.update(org.id, %{
               "daily_spend_cap_credits" => nil,
               "monthly_spend_cap_credits" => nil
             })

    assert :ok = OrgBillingAlerts.notify_auto_topup_failed(org.id, %{private: "payment failure"})
    assert :ok = OrgBillingAlerts.notify_auto_topup_failed(org.id, %{private: "another failure"})
    assert length(requests()) == 4

    assert {:ok, %{recent_alerts: alerts}} = OrgBillingControls.status(org.id)
    assert Enum.sort(Enum.map(alerts, & &1["channel"])) == ~w(email feishu lark slack)

    assert Enum.all?(alerts, fn row ->
             row["alert_kind"] == "auto_topup_failed" and row["status"] == "sent"
           end)

    refute Enum.any?(requests(), &(inspect(&1) =~ "payment failure"))
  end

  test "auto top-up post-commit callback records an alert receipt", %{org: org} do
    configure(
      :bridge_for_teams_core,
      :org_auto_topup_failure_hook,
      {OrgBillingAlerts, :notify_auto_topup_failed}
    )

    assert :ok =
             BridgeForTeams.OrgAutoTopupWorker.after_commit(%{org_id: org.id, code: "declined"})

    assert {:ok, %{recent_alerts: alerts}} = OrgBillingControls.status(org.id)

    assert %{"channel" => "email", "alert_kind" => "auto_topup_failed", "status" => "sent"} =
             Enum.find(alerts, &(&1["channel"] == "email"))
  end

  defp configure(app, key, value) do
    original = SystemsRuntime.get_env(app, key)
    SystemsRuntime.put_env(app, key, value)

    on_exit(fn ->
      if is_nil(original),
        do: SystemsRuntime.delete_env(app, key),
        else: SystemsRuntime.put_env(app, key, original)
    end)
  end

  defp requests, do: Agent.get(__MODULE__, & &1)

  defp ledger(org, source_key, credits) do
    BillingCore.Repo.query!(
      """
      INSERT INTO credit_ledger (
        id, billing_account_id, source_key, org_id, resource_kind, provider, sku,
        pricing_components, calculated_credits, charged_credits, grace_credits,
        balance_after, status, inserted_at
      ) VALUES ($1, $2, $1, $3, 'llm', 'example', 'model', '{}', $4, $4, 0, 0, 'charged', $5)
      """,
      [source_key, org.billing_account_id, org.id, credits, @at]
    )
  end
end
