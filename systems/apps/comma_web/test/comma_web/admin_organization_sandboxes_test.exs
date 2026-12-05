defmodule CommaWeb.AdminOrganizationSandboxesTest do
  @moduledoc """
  Comma Admin control of an Organization's sandboxes end to end: the HTTP
  routes, the real `:erpc` CFT port into BridgeForTeams, billing, and the
  Salix always-on seats of the org's quota tenant. Nothing is stubbed.
  """
  use SystemsClock.Case, async: false
  import Ecto.Query
  import Plug.Conn
  import Plug.Test

  alias BridgeForTeams.Orgs
  alias Comma.Admin.AuditEvent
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
    bft_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BridgeForTeams.Repo, shared: true)

    keys = [
      {:comma_core, :cft_bridge_mod},
      {:comma_web, :api_token},
      {:comma_web, :admin_org_seats},
      {:comma_web, :admin_org_sandbox_limit}
    ]

    previous = Enum.map(keys, fn {app, key} -> {app, key, SystemsRuntime.get_env(app, key)} end)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(bft_owner)
      # The other CommaWeb suites use BridgeForTeams.Repo in the Sandbox's :auto mode.
      Ecto.Adapters.SQL.Sandbox.mode(BridgeForTeams.Repo, :auto)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end

      SystemsClock.reset()
    end)

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, Comma.Ports.CftBridge.Erpc)
    SystemsRuntime.put_env(:comma_web, :api_token, @ops_token)

    {:ok, org} = Orgs.create_org(%{name: "Acme Robotics", slug: "acme-robotics-#{n()}"})

    %{
      admin: session!("operator-#{n()}@comma.surf"),
      member: session!("lin-#{n()}@example.com"),
      org: org
    }
  end

  test "an admin reads and sets the always-on seats at a revision; a replayed key never writes again",
       %{admin: admin, org: org} do
    path = "/v1/comma/admin/organizations/#{org.id}/sandboxes"

    assert %{
             "org_id" => org_id,
             "salix_tenant_id" => tenant,
             "legacy_unlimited" => true,
             "always_on_limit" => 0,
             "always_on_revision" => 0,
             "always_on_max" => 1000,
             "occupied" => 0,
             "max_sandboxes_override" => nil,
             "max_sandboxes_ceiling" => 100,
             "estimated_monthly_credits_per_seat" => 85_824_000,
             "workloads" => []
           } = get!(admin, path)

    assert org_id == org.id
    assert tenant == org.salix_tenant_id

    first = always_on(org, 2, 0)

    assert %{
             "always_on_limit" => 2,
             "always_on_revision" => 1,
             "previous_limit" => 0,
             "command_id" => command_id
           } = applied = put!(admin, "#{path}/always-on-limit", first, 200)

    # A later change by another key.
    assert %{"always_on_limit" => 5, "always_on_revision" => 2} =
             put!(admin, "#{path}/always-on-limit", always_on(org, 5, 1), 200)

    # The first key again answers its own receipt and leaves the later change.
    assert put!(admin, "#{path}/always-on-limit", first, 200) == applied
    assert %{"limit" => 5, "revision" => 2} = CodingSandboxes.always_on_limit(tenant)

    assert %AuditEvent{
             outcome: "succeeded",
             target_type: "organization",
             reason: "Acme Robotics pilot",
             evidence: %{
               "before" => %{"limit" => 0, "revision" => 0},
               "after" => %{"limit" => 2, "revision" => 1}
             }
           } = Comma.Repo.get!(AuditEvent, command_id)

    # A write that read an older revision is refused with the current one.
    assert %{
             "error" => "revision_conflict",
             "always_on_limit" => 5,
             "always_on_revision" => 2
           } = put!(admin, "#{path}/always-on-limit", always_on(org, 9, 1), 409)

    assert %{"error" => "invalid_admin_confirmation"} =
             put!(
               admin,
               "#{path}/always-on-limit",
               %{always_on(org, 3, 2) | "confirmation" => "ALWAYS-ON #{org.id} 4"},
               400
             )

    assert %{"error" => "invalid_limit"} =
             put!(admin, "#{path}/always-on-limit", always_on(org, 1001, 2), 422)

    assert %{"error" => "invalid_expected_revision"} =
             put!(
               admin,
               "#{path}/always-on-limit",
               Map.delete(always_on(org, 3, 2), "expected_revision"),
               422
             )

    assert %{"limit" => 5, "revision" => 2} = CodingSandboxes.always_on_limit(tenant)

    assert ["failed", "rejected", "rejected", "rejected"] =
             from(e in AuditEvent,
               where:
                 e.action == "set_org_always_on_limit" and e.target_id == ^org.id and
                   e.outcome != "succeeded",
               order_by: [asc: e.created_at, asc: e.outcome],
               select: e.outcome
             )
             |> Comma.Repo.all()
             |> Enum.sort()
  end

  # Each write below commits in Salix and then loses its answer. Another
  # change lands before its key runs again after the audit lease: the retry
  # answers the first write's receipt, the audit event succeeds, and the later
  # change stays.

  test "a lost always-on seats write answers its own receipt and never undoes a later write",
       %{admin: admin, org: org} do
    path = "/v1/comma/admin/organizations/#{org.id}/sandboxes/always-on-limit"
    lost = always_on(org, 2, 0)

    assert %{"error" => "sandboxes_unavailable"} =
             losing_answer(fn -> put!(admin, path, lost, 503) end)

    assert %AuditEvent{id: command_id, outcome: "started"} = audit_event!(lost)
    assert %{"error" => "admin_command_in_progress"} = put!(admin, path, lost, 409)
    assert %{"always_on_limit" => 7} = put!(admin, path, always_on(org, 7, 1), 200)
    SystemsClock.advance(121_000)

    assert %{
             "command_id" => ^command_id,
             "always_on_limit" => 2,
             "always_on_revision" => 1,
             "previous_limit" => 0
           } = put!(admin, path, lost, 200)

    assert %AuditEvent{
             outcome: "succeeded",
             evidence: %{
               "before" => %{"limit" => 0, "revision" => 0},
               "after" => %{"limit" => 2, "revision" => 1}
             }
           } = audit_event!(lost)

    assert %{"limit" => 7, "revision" => 2} =
             CodingSandboxes.always_on_limit(org.salix_tenant_id)
  end

  test "a lost live sandbox limit answers its own receipt and never undoes a later write",
       %{admin: admin, org: org} do
    path = "/v1/comma/admin/organizations/#{org.id}/sandboxes/max-sandboxes"
    lost = max_sandboxes(org, 9)

    losing_answer(fn -> put!(admin, path, lost, 503) end)
    assert %{"max_sandboxes_override" => 20} = put!(admin, path, max_sandboxes(org, 20), 200)
    SystemsClock.advance(121_000)

    assert %{"max_sandboxes_override" => 9, "previous_override" => nil} =
             put!(admin, path, lost, 200)

    assert %AuditEvent{
             outcome: "succeeded",
             evidence: %{"before" => %{"override" => nil}, "after" => %{"override" => 9}}
           } = audit_event!(lost)

    assert SalixWeb.L4ES.max_sandboxes(org.salix_tenant_id) == 20
  end

  test "a lost release answers its own receipt and never releases a lease granted after it",
       %{admin: admin, org: org} do
    tenant = org.salix_tenant_id
    {:ok, _} = CodingSandboxes.put_always_on_limit(tenant, 1)
    leased = leased!(tenant)
    path = "/v1/comma/admin/organizations/#{org.id}/sandboxes/always-on/#{leased.id}/release"
    lost = release(leased.id)

    losing_answer(fn -> post!(admin, path, lost, 503) end)
    assert %{"occupied" => 0} = CodingSandboxes.always_on_usage(tenant)

    # The member keeps the sandbox on again.
    {:ok, _} = lease!(tenant, leased.id)
    SystemsClock.advance(121_000)

    assert %{"released" => 1, "workload_id" => id} = post!(admin, path, lost, 200)
    assert id == leased.id
    assert %AuditEvent{outcome: "succeeded"} = audit_event!(lost)
    assert %{"occupied" => 1} = CodingSandboxes.always_on_usage(tenant)
  end

  test "the seats in use show no Task content, and a release frees only the org's own sandbox",
       %{admin: admin, org: org} do
    {:ok, other} = Orgs.create_org(%{name: "Beta Labs", slug: "beta-labs-#{n()}"})
    tenant = org.salix_tenant_id
    {:ok, _} = CodingSandboxes.put_always_on_limit(tenant, 2)
    {:ok, _} = CodingSandboxes.put_always_on_limit(other.salix_tenant_id, 1)
    leased = leased!(tenant)
    elsewhere = leased!(other.salix_tenant_id)
    path = "/v1/comma/admin/organizations/#{org.id}/sandboxes"

    assert %{"occupied" => 1, "workloads" => [workload]} = get!(admin, path)

    assert Map.keys(workload) |> Enum.sort() ==
             ~w(group_id keepalive_until kind started_at state task_count workload_id)

    assert %{"workload_id" => id, "kind" => "coding_sandbox", "state" => "ready"} = workload
    assert id == leased.id

    # Another org's sandbox is not this org's to release.
    assert %{"error" => "not_found"} =
             post!(admin, "#{path}/always-on/#{elsewhere.id}/release", release(elsewhere.id), 404)

    assert %{"occupied" => 1} = CodingSandboxes.always_on_usage(other.salix_tenant_id)

    assert %{"error" => "invalid_admin_confirmation"} =
             post!(
               admin,
               "#{path}/always-on/#{leased.id}/release",
               %{release(leased.id) | "confirmation" => "RELEASE #{elsewhere.id}"},
               400
             )

    body = release(leased.id)

    assert %{"released" => 1, "workload_id" => ^id} =
             released = post!(admin, "#{path}/always-on/#{leased.id}/release", body, 200)

    assert %{"occupied" => 0, "workloads" => []} = get!(admin, path)
    assert post!(admin, "#{path}/always-on/#{leased.id}/release", body, 200) == released

    # Another release of the org's own sandbox finds no lease left.
    assert %{"released" => 0} =
             post!(admin, "#{path}/always-on/#{leased.id}/release", release(leased.id), 200)
  end

  test "an admin sets the live sandbox limit or puts the default back", %{admin: admin, org: org} do
    path = "/v1/comma/admin/organizations/#{org.id}/sandboxes/max-sandboxes"
    tenant = org.salix_tenant_id

    assert %{"max_sandboxes" => 8, "max_sandboxes_override" => 8, "previous_override" => nil} =
             put!(admin, path, max_sandboxes(org, 8), 200)

    assert SalixWeb.L4ES.max_sandboxes(tenant) == 8

    assert %{"error" => "invalid_limit"} = put!(admin, path, max_sandboxes(org, 101), 422)
    assert %{"error" => "invalid_limit"} = put!(admin, path, max_sandboxes(org, 0), 422)

    assert %{"max_sandboxes_override" => nil, "previous_override" => 8} =
             put!(admin, path, max_sandboxes(org, nil), 200)

    assert {:ok, %{"override" => nil}} = SalixWeb.L4ES.sandbox_limit(tenant)
  end

  test "only a human Comma admin reads or writes an org's sandboxes",
       %{member: member, org: org} do
    path = "/v1/comma/admin/organizations/#{org.id}/sandboxes"

    assert %{"error" => "forbidden"} = ops(:get, path, nil, 403)

    assert %{"error" => "forbidden"} =
             ops(:put, "#{path}/always-on-limit", always_on(org, 1, 0), 403)

    assert %{"error" => "forbidden"} =
             ops(:put, "#{path}/max-sandboxes", max_sandboxes(org, 4), 403)

    assert %{"error" => "forbidden"} =
             ops(:post, "#{path}/always-on/wl_x/release", release("wl_x"), 403)

    get!(member, path, 403)
    put!(member, "#{path}/always-on-limit", always_on(org, 1, 0), 403)
    assert %{"limit" => 0, "revision" => 0} = CodingSandboxes.always_on_limit(org.salix_tenant_id)
  end

  # ---- helpers ----

  defmodule LostAckSeats do
    @moduledoc "Commits the always-on seats or a release in Salix, then loses the answer."
    alias SalixWeb.CodingSandboxes.Keepalive

    def put_limit(tenant, limit, opts) do
      {:ok, _} = Keepalive.put_limit(tenant, limit, opts)
      raise DBConnection.ConnectionError, "connection lost after commit"
    end

    def release_workload(tenant, workload_id, opts) do
      {:ok, _} = Keepalive.release_workload(tenant, workload_id, opts)
      raise DBConnection.ConnectionError, "connection lost after commit"
    end
  end

  defmodule LostAckSandboxLimit do
    @moduledoc "Commits the live sandbox limit in Salix, then loses the answer."
    def put_sandbox_limit(tenant, max, opts) do
      {:ok, _} = SalixWeb.L4ES.put_sandbox_limit(tenant, max, opts)
      raise DBConnection.ConnectionError, "connection lost after commit"
    end
  end

  # Runs `request` with Salix losing each write's answer after it commits.
  defp losing_answer(request) do
    SystemsRuntime.put_env(:comma_web, :admin_org_seats, __MODULE__.LostAckSeats)
    SystemsRuntime.put_env(:comma_web, :admin_org_sandbox_limit, __MODULE__.LostAckSandboxLimit)

    try do
      request.()
    after
      SystemsRuntime.delete_env(:comma_web, :admin_org_seats)
      SystemsRuntime.delete_env(:comma_web, :admin_org_sandbox_limit)
    end
  end

  defp audit_event!(%{"idempotency_key" => key}),
    do: Comma.Repo.one!(from(e in AuditEvent, where: e.idempotency_key == ^key))

  defp always_on(org, limit, expected_revision) do
    command("ALWAYS-ON #{org.id} #{limit}")
    |> Map.merge(%{"limit" => limit, "expected_revision" => expected_revision})
  end

  defp max_sandboxes(org, limit) do
    command("MAX-SANDBOXES #{org.id} #{if is_nil(limit), do: "default", else: limit}")
    |> Map.put("limit", limit)
  end

  defp release(workload_id), do: command("RELEASE #{workload_id}")

  defp command(confirmation) do
    %{
      "reason" => "Acme Robotics pilot",
      "idempotency_key" => "org-sandboxes-#{n()}",
      "confirmation" => confirmation
    }
  end

  # A running isolated sandbox of `tenant` with a 7-day lease on a seat of `tenant`.
  defp leased!(tenant) do
    {:ok, workload} =
      CodingSandboxes.create(%{
        tenant_id: tenant,
        group_id: "grp_" <> tenant,
        conversation_id: "cnv_" <> SystemsRuntime.Proc.uuid(),
        workspace: "comma:grp_" <> tenant,
        agent_id: "agt_worker"
      })

    {:ok, _} =
      CodingSandboxes.update(workload.id, fn w ->
        {:ok, Map.merge(w.spec, %{"state" => "ready", "ready_at" => now_ms()})}
      end)

    {:ok, _} = lease!(tenant, workload.id)
    workload
  end

  defp lease!(tenant, workload_id) do
    CodingSandboxes.grant_keepalive(tenant, workload_id, fn w ->
      {:ok, Map.put(w.spec, "keepalive_until", now_ms() + 7 * @day_ms)}
    end)
  end

  defp now_ms, do: SystemsClock.system_time(:millisecond)
  defp n, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp session!(email) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => email})
    {:ok, session} = Comma.Accounts.create_session(user["id"], [])
    %{email: user["email"], token: session["token"], session_id: session["id"]}
  end

  defp cookie(conn, %{token: token, session_id: session_id}) do
    conn
    |> put_req_header("cookie", "#{CommaWeb.SessionCookie.cookie_name()}=#{token}")
    |> put_req_header("origin", @admin_origin)
    |> put_req_header("x-comma-session-transport", "cookie")
    |> put_req_header("x-comma-session-lifecycle-version", "1")
    |> put_req_header("x-comma-expected-auth-session-id", session_id)
  end

  defp get!(session, path, status \\ 200),
    do: conn(:get, path) |> cookie(session) |> call() |> json(status)

  defp put!(session, path, body, status),
    do: write(:put, path, body) |> cookie(session) |> call() |> json(status)

  defp post!(session, path, body, status),
    do: write(:post, path, body) |> cookie(session) |> call() |> json(status)

  defp ops(method, path, body, status) do
    if(body, do: write(method, path, body), else: conn(method, path))
    |> put_req_header("authorization", "Bearer #{@ops_token}")
    |> call()
    |> json(status)
  end

  defp write(method, path, body) do
    conn(method, path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
  end

  defp call(conn), do: CommaWeb.Router.call(conn, @opts)

  defp json(conn, status) do
    assert conn.status == status, conn.resp_body
    Jason.decode!(conn.resp_body)
  end
end
