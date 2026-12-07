defmodule CommaWeb.AdminWorkspaceAlwaysOnTest do
  @moduledoc """
  Comma Admin control of a personal (`standard`) Workspace's always-on
  sandboxes end to end: GET/PUT/POST routes, human-admin authorization,
  optimistic revision locking, idempotent receipts, audit trail, and
  emergency workload release.
  """
  use SystemsClock.Case, async: false
  import Plug.Conn
  import Plug.Test

  alias Comma.Admin.AuditEvent
  alias Comma.Data.Workspace
  alias SalixStore.CodingSandboxes

  @opts CommaWeb.Router.init([])
  @ops_token "test-token"
  @admin_origin "http://127.0.0.1:4175"
  @now ~U[2027-01-15 10:00:00Z]
  @day_ms 86_400_000

  setup do
    SystemsClock.manual(epoch: @now)
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    keys = [
      {:comma_web, :api_token},
      {:comma_web, :admin_workspace_seats}
    ]

    previous = Enum.map(keys, fn {app, key} -> {app, key, SystemsRuntime.get_env(app, key)} end)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end

      SystemsClock.reset()
    end)

    SystemsRuntime.put_env(:comma_web, :api_token, @ops_token)

    admin = session!("operator-#{n()}@comma.surf")
    member = session!("lin-#{n()}@example.com")
    workspace = personal_workspace!(member.user)

    %{admin: admin, member: member, workspace: workspace}
  end

  test "an admin reads and sets always-on seats for a personal workspace at a revision; replay returns receipt",
       %{admin: admin, member: member, workspace: workspace} do
    user_id = member.user["id"]
    tenant = workspace.salix_tenant_id
    path = "/v1/comma/admin/users/#{user_id}/workspaces/always-on"

    assert %{
             "user_id" => ^user_id,
             "workspace_id" => workspace_id,
             "salix_tenant_id" => ^tenant,
             "always_on_limit" => 0,
             "always_on_revision" => 0,
             "always_on_max" => 1000,
             "occupied" => 0,
             "estimated_monthly_credits_per_seat" => 85_824_000,
             "workloads" => []
           } = get!(admin, path)

    assert workspace_id == workspace.id

    first = always_on_body(user_id, 1, 0)

    assert %{
             "user_id" => ^user_id,
             "workspace_id" => ^workspace_id,
             "always_on_limit" => 1,
             "always_on_revision" => 1,
             "previous_limit" => 0,
             "command_id" => command_id
           } =
             applied =
             put!(
               admin,
               "/v1/comma/admin/users/#{user_id}/workspaces/always-on-limit",
               first,
               200
             )

    assert %{"always_on_limit" => 3, "always_on_revision" => 2} =
             put!(
               admin,
               "/v1/comma/admin/users/#{user_id}/workspaces/always-on-limit",
               always_on_body(user_id, 3, 1),
               200
             )

    # Replaying the first idempotency key returns its receipt and does not overwrite limit 3.
    assert put!(admin, "/v1/comma/admin/users/#{user_id}/workspaces/always-on-limit", first, 200) ==
             applied

    assert %{"limit" => 3, "revision" => 2} = CodingSandboxes.always_on_limit(tenant)

    assert %AuditEvent{
             action: "set_workspace_always_on_limit",
             outcome: "succeeded",
             target_type: "user_workspace",
             target_id: ^user_id,
             reason: "Personal pilot",
             evidence: %{
               "before" => %{"limit" => 0, "revision" => 0},
               "after" => %{"limit" => 1, "revision" => 1}
             }
           } = Comma.Repo.get!(AuditEvent, command_id)

    # Stale revision is rejected with 409 and current state.
    assert %{
             "error" => "revision_conflict",
             "always_on_limit" => 3,
             "always_on_revision" => 2
           } =
             put!(
               admin,
               "/v1/comma/admin/users/#{user_id}/workspaces/always-on-limit",
               always_on_body(user_id, 5, 1),
               409
             )
  end

  test "lists active always-on workloads and releases a workload lease with audit event; refuses cross-tenant release",
       %{admin: admin, member: member, workspace: workspace} do
    user_id = member.user["id"]
    tenant = workspace.salix_tenant_id
    group = workspace.salix_group_id

    {:ok, _} = CodingSandboxes.put_always_on_limit(tenant, 2)

    {:ok, workload} =
      CodingSandboxes.create(%{
        tenant_id: tenant,
        group_id: group,
        conversation_id: "cnv_#{n()}",
        workspace: "comma:#{group}",
        agent_id: "agt_worker"
      })

    workload_id = workload.id

    {:ok, _} =
      CodingSandboxes.update(workload_id, fn w ->
        {:ok, Map.merge(w.spec, %{"state" => "ready", "ready_at" => now_ms() - 60_000})}
      end)

    {:ok, _} =
      CodingSandboxes.grant_keepalive(tenant, workload_id, fn w ->
        {:ok, Map.put(w.spec, "keepalive_until", now_ms() + 7 * @day_ms)}
      end)

    assert %{
             "always_on_limit" => 2,
             "occupied" => 1,
             "workloads" => [%{"workload_id" => ^workload_id, "state" => "ready"}]
           } = get!(admin, "/v1/comma/admin/users/#{user_id}/workspaces/always-on")

    release_body = %{
      "reason" => "Emergency stop",
      "idempotency_key" => "release-#{n()}",
      "confirmation" => "RELEASE #{workload_id}"
    }

    assert %{
             "command_id" => command_id,
             "user_id" => ^user_id,
             "workload_id" => ^workload_id,
             "released" => 1
           } =
             post!(
               admin,
               "/v1/comma/admin/users/#{user_id}/workspaces/always-on/#{workload_id}/release",
               release_body,
               200
             )

    assert %AuditEvent{
             action: "release_workspace_always_on_sandbox",
             outcome: "succeeded",
             target_type: "user_workspace",
             target_id: ^user_id,
             evidence: %{"after" => %{"released" => 1}}
           } = Comma.Repo.get!(AuditEvent, command_id)

    assert %{"occupied" => 0, "workloads" => []} =
             get!(admin, "/v1/comma/admin/users/#{user_id}/workspaces/always-on")

    # Unknown workload returns 404.
    assert %{"error" => "not_found"} =
             post!(
               admin,
               "/v1/comma/admin/users/#{user_id}/workspaces/always-on/wkl_other_tenant/release",
               %{
                 "reason" => "Wrong tenant",
                 "idempotency_key" => "release-missing-#{n()}",
                 "confirmation" => "RELEASE wkl_other_tenant"
               },
               404
             )
  end

  test "ops bearer and non-admin users are forbidden on GET/PUT/POST; guest returns 503 and unknown user 404",
       %{admin: admin, member: member} do
    user_id = member.user["id"]
    limit_body = Jason.encode!(always_on_body(user_id, 1, 0))

    release_body =
      Jason.encode!(%{
        "reason" => "Stop",
        "idempotency_key" => "rel-#{n()}",
        "confirmation" => "RELEASE wkl_1"
      })

    # Ops bearer gets 403 on GET, PUT, and POST.
    for {method, path, body} <- [
          {:get, "/v1/comma/admin/users/#{user_id}/workspaces/always-on", nil},
          {:put, "/v1/comma/admin/users/#{user_id}/workspaces/always-on-limit", limit_body},
          {:post, "/v1/comma/admin/users/#{user_id}/workspaces/always-on/wkl_1/release",
           release_body}
        ] do
      conn =
        if(body,
          do: conn(method, path, body) |> put_req_header("content-type", "application/json"),
          else: conn(method, path)
        )
        |> put_req_header("authorization", "Bearer #{@ops_token}")
        |> CommaWeb.Router.call(@opts)

      assert conn.status == 403
    end

    # Non-admin user gets 403 on GET, PUT, and POST.
    for {method, path, body} <- [
          {:get, "/v1/comma/admin/users/#{user_id}/workspaces/always-on", nil},
          {:put, "/v1/comma/admin/users/#{user_id}/workspaces/always-on-limit", limit_body},
          {:post, "/v1/comma/admin/users/#{user_id}/workspaces/always-on/wkl_1/release",
           release_body}
        ] do
      conn =
        if(body,
          do: conn(method, path, body) |> put_req_header("content-type", "application/json"),
          else: conn(method, path)
        )
        |> cookie(member)
        |> CommaWeb.Router.call(@opts)

      assert conn.status == 403
    end

    # Guest user has no standard workspace -> 503 (:workspace_unavailable).
    guest = session!("guest-#{n()}@example.com")
    _guest_ws = workspace_of_kind!(guest.user, "guest")

    conn =
      conn(:get, "/v1/comma/admin/users/#{guest.user["id"]}/workspaces/always-on")
      |> cookie(admin)
      |> CommaWeb.Router.call(@opts)

    assert conn.status == 503

    # Unknown user -> 404.
    conn =
      conn(:get, "/v1/comma/admin/users/usr_missing_#{n()}/workspaces/always-on")
      |> cookie(admin)
      |> CommaWeb.Router.call(@opts)

    assert conn.status == 404
  end

  defp always_on_body(user_id, limit, expected_revision) do
    %{
      "limit" => limit,
      "expected_revision" => expected_revision,
      "reason" => "Personal pilot",
      "idempotency_key" => "ws-always-on-#{n()}",
      "confirmation" => "WORKSPACE-ALWAYS-ON #{user_id} #{limit}"
    }
  end

  defp session!(email) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => email, "name" => "Test User"})
    {:ok, created} = Comma.Accounts.create_session(user["id"], [])
    %{user: user, token: created["token"], session_id: created["id"]}
  end

  defp cookie(conn, %{token: token, session_id: session_id}) do
    conn
    |> put_req_header("cookie", "#{CommaWeb.SessionCookie.cookie_name()}=#{token}")
    |> put_req_header("origin", @admin_origin)
    |> put_req_header("x-comma-session-transport", "cookie")
    |> put_req_header("x-comma-session-lifecycle-version", "1")
    |> put_req_header("x-comma-expected-auth-session-id", session_id)
  end

  defp personal_workspace!(user), do: workspace_of_kind!(user, "standard")

  defp workspace_of_kind!(user, kind) do
    id = "wks_#{n()}"
    tenant = "tnt_#{n()}"
    group = "grp_#{n()}"

    attrs = %{
      id: id,
      owner_user_id: user["id"],
      salix_tenant_id: tenant,
      salix_group_id: group,
      group_generation: "gen_1",
      salix_router_agent_id: "agt_r_#{n()}",
      salix_worker_agent_id: if(kind == "guest", do: nil, else: "agt_w_#{n()}"),
      kind: kind,
      billing_owner_id: "bo_#{n()}",
      name: "Workspace #{n()}",
      status: "active"
    }

    {:ok, ws} = %Workspace{} |> Workspace.changeset(attrs) |> Comma.Repo.insert()
    ws
  end

  defp get!(session, path) do
    conn =
      conn(:get, path)
      |> cookie(session)
      |> CommaWeb.Router.call(@opts)

    assert conn.status == 200, "GET #{path} returned #{conn.status}: #{conn.resp_body}"
    Jason.decode!(conn.resp_body)
  end

  defp put!(session, path, body, expected_status) do
    conn =
      conn(:put, path, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> cookie(session)
      |> CommaWeb.Router.call(@opts)

    assert conn.status == expected_status,
           "PUT #{path} returned #{conn.status}: #{conn.resp_body}"

    Jason.decode!(conn.resp_body)
  end

  defp post!(session, path, body, expected_status) do
    conn =
      conn(:post, path, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> cookie(session)
      |> CommaWeb.Router.call(@opts)

    assert conn.status == expected_status,
           "POST #{path} returned #{conn.status}: #{conn.resp_body}"

    Jason.decode!(conn.resp_body)
  end

  defp now_ms, do: SystemsClock.system_time(:millisecond)
  defp n, do: SystemsRuntime.Proc.unique_integer([:positive])
end
