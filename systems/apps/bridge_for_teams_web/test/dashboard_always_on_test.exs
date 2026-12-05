defmodule BridgeForTeamsWeb.DashboardAlwaysOnTest do
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.SalixWeb", "Elixir.SalixIM", "Elixir.BridgeForTeams"]

  alias BridgeForTeams.{Memberships, Observability, Repo, SwarmGovernance}
  alias BridgeForTeams.Auth.Sessions
  alias BridgeForTeams.CLI.Login
  alias BridgeForTeams.Schema.{Organization, Project}
  alias BridgeForTeamsWeb.MCP.InternalDispatch
  alias Salix.Control.{Groups, Tenants}
  alias SalixIM.ConversationServer
  alias SalixStore.{CodingSandboxes, Ids}
  alias SalixWeb.CodingSandboxes.Keepalive

  defmodule Meter do
    def meter_vm_interval(_attrs), do: {:ok, :metered}
  end

  defmodule Billing do
    def authorize_vm(%{require_metered: true}) do
      case SystemsRuntime.get_env(:salix_web, :dashboard_keepalive_billing, :ok) do
        :unlimited -> SalixWeb.VMAuthorization.metered_refusal()
        :pending -> {:error, :pool_grant_pending}
        :ok -> :ok
      end
    end
  end

  setup do
    %{org: org, user: owner} =
      org_with_owner_fixture(%{
        user: %{email: "lin@example.com"},
        org: %{name: "Acme Robotics", slug: "acme-robotics"}
      })

    {:ok, _} = Tenants.create_preallocated(%{"name" => org.name}, org.salix_tenant_id)

    previous_meter = SystemsRuntime.get_env(:salix_web, :vm_metering_mod)
    previous_billing = SystemsRuntime.get_env(:salix_web, :vm_authorization_mod)
    SystemsRuntime.put_env(:salix_web, :vm_metering_mod, Meter)
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_web, :vm_metering_mod, previous_meter)
      SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, previous_billing)
      SystemsRuntime.delete_env(:salix_web, :dashboard_keepalive_billing)
    end)

    %{org: org, owner: owner}
  end

  test "an authorized Swarm manager grants an unlinked chat task a lease its worker can renew",
       %{org: org, owner: owner} do
    project = swarm!(org, "Field Support")
    task = chat_task!(project)
    sandbox = sandbox!(org.salix_tenant_id, project.salix_group_id, task)
    path = task_path(org, project, task)
    lead = org_member!(org, "member")
    member = org_member!(org, "member")
    admin = org_member!(org, "admin")
    outsider = org_member!(org, "member")
    {:ok, _} = Memberships.put_project_member(project.id, lead.id, "admin")
    {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")

    assert %{"data" => %{"can_manage" => false, "eligible" => true, "quota" => %{"limit" => 0}}} =
             browser(member) |> get(path) |> json_response(200)

    assert_error(browser(outsider) |> get(path), 404, "project_not_found")
    assert_error(browser(member) |> put(path, %{"days" => 7}), 403, "keepalive_forbidden")
    assert_error(browser(member) |> delete(path), 403, "keepalive_forbidden")
    assert_error(browser(lead) |> put(path, %{"days" => "7"}), 422, "invalid_days")
    assert_error(browser(lead) |> put(path, %{}), 409, "keepalive_limit_reached")

    {:ok, _} = Keepalive.put_limit(org.salix_tenant_id, 1)
    assert {:error, :keepalive_forbidden} = Keepalive.set(project.salix_group_id, task, 7)

    before_grant = SystemsClock.system_time(:millisecond)

    assert %{"data" => %{"keepalive_until" => until}} =
             browser(lead) |> put(path, %{}) |> json_response(200)

    after_grant = SystemsClock.system_time(:millisecond)
    {:ok, expires, 0} = DateTime.from_iso8601(until)
    assert (DateTime.to_unix(expires, :millisecond) - 7 * 86_400_000) in before_grant..after_grant
    assert {:ok, %{spec: %{"keepalive_authorized_by" => actor}}} = CodingSandboxes.get(sandbox.id)
    assert actor == lead.id

    assert %{"data" => %{"keepalive_until" => ^until, "quota" => %{"occupied" => 1}}} =
             browser(member) |> get(path) |> json_response(200)

    SystemsClock.advance(4 * 86_400_000)
    assert {:ok, %{"keepalive_until" => renewed}} = Keepalive.set(project.salix_group_id, task, 7)
    assert renewed > until

    assert_error(browser(member) |> delete(path), 403, "keepalive_forbidden")

    assert %{"data" => %{"keepalive_until" => nil}} =
             browser(admin) |> delete(path) |> json_response(200)

    assert {:error, :keepalive_forbidden} = Keepalive.set(project.salix_group_id, task, 7)

    assert %{"data" => %{"keepalive_until" => owner_expiry}} =
             browser(owner) |> put(path, %{"days" => 1}) |> json_response(200)

    assert is_binary(owner_expiry)

    assert %{"ok" => true} =
             browser(owner) |> put(path, %{"days" => 14}) |> json_response(200)

    audits = Observability.list_audit_logs(org.id, resource_id: task)
    task_metadata = %{"project_id" => project.id, "task_id" => task}

    assert Enum.any?(audits, fn row ->
             row.action == "always_on.set" and row.result == "ok" and
               row.actor_user_id == lead.id and row.metadata == Map.put(task_metadata, "days", 7)
           end)

    assert Enum.any?(audits, fn row ->
             row.action == "always_on.set" and row.result == "ok" and
               row.actor_user_id == owner.id and
               row.metadata == Map.put(task_metadata, "days", 14)
           end)

    assert Enum.any?(audits, fn row ->
             row.action == "always_on.released" and row.result == "ok" and
               row.actor_user_id == admin.id and row.metadata == task_metadata
           end)

    for {action, metadata} <- [
          {"always_on.set", Map.put(task_metadata, "days", 7)},
          {"always_on.released", task_metadata}
        ] do
      assert Enum.any?(audits, fn row ->
               row.action == action and row.result == "denied" and
                 row.reason_class == "keepalive_forbidden" and
                 row.actor_user_id == member.id and
                 Map.take(row.metadata, Map.keys(metadata)) == metadata
             end)
    end
  end

  test "private and restricted swarms keep the existing access boundary",
       %{org: org, owner: owner} do
    privacy = project!(org, "Private Work", "privacy")
    cxo = swarm!(org, "Executive Support", "cxo")
    admin = org_member!(org, "admin")
    task = chat_task!(cxo)
    sandbox = sandbox!(org.salix_tenant_id, cxo.salix_group_id, task)
    {:ok, _} = Keepalive.put_limit(org.salix_tenant_id, 1)
    private_path = task_path(org, privacy, task)

    assert_error(
      browser(owner) |> get(private_path),
      403,
      "keepalive_disallowed_in_privacy_swarm"
    )

    assert_error(
      browser(owner) |> put(private_path, %{}),
      403,
      "keepalive_disallowed_in_privacy_swarm"
    )

    assert_error(
      browser(owner) |> delete(private_path),
      403,
      "keepalive_disallowed_in_privacy_swarm"
    )

    assert_error(browser(admin) |> get(task_path(org, cxo, task)), 404, "project_not_found")

    assert %{"ok" => true} =
             browser(owner) |> put(task_path(org, cxo, task), %{}) |> json_response(200)

    assert [
             %{
               "label" => "Executive Support",
               "project_slug" => "executive-support",
               "can_release" => true
             }
           ] =
             browser(owner)
             |> get(org_path(org))
             |> json_response(200)
             |> get_in(["data", "workloads"])

    assert [%{"label" => "Agent Swarm", "can_release" => false} = row] =
             browser(admin)
             |> get(org_path(org))
             |> json_response(200)
             |> get_in(["data", "workloads"])

    refute Map.has_key?(row, "project_slug")
    release_path = "#{org_path(org)}/#{sandbox.id}/release"

    assert_error(browser(admin) |> post(release_path), 403, "keepalive_forbidden")

    assert %{"data" => %{"released" => 1}} =
             browser(owner) |> post(release_path) |> json_response(200)
  end

  test "strict governance redacts ungranted Swarm seats and checks the live release role",
       %{org: org, owner: owner} do
    project = swarm!(org, "Restricted Support")
    task = chat_task!(project)
    sandbox = sandbox!(org.salix_tenant_id, project.salix_group_id, task)
    admin = org_member!(org, "admin")
    lead = org_member!(org, "admin")
    {:ok, _} = Memberships.put_project_member(project.id, lead.id, "admin")
    org = org |> Ecto.Changeset.change(strict_swarm_governance: true) |> Repo.update!()
    assert %Organization{strict_swarm_governance: true} = org
    {:ok, _} = Keepalive.put_limit(org.salix_tenant_id, 1)
    assert {:ok, _} = Keepalive.set(project.salix_group_id, task, 7, actor: owner.id)

    assert [
             %{"source_kind" => "agent_swarm", "label" => "Agent Swarm", "can_release" => false} =
               row
           ] =
             org_rows(org, admin)

    refute Map.has_key?(row, "project_slug")

    for actor <- [owner, lead] do
      assert [
               %{
                 "label" => "Restricted Support",
                 "project_slug" => "restricted-support",
                 "can_release" => true
               }
             ] =
               org_rows(org, actor)
    end

    release_path = "#{org_path(org)}/#{sandbox.id}/release"
    assert_error(browser(admin) |> post(release_path), 403, "keepalive_forbidden")
    assert %{"occupied" => 1} = Keepalive.usage(org.salix_tenant_id)

    opts = SwarmGovernance.audit_scope(org, admin.id, "admin")
    assert [] = Observability.list_audit_logs(org.id, [{:resource_id, sandbox.id} | opts])

    assert %{"data" => %{"released" => 1}} =
             browser(lead) |> post(release_path) |> json_response(200)

    assert {:ok, _} = Keepalive.set(project.salix_group_id, task, 7, actor: owner.id)

    assert %{"data" => %{"released" => 1}} =
             browser(owner) |> post(release_path) |> json_response(200)
  end

  test "an archived Swarm stays redacted and its owner can release the remaining seat",
       %{org: org, owner: owner} do
    project = swarm!(org, "Archived Support")
    task = chat_task!(project)
    sandbox = sandbox!(org.salix_tenant_id, project.salix_group_id, task)
    admin = org_member!(org, "admin")
    org = org |> Ecto.Changeset.change(strict_swarm_governance: true) |> Repo.update!()
    {:ok, _} = Keepalive.put_limit(org.salix_tenant_id, 1)
    assert {:ok, _} = Keepalive.set(project.salix_group_id, task, 7, actor: owner.id)

    project
    |> Ecto.Changeset.change(archived_at: SystemsClock.utc_now(), status: "archived", slug: nil)
    |> Repo.update!()

    release_path = "#{org_path(org)}/#{sandbox.id}/release"
    owner_rows = org_rows(org, owner)
    admin_rows = org_rows(org, admin)

    assert_error(browser(admin) |> post(release_path), 403, "keepalive_forbidden")

    assert %{"data" => %{"released" => 1}} =
             browser(owner) |> post(release_path) |> json_response(200)

    assert %{"occupied" => 0, "workloads" => []} = Keepalive.usage(org.salix_tenant_id)

    assert [
             %{"source_kind" => "agent_swarm", "label" => "Agent Swarm", "can_release" => true} =
               row
           ] =
             owner_rows

    refute Map.has_key?(row, "project_slug")
    assert [%{"can_release" => false, "label" => "Agent Swarm"}] = admin_rows
  end

  test "billing refusal and a task with no sandbox give actionable API errors",
       %{org: org, owner: owner} do
    project = swarm!(org, "Bench Support")
    task = chat_task!(project)
    path = task_path(org, project, task)
    {:ok, _} = Keepalive.put_limit(org.salix_tenant_id, 1)

    assert %{"data" => %{"eligible" => false, "has_sandbox" => false}} =
             browser(owner) |> get(path) |> json_response(200)

    assert_error(browser(owner) |> put(path, %{}), 409, "no_sandbox")
    invalid_path = task_path(org, project, "invalid-task")
    assert_error(browser(owner) |> get(invalid_path), 404, "task_not_found")
    assert_error(browser(owner) |> put(invalid_path, %{}), 404, "task_not_found")
    assert_error(browser(owner) |> delete(invalid_path), 404, "task_not_found")
    sandbox = sandbox!(org.salix_tenant_id, project.salix_group_id, task)

    SystemsRuntime.put_env(:salix_web, :dashboard_keepalive_billing, :unlimited)
    assert_error(browser(owner) |> put(path, %{}), 402, "keepalive_requires_metered_billing")
    SystemsRuntime.put_env(:salix_web, :dashboard_keepalive_billing, :pending)
    assert_error(browser(owner) |> put(path, %{}), 503, "pool_grant_pending")

    assert {:ok, _} =
             CodingSandboxes.update(sandbox.id, &{:ok, Map.put(&1.spec, "state", "stopped")})

    assert %{"data" => %{"has_sandbox" => true, "eligible" => false}} =
             browser(owner) |> get(path) |> json_response(200)
  end

  test "internal dashboard dispatch keeps the roster redacted and enforces organization ownership",
       %{org: org, owner: owner} do
    project = swarm!(org, "Robotics QA")
    task = chat_task!(project)
    swarm = sandbox!(org.salix_tenant_id, project.salix_group_id, task)
    member = org_member!(org, "member")
    admin = org_member!(org, "admin")
    foreign = org_fixture(%{name: "Orbit Components"})
    {:ok, _} = Memberships.put_org_member(foreign.id, admin.id, "admin")
    {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")
    {:ok, _} = Keepalive.put_limit(org.salix_tenant_id, 4)
    assert {:ok, _} = Keepalive.set(project.salix_group_id, task, 7, actor: owner.id)

    # A workspace in a different tenant uses the organization's canonical
    # quota tenant. Include both physical sandbox kinds in the projection.
    workspace_tenant = Ids.new_tenant_id()
    workspace_group = Ids.new_group_id(workspace_tenant)

    workspace_ref = %{
      member_user_id: "private-member@example.com",
      repo: %{"owner" => "private-workspace", "name" => "private-repository"}
    }

    shared_task = Ids.new_conversation_id()
    shared = sandbox!(workspace_tenant, workspace_group, shared_task, workspace_ref)
    isolated = sandbox!(workspace_tenant, workspace_group, Ids.new_conversation_id())

    for w <- [shared, isolated] do
      assert {:ok, _} =
               CodingSandboxes.grant_keepalive(
                 org.salix_tenant_id,
                 CodingSandboxes.task_ref(w),
                 fn live ->
                   {:ok,
                    Map.put(
                      live.spec,
                      "keepalive_until",
                      SystemsClock.system_time(:millisecond) + 86_400_000
                    )}
                 end
               )
    end

    member_token = cli_token!(member, [org])
    admin_token = cli_token!(admin, [org, foreign])
    owner_token = cli_token!(owner, [org])
    path = org_path(org)
    task_path = task_path(org, project, task)

    assert %{status: 403} = mcp_request(member_token, "GET", path)
    assert %{status: 403} = mcp_request(member_token, "POST", "#{path}/#{swarm.id}/release")
    assert %{status: 403} = mcp_request(member_token, "DELETE", task_path)
    assert %{status: 403} = mcp_request(member_token, "PUT", task_path, %{"days" => 7})
    assert %{status: 404} = mcp_request(owner_token, "GET", org_path(foreign))

    assert %{status: 200, body: body} = mcp_request(admin_token, "GET", path)

    assert %{"data" => %{"limit" => 4, "occupied" => 3, "workloads" => rows}} =
             Jason.decode!(body)

    assert %{
             "source_kind" => "agent_swarm",
             "label" => "Robotics QA",
             "project_slug" => "robotics-qa"
           } =
             Enum.find(rows, &(&1["workload_id"] == swarm.id))

    for id <- [shared.id, isolated.id] do
      assert %{
               "source_kind" => "team_workspace",
               "label" => "Team Workspace",
               "can_release" => true,
               "workload_id" => ^id,
               "state" => "starting",
               "started_at" => nil,
               "keepalive_until" => expiry,
               "task_count" => 1
             } = row = Enum.find(rows, &(&1["workload_id"] == id))

      assert map_size(row) == 8
      assert is_binary(expiry)
    end

    refute body =~ workspace_group
    refute body =~ "private-"

    assert %{status: 404} =
             mcp_request(admin_token, "POST", "#{org_path(foreign)}/#{shared.id}/release")

    assert %{status: 403} =
             mcp_request(member_token, "POST", "#{path}/#{shared.id}/release")

    assert %{status: 200, body: released} =
             mcp_request(admin_token, "POST", "#{path}/#{shared.id}/release")

    assert %{"data" => %{"released" => 1}} = Jason.decode!(released)
    assert %{"occupied" => 2} = Keepalive.usage(org.salix_tenant_id)

    audits = Observability.list_audit_logs(org.id, resource_id: shared.id)
    assert length(audits) == 2

    assert Enum.any?(audits, fn row ->
             row.action == "always_on.released" and row.resource_type == "coding_sandbox" and
               row.result == "ok" and row.actor_user_id == admin.id and
               row.metadata == %{"released" => 1}
           end)

    assert Enum.any?(audits, fn row ->
             row.result == "denied" and row.reason_class == "org_admin_required" and
               row.actor_user_id == member.id
           end)

    for row <- audits do
      audit = Jason.encode!(row.metadata)
      refute audit =~ workspace_group
      refute audit =~ "private-"
      refute audit =~ shared_task
      assert row.resource_label == nil
    end

    oversized_id = String.duplicate("a", 127) <> "界"
    truncated_id = String.duplicate("a", 127)

    assert %{status: 403} =
             mcp_request(member_token, "POST", "#{path}/#{URI.encode(oversized_id)}/release")

    assert [%{resource_id: ^truncated_id, result: "denied"}] =
             Observability.list_audit_logs(org.id, resource_id: truncated_id)
  end

  defp org_rows(org, actor) do
    browser(actor)
    |> get(org_path(org))
    |> json_response(200)
    |> get_in(["data", "workloads"])
  end

  defp project!(org, name, kind) do
    Repo.insert!(%Project{
      org_id: org.id,
      name: name,
      slug: name |> String.downcase() |> String.replace(" ", "-"),
      kind: kind,
      salix_group_id: Ids.new_group_id(org.salix_tenant_id)
    })
  end

  defp swarm!(org, name, kind \\ "standard") do
    project = project!(org, name, kind)
    attrs = %{"name" => name, "billing_owner" => %{"billing_account_id" => "ba_acme_robotics"}}
    {:ok, _} = Groups.create_preallocated(attrs, org.salix_tenant_id, project.salix_group_id)
    project
  end

  defp chat_task!(project) do
    {:ok, %{"conversation_id" => task}} =
      ConversationServer.create_group_conversation(project.salix_group_id, %{
        "kind" => "agent_task",
        "title" => "Check the lab queue",
        "source_refs" => %{"source_provider" => "telegram"}
      })

    task
  end

  defp sandbox!(tenant, group, task, attrs \\ %{}) do
    {:ok, workload} =
      CodingSandboxes.create(
        Map.merge(
          %{tenant_id: tenant, group_id: group, conversation_id: task, workspace: "acme-test"},
          attrs
        )
      )

    workload
  end

  defp org_member!(org, role) do
    user = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, user.id, role)
    user
  end

  defp browser(user), do: log_in_user(build_conn(), user)

  defp cli_token!(user, orgs) do
    complete_onboarding(user)
    {:ok, %{token: token, session: session}} = Sessions.create(user, device: "bft-cli")
    {:ok, _} = Login.grant_cli_session_orgs(session, Enum.map(orgs, & &1.id), user.id)
    token
  end

  defp mcp_request(token, method, path, body \\ nil) do
    InternalDispatch.dispatch(
      build_conn(),
      method,
      path,
      [{"accept", "application/json"}, {"authorization", "Bearer #{token}"}],
      body
    )
  end

  defp org_path(org), do: "/dashboard/api/v1/orgs/#{org.slug}/sandboxes/always-on"

  defp task_path(org, project, task),
    do: "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/tasks/#{task}/keepalive"

  defp assert_error(conn, status, code) do
    assert %{"error" => %{"code" => ^code}} = json_response(conn, status)
  end
end
