defmodule BridgeForTeamsWeb.DashboardAPIGroupCoverageTest do
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BridgeForTeams.{Accounts, Memberships, Observability}
  alias SalixIM.ChatPresence
  alias SalixStore.{CasRecord, Ids, Keys, Repo}

  defmodule UnavailableSalix do
    def group_coverage(_tenant, _operation, _args), do: {:error, :unavailable}
  end

  setup :register_and_log_in_user

  setup %{org: org} do
    tenant = org.salix_tenant_id
    assert {:ok, _} = CasRecord.ensure(Keys.ctl_tenant(tenant), fn -> %{"product" => "cft"} end)

    on_exit(fn ->
      Repo.query!("DELETE FROM im_chat_presence WHERE tenant_id = $1", [tenant])
      Repo.query!("DELETE FROM im_chat_presence_connects WHERE tenant_id = $1", [tenant])
    end)

    :ok
  end

  test "summary deduplicates visible Swarms and detail access requires admin grants",
       %{org: org, conn: owner_conn} do
    visible = project(org, "Engineering")
    hidden = project(org, "Finance")
    archived = project(org, "Archived")

    BridgeForTeams.Repo.update!(
      Ecto.Changeset.change(archived, archived_at: SystemsClock.utc_now())
    )

    engineering = fixture_connect(org, visible)
    finance = fixture_connect(org, hidden)
    retired = fixture_connect(org, archived)

    observe(engineering, "C_shared", "private-engineering", "internal")
    observe(finance, "C_shared", "private-finance", "external")
    observe(finance, "C_finance", "private-finance-only", "internal")
    observe(retired, "C_archived", "private-archive", "external")

    owner = data(owner_conn, org, "/overview")
    assert owner["group_coverage"]["scope"] == "org"
    assert owner["group_coverage"]["exact_total"] == nil
    assert owner["group_coverage"]["actual_total_upper_bound"] == nil
    assert owner["group_coverage"]["observed_range"] == %{"min" => 2, "max" => 2}

    owner_rows = data(owner_conn, org, "/group-coverage/chats")["items"]
    assert Enum.map(owner_rows, & &1["overlap_count"]) |> Enum.sort() == [1, 2]
    refute Jason.encode!(owner_rows) =~ "private-"

    selected = data(owner_conn, org, "/group-coverage/chats?project=#{visible.id}")
    assert selected["summary"]["observed_range"] == %{"min" => 1, "max" => 1}
    assert selected["summary"]["buckets"]["internal"] == 1
    assert [%{"projects" => swarms, "overlap_count" => 2}] = selected["items"]
    assert Enum.map(swarms, & &1["name"]) == ["Engineering", "Finance"]

    member = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    {:ok, _} = Memberships.put_project_member(visible.id, member.id, "user")
    member_conn = log_in_user(build_conn(), member)
    limited = data(member_conn, org, "/overview")
    assert limited["group_coverage"]["scope"] == "accessible_swarms"
    assert limited["group_coverage"]["observed_range"] == %{"min" => 1, "max" => 1}
    refute data(member_conn, org, "/context")["capabilities"]["group_coverage"]
    assert get(member_conn, api_url(org, "/group-coverage/chats")) |> json_response(403)
    assert post(member_conn, api_url(org, "/group-coverage/refresh")) |> json_response(403)

    {:ok, _} = Memberships.put_project_member(visible.id, member.id, "admin")
    {:ok, _} = Memberships.put_project_member(hidden.id, member.id, "user")
    assert data(member_conn, org, "/context")["capabilities"]["group_coverage"]

    assert %{
             "items" => [
               %{
                 "name" => nil,
                 "boundary" => "internal",
                 "overlap_count" => 1,
                 "projects" => [%{"name" => "Engineering"}]
               } = row
             ],
             "projects" => [%{"name" => "Engineering"}]
           } = data(member_conn, org, "/group-coverage/chats?provider=slack&boundary=internal")

    assert Enum.sort(Map.keys(row)) == ~w(boundary name overlap_count projects provider)

    assert get(member_conn, api_url(org, "/group-coverage/chats?project=#{hidden.id}"))
           |> json_response(403)

    assert post(member_conn, api_url(org, "/group-coverage/refresh")) |> json_response(403)

    assert %{"observed_range" => %{"min" => 1, "max" => 1}} =
             data(member_conn, org, "/projects/#{visible.id}/overview")["group_coverage"]
  end

  test "Feishu and Lark group names appear to authorized admins without leaking unauthorized swarms",
       %{org: org, conn: owner_conn} do
    key = :group_coverage_dashboard_names_since
    since = SystemsRuntime.get_env(:salix_im, key)
    SystemsRuntime.put_env(:salix_im, key, nil)
    on_exit(fn -> SystemsRuntime.put_env(:salix_im, key, since) end)

    visible = project(org, "Support")
    hidden = project(org, "Executive")

    lark = fixture_lark_suite_connect(org, visible, "lark")
    feishu = fixture_lark_suite_connect(org, visible, "feishu")
    secret = fixture_lark_suite_connect(org, hidden, "lark")

    observe_lark_suite(lark, "oc_lark_visible", "Acme Support Group", "internal")
    observe_lark_suite(feishu, "oc_feishu_visible", "Feishu Ops Group", "external")
    observe_lark_suite(secret, "oc_lark_hidden", "Secret Board Room", "internal")

    owner_items = data(owner_conn, org, "/group-coverage/chats")["items"]
    owner_names = owner_items |> Enum.map(& &1["name"]) |> Enum.sort()
    assert owner_names == ["Acme Support Group", "Feishu Ops Group", "Secret Board Room"]
    refute Jason.encode!(owner_items) =~ "oc_"

    swarm_admin = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, swarm_admin.id, "member")
    {:ok, _} = Memberships.put_project_member(visible.id, swarm_admin.id, "admin")
    swarm_admin_conn = log_in_user(build_conn(), swarm_admin)

    scoped_items = data(swarm_admin_conn, org, "/group-coverage/chats")["items"]
    scoped_names = scoped_items |> Enum.map(& &1["name"]) |> Enum.sort()
    assert scoped_names == ["Acme Support Group", "Feishu Ops Group"]
    refute Jason.encode!(scoped_items) =~ "Secret Board Room"
    refute Jason.encode!(scoped_items) =~ "oc_"
  end

  test "org owner and admin share one refresh cooldown and audit",
       %{org: org, user: owner, conn: owner_conn} do
    project = project(org, "Engineering")
    connect = fixture_connect(org, project)
    assert :ok = ChatPresence.register_connect(connect)
    completed_at = DateTime.to_naive(SystemsClock.utc_now())
    due_tomorrow = NaiveDateTime.add(completed_at, 1, :day)

    {:ok, scope} = ChatPresence.cft_scope(connect)
    other = Map.put(scope, "connect_id", Ids.new_connect_id())

    assert :ok =
             SalixStore.IMChatPresence.register(
               other,
               "complete",
               NaiveDateTime.add(completed_at, -1, :day)
             )

    # Seed this installation's snapshot without taking work from the shared lease queue.
    assert %{num_rows: 1} =
             Repo.query!(
               """
               UPDATE im_chat_presence_connects
               SET last_complete_at = $2, last_complete_started_at = $2,
                   org_boundary_trusted = true, due_at = $3
               WHERE tenant_id = $4 AND connect_id = $1
               """,
               [connect["connect_id"], completed_at, due_tomorrow, org.salix_tenant_id]
             )

    admin = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    admin_conn = log_in_user(build_conn(), admin)
    assert data(admin_conn, org, "/group-coverage/chats")["summary"]["exact_total"] == 0

    route = api_url(org, "/group-coverage/refresh")

    assert %{"data" => %{"queued" => 1, "retry_after_seconds" => 60}} =
             post(owner_conn, route) |> json_response(202)

    assert %{
             "error" => %{
               "code" => "refresh_cooldown",
               "details" => %{"retry_after_seconds" => 60}
             }
           } =
             post(admin_conn, route) |> json_response(429)

    assert [[due_at]] =
             Repo.query!("SELECT due_at FROM im_chat_presence_connects WHERE connect_id = $1", [
               connect["connect_id"]
             ]).rows

    assert NaiveDateTime.compare(due_at, due_tomorrow) == :lt

    assert [%{actor_user_id: actor} = audit] = refresh_audits(org)
    assert actor == owner.id

    audit
    |> Ecto.Changeset.change(created_at: DateTime.add(SystemsClock.utc_now(), -60, :second))
    |> BridgeForTeams.Repo.update!()

    assert %{"data" => %{"queued" => 1}} = post(admin_conn, route) |> json_response(202)

    assert refresh_audits(org) |> Enum.map(& &1.actor_user_id) |> Enum.sort() ==
             Enum.sort([owner.id, admin.id])
  end

  test "an unavailable refresh records failure and allows another attempt",
       %{conn: conn, org: org, user: user} do
    route = api_url(org, "/group-coverage/refresh")
    assert {:ok, _} = Accounts.update_locale(user, "zh_Hans")

    with_unavailable_salix(fn ->
      assert %{
               "error" => %{
                 "code" => "refresh_unavailable",
                 "message" => "暂时无法刷新覆盖数据。",
                 "details" => %{}
               }
             } = post(conn, route) |> json_response(503)
    end)

    assert [%{result: "failed"}] = refresh_audits(org)
    assert %{"data" => %{"retry_after_seconds" => 60}} = post(conn, route) |> json_response(202)
    assert Enum.sort(Enum.map(refresh_audits(org), & &1.result)) == ["failed", "ok"]
  end

  test "both overviews return null coverage when Salix is unavailable", %{conn: conn, org: org} do
    with_unavailable_salix(fn ->
      project = project(org, "Engineering")
      assert %{"group_coverage" => nil, "project_count" => 1} = data(conn, org, "/overview")

      assert %{"group_coverage" => nil, "project" => %{"name" => "Engineering"}} =
               data(conn, org, "/projects/#{project.id}/overview")
    end)
  end

  defp with_unavailable_salix(fun) do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, UnavailableSalix)

    try do
      fun.()
    after
      if previous,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
    end
  end

  defp refresh_audits(org),
    do: Observability.list_audit_logs(org.id, action: "group_coverage.refresh_requested")

  defp api_url(org, path), do: "/dashboard/api/v1/orgs/#{org.slug}#{path}"

  defp data(conn, org, endpoint) do
    assert %{"data" => data} = conn |> get(api_url(org, endpoint)) |> json_response(200)
    data
  end

  defp project(org, name) do
    project = bare_project_fixture(org, %{name: name})

    assert {:ok, _} =
             CasRecord.create(Keys.ctl_group(project.salix_group_id), %{
               "tenant_id" => org.salix_tenant_id,
               "group_id" => project.salix_group_id,
               "router_conversation_id" => "fixture"
             })

    project
  end

  defp fixture_connect(org, project) do
    id = Ids.new_connect_id()

    record = %{
      "tenant_id" => org.salix_tenant_id,
      "group_id" => project.salix_group_id,
      "connect_id" => id,
      "provider" => "slack",
      "connect_generation" => "current",
      "oauth_completed_at" => 1,
      "workspace_id" => "T_FIXTURE",
      "bot_token" => "fixture",
      "member_scope" => "organization"
    }

    assert {:ok, _} = CasRecord.create(Keys.ctl_im_connect(project.salix_group_id, id), record)
    record
  end

  defp fixture_lark_suite_connect(org, project, provider) do
    id = Ids.new_connect_id()

    record = %{
      "tenant_id" => org.salix_tenant_id,
      "group_id" => project.salix_group_id,
      "connect_id" => id,
      "provider" => provider,
      "status" => "connected",
      "connect_generation" => "current",
      "app_id" => "cli_#{id}",
      "tenant_key" => "tenant_fixture",
      "member_scope" => "organization"
    }

    assert {:ok, _} = CasRecord.create(Keys.ctl_im_connect(project.salix_group_id, id), record)
    record
  end

  defp observe_lark_suite(connect, id, name, boundary) do
    {:ok, scope} = ChatPresence.cft_scope(connect)

    assert :ok =
             ChatPresence.observe(
               scope,
               %{
                 "chat_id" => id,
                 "dedupe_key" => "#{connect["provider"]}:#{connect["tenant_key"]}:#{id}",
                 "dedupe_scope" => "provider_tenant",
                 "name" => name,
                 "observed_boundary" => boundary,
                 "boundary_basis" => "platform_flag_org_connect"
               },
               SystemsClock.system_time(:microsecond)
             )
  end

  defp observe(connect, id, name, boundary) do
    {:ok, scope} = ChatPresence.cft_scope(connect)

    assert :ok =
             ChatPresence.observe(
               scope,
               %{
                 "chat_id" => id,
                 "dedupe_key" => "slack:shared:#{id}",
                 "dedupe_scope" => "global",
                 "name" => name,
                 "observed_boundary" => boundary,
                 "boundary_basis" => "platform_flag_external"
               },
               SystemsClock.system_time(:microsecond)
             )
  end
end
