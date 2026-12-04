defmodule BridgeForTeamsWeb.Dashboard.BillingUsageAuditControllerTest do
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BillingCore.{Accounts, TeamWorkspacePools}
  alias BridgeForTeams.{Memberships, Observability}

  setup :register_and_log_in_user

  test "pages attributed and historical ledger rows without skipping timestamp ties",
       %{conn: conn, org: org, user: user} do
    at = DateTime.add(SystemsClock.utc_now(), -60)
    project = bare_project_fixture(org, %{name: "Research"})
    member_account = provision_member_account(org, user, at)
    other_org = org_fixture()
    other = user_fixture()
    other_project = bare_project_fixture(other_org)
    other_member_account = provision_member_account(other_org, other, at)

    ledger(org.billing_account_id, "a", at,
      org_id: org.id,
      group_id: project.salix_group_id,
      credits: 3,
      credits_per_usd: 100
    )

    ledger(member_account, "b", at, credits: 5, credits_per_usd: 1_000)
    ledger(org.billing_account_id, "c", at, credits: 6, model: "model-b")
    ledger(other_member_account, "foreign-legacy", at, credits: 500)
    ledger(other_org.billing_account_id, "foreign-new", at, org_id: other_org.id, credits: 600)
    ledger(org.billing_account_id, "foreign-stamped", at, org_id: other_org.id, credits: 700)
    ledger(org.billing_account_id, "old", DateTime.add(at, -31 * 86_400))

    path = ~p"/dashboard/api/v1/orgs/#{org.slug}/billing/usage-audit"

    page = conn |> get(path, %{"limit" => "1"}) |> json_response(200)

    assert %{
             "items" => [
               %{"source_key" => "a", "swarm_name" => "Research", "usd_amount" => "0.03"}
             ],
             "has_more" => true,
             "summary" => summary
           } = page

    assert %{"row_count" => 3, "charged_credits" => 14, "usd_amount" => "0.035006"} =
             summary["total"]

    assert [%{"project_id" => project_id, "charged_credits" => 3}] = summary["by_swarm"]
    assert project_id == project.id
    # Charges that name no member stay in the member breakdown, so it adds up
    # to the total.
    assert [
             %{"member_user_id" => nil, "member_email" => nil, "charged_credits" => 9},
             %{"member_user_id" => user_id, "member_email" => email, "charged_credits" => 5}
           ] = summary["by_member"]

    assert user_id == user.id
    assert email == user.email

    assert Enum.sum(Enum.map(summary["by_member"], & &1["charged_credits"])) ==
             summary["total"]["charged_credits"]

    # No service window: the last 30 days.
    assert page["period_kind"] == "rolling_30d"
    assert page["period_start"] == page["filters"]["from"]
    assert page["period_end"] == page["filters"]["to"]

    assert [
             %{"provider" => "test-provider", "model" => "model-a", "charged_credits" => 8},
             %{"provider" => "test-provider", "model" => "model-b", "charged_credits" => 6}
           ] = summary["by_model"]

    second =
      conn
      |> get(path, %{"limit" => "1", "cursor" => page["next_cursor"]})
      |> json_response(200)

    assert [%{"source_key" => "b", "source" => "team_workspace", "member_name" => name}] =
             second["items"]

    assert name == user.name
    assert second["summary"] == summary
    assert second["filters"] == page["filters"]

    last =
      conn
      |> get(path, %{"limit" => "1", "cursor" => second["next_cursor"]})
      |> json_response(200)

    assert %{"items" => [%{"source_key" => "c"}], "next_cursor" => nil, "has_more" => false} =
             last

    assert %{"items" => [%{"source_key" => "a"}], "summary" => %{"total" => %{"row_count" => 1}}} =
             conn
             |> get(path, %{
               "from" => DateTime.to_iso8601(at),
               "to" => DateTime.to_iso8601(DateTime.add(at, 1, :second)),
               "project_id" => project.id,
               "provider" => "test-provider",
               "model" => "model-a",
               "resource_kind" => "llm",
               "source" => "swarm"
             })
             |> json_response(200)

    assert %{"items" => []} =
             conn |> get(path, %{"to" => DateTime.to_iso8601(at)}) |> json_response(200)

    assert %{"items" => [%{"source_key" => "b"}]} =
             conn
             |> get(path, %{"member_user_id" => user.id, "source" => "team_workspace"})
             |> json_response(200)

    assert %{"items" => [], "summary" => %{"total" => %{"row_count" => 0}}} =
             conn |> get(path, %{"member_user_id" => other.id}) |> json_response(200)

    assert %{"error" => "not_found"} =
             conn |> get(path, %{"project_id" => other_project.id}) |> json_response(404)

    for params <- [
          %{"from" => DateTime.to_iso8601(DateTime.add(at, -91 * 86_400))},
          %{"to" => DateTime.to_iso8601(at), "from" => DateTime.to_iso8601(at)},
          %{"cursor" => "bad-cursor"},
          %{"limit" => "201"}
        ] do
      assert %{"error" => "invalid_filter"} = conn |> get(path, params) |> json_response(400)
    end
  end

  test "defaults to the organization's current service window", %{
    conn: conn,
    org: org,
    user: user
  } do
    now = SystemsClock.utc_now()
    member_account = provision_member_account(org, user, now)
    period_start = DateTime.add(now, -10 * 86_400)
    period_end = DateTime.add(now, 20 * 86_400)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_pool_windows
        (id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at)
      VALUES ($1, $2, $3, 0, $4, $5, $6)
      """,
      [
        "tpw_audit_#{org.id}",
        org.id,
        TeamWorkspacePools.pool_billing_account_id(org.id),
        period_start,
        period_end,
        now
      ]
    )

    ledger(org.billing_account_id, "in-window", DateTime.add(now, -60), org_id: org.id)
    ledger(member_account, "before-window", DateTime.add(period_start, -1))

    path = ~p"/dashboard/api/v1/orgs/#{org.slug}/billing/usage-audit"
    page = conn |> get(path) |> json_response(200)

    assert page["period_kind"] == "billing_period"
    assert {:ok, start_at, 0} = DateTime.from_iso8601(page["period_start"])
    assert {:ok, end_at, 0} = DateTime.from_iso8601(page["period_end"])
    assert DateTime.compare(start_at, period_start) == :eq
    assert DateTime.compare(end_at, period_end) == :eq
    assert [%{"source_key" => "in-window"}] = page["items"]

    # A caller that passes nil for both asks for the default window too.
    assert {:ok, %{period_kind: "billing_period", filters: %{"from" => from}}} =
             BridgeForTeams.BillingAudit.prepare(org, %{"from" => nil, "to" => nil}, "owner")

    assert DateTime.compare(from, period_start) == :eq

    # An explicit range is the caller's.
    explicit =
      conn
      |> get(path, %{"from" => DateTime.to_iso8601(DateTime.add(now, -30 * 86_400))})
      |> json_response(200)

    assert explicit["period_kind"] == "custom"
    assert length(explicit["items"]) == 2
  end

  test "requires the requested organization's owner or admin for both endpoints",
       %{conn: conn, org: org} do
    admin = user_fixture()
    member = user_fixture()
    outsider = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    {:ok, _} = Memberships.put_org_member(org_fixture().id, outsider.id, "owner")

    for path <- [
          ~p"/dashboard/api/v1/orgs/#{org.slug}/billing/usage-audit",
          ~p"/dashboard/api/v1/orgs/#{org.slug}/billing/usage-audit/export"
        ] do
      assert conn |> log_in_user(admin) |> get(path) |> response(200)
      assert conn |> log_in_user(member) |> get(path) |> response(403)
      assert conn |> log_in_user(outsider) |> get(path) |> response(403)
    end
  end

  test "streams all batches as CSV and JSON and records each export",
       %{conn: conn, org: org, user: user} do
    account = org.billing_account_id
    at = DateTime.add(SystemsClock.utc_now(), -60)
    ensure_account(account, org)

    sources = [
      "=1+1",
      "+1",
      "-2",
      "@SUM",
      "   =1",
      " \tstart",
      " \rstart",
      "comma,\"quoted\"\nline"
    ]

    for {source, index} <- Enum.with_index(sources) do
      ledger(account, "formula-#{index}", at, source_key: source)
    end

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO credit_ledger (
        id, billing_account_id, source_key, org_id, resource_kind, provider, sku, pricing_components,
        calculated_credits, charged_credits, grace_credits, balance_after, status, inserted_at
      )
      SELECT 'row-' || seq, $1, 'source-' || seq, $2, 'llm', 'test-provider', 'model-a', '{}',
             1, 1, 0, 0, 'charged', $3
      FROM generate_series(1, 500) AS seq
      """,
      [account, org.id, at]
    )

    path = ~p"/dashboard/api/v1/orgs/#{org.slug}/billing/usage-audit/export"
    csv_conn = conn |> put_req_header("accept", "text/csv") |> get(path)
    assert csv_conn.state == :chunked
    assert ["no-store"] = get_resp_header(csv_conn, "cache-control")
    assert ["100000"] = get_resp_header(csv_conn, "x-billing-usage-export-row-limit")

    assert ["attachment; filename=\"billing-usage.csv\""] =
             get_resp_header(csv_conn, "content-disposition")

    csv = response(csv_conn, 200)

    for source <- Enum.take(sources, 7) do
      assert csv =~ "\"'#{source}\""
    end

    assert csv =~ "\"comma,\"\"quoted\"\"\nline\""
    assert csv =~ "\"source-99\""
    assert length(String.split(csv, "\r\n", trim: true)) == 509

    json_conn = get(conn, path, %{"format" => "json"})
    assert json_conn.state == :chunked

    assert ["attachment; filename=\"billing-usage.json\""] =
             get_resp_header(json_conn, "content-disposition")

    rows = Jason.decode!(response(json_conn, 200))
    assert length(rows) == 508
    assert length(Enum.uniq_by(rows, & &1["id"])) == 508
    assert Enum.map(Enum.take(rows, 8), & &1["source_key"]) == sources
    assert Enum.all?(rows, &(not Map.has_key?(&1, "pricing_components")))

    audits = Observability.list_audit_logs(org.id, action: "billing_usage_audit.exported")
    assert length(audits) == 2
    assert Enum.all?(audits, &(&1.actor_user_id == user.id and &1.result == "ok"))
    assert Enum.sort(Enum.map(audits, & &1.metadata["format"])) == ~w(csv json)
  end

  defp provision_member_account(org, member, at) do
    ensure_account(org.billing_account_id, org)
    assert {:ok, pool} = TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id)
    workspace = "workspace-#{member.id}"
    account = "ba_team_ws_#{workspace}"

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: account,
               pool_billing_account_id: pool.pool_billing_account_id,
               org_id: org.id,
               bft_user_id: member.id,
               comma_user_id: "comma-#{member.id}",
               workspace_id: workspace,
               binding_id: "binding-#{member.id}",
               binding_version: 1,
               at: at
             })

    account
  end

  defp ensure_account(account, org) do
    :ok =
      Accounts.ensure_account(%{
        billing_account_id: account,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org.id
      })
  end

  defp ledger(account, id, at, opts \\ []) do
    credits = Keyword.get(opts, :credits, 1)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO credit_ledger (
        id, billing_account_id, source_key, org_id, group_id, resource_kind, provider, sku,
        pricing_components, credits_per_usd, calculated_credits, charged_credits,
        grace_credits, balance_after, status, inserted_at
      ) VALUES ($1, $2, $3, $4, $5, 'llm', 'test-provider', $6, '{}', $7, $8, $8, 0, 0, 'charged', $9)
      """,
      [
        id,
        account,
        Keyword.get(opts, :source_key, id),
        opts[:org_id],
        opts[:group_id],
        Keyword.get(opts, :model, "model-a"),
        Keyword.get(opts, :credits_per_usd, 1_000_000),
        credits,
        at
      ]
    )
  end
end
