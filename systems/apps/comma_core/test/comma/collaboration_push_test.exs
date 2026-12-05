defmodule Comma.CollaborationPushTest do
  require SystemsRuntime.Proc

  use Comma.DataCase, async: false
  use SystemsClock.Test, scope: ["Elixir.Comma"]

  import Ecto.Query

  alias Comma.{Accounts, Notifications, Repo}
  alias Comma.Data.{TaskCollaborator, TaskRequest, Workspace, WorkspaceMembership}
  alias Comma.Notifications.{APNs, Target}
  alias Comma.Workers.CollaborationPush
  alias SalixStore.Ids

  setup do
    prior_apns = SystemsRuntime.get_env(:comma_core, :apns)
    key = JOSE.JWK.generate_key({:ec, "P-256"})
    {_, pem} = JOSE.JWK.to_pem(key)

    SystemsRuntime.put_env(:comma_core, :apns,
      profiles: %{
        "sandbox" => [
          team_id: "TESTTEAM",
          key_id: "TESTKEY",
          private_key: pem,
          allowed_bundle_ids: ["surf.comma.ios", "surf.comma.ios.dev"]
        ]
      },
      plug: {Req.Test, __MODULE__}
    )

    unless SystemsRuntime.Proc.whereis(APNs.ProviderToken),
      do: start_supervised!(APNs.ProviderToken)

    unless Oban.whereis(Comma.Oban) do
      start_supervised!(
        {Oban, name: Comma.Oban, repo: Repo, testing: :manual, queues: false, plugins: false}
      )
    end

    on_exit(fn ->
      if is_nil(prior_apns),
        do: SystemsRuntime.delete_env(:comma_core, :apns),
        else: SystemsRuntime.put_env(:comma_core, :apns, prior_apns)
    end)

    {:ok, owner} =
      Accounts.create_user(%{
        "email" => "owner-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test",
        "name" => "Lin"
      })

    {:ok, sender} =
      Accounts.create_user(%{
        "email" => "sender-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test",
        "name" => "Alex"
      })

    {:ok, owner_session} =
      Accounts.create_session(owner["id"], client_kind: "ios", client_platform: "ios")

    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_collab_push_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: owner["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "collab-push-test",
        salix_router_agent_id: Ids.new_agent_id(group),
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "collab-push-test",
        name: "Owner Workspace",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: owner["id"],
      role: "owner",
      status: "active"
    })

    {:ok, %{"id" => target_id}} =
      Notifications.register(owner, owner_session, "device", %{
        "token" => String.duplicate("b", 64),
        "environment" => "sandbox",
        "bundle_id" => "surf.comma.ios.dev",
        "locale" => "zh-Hans",
        "workspace_id" => workspace.id,
        "group_id" => group
      })

    %{
      owner: owner,
      sender: sender,
      owner_session: owner_session,
      workspace: workspace,
      target_id: target_id
    }
  end

  test "delivers localized APNs alert for pending task request and skips closed requests", ctx do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:apns_body, Jason.decode!(body)})
      Plug.Conn.send_resp(conn, 200, "")
    end)

    now = SystemsClock.utc_now()

    request =
      Repo.insert!(%TaskRequest{
        id: "trq_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        workspace_id: ctx.workspace.id,
        sender_user_id: ctx.sender["id"],
        client_request_id: "req-1",
        title: "Review release notes",
        content: "Please check the draft.",
        status: "pending",
        expires_at: DateTime.add(now, 3600, :second)
      })

    assert :ok =
             CollaborationPush.perform(%Oban.Job{
               args: %{"kind" => "task_request", "id" => request.id}
             })

    assert_received {:apns_body, payload}
    assert payload["type"] == "task_request"
    assert payload["session_id"] == ctx.owner_session["id"]
    assert payload["workspace_id"] == ctx.workspace.id
    assert payload["group_id"] == ctx.workspace.salix_group_id
    assert payload["request_id"] == request.id
    assert payload["aps"]["alert"]["title"] == "Comma"
    assert payload["aps"]["alert"]["body"] == "Alex 发来任务请求：Review release notes"
    assert payload["aps"]["sound"] == "default"

    # Once declined or closed, delivery is skipped.
    Repo.update_all(from(r in TaskRequest, where: r.id == ^request.id), set: [status: "declined"])

    assert :ok =
             CollaborationPush.perform(%Oban.Job{
               args: %{"kind" => "task_request", "id" => request.id}
             })

    refute_received {:apns_body, _}
  end

  test "delivers APNs alert for collaborative task invite and removes invalid device token", ctx do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:apns_body, Jason.decode!(body)})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(410, Jason.encode!(%{"reason" => "Unregistered"}))
    end)

    host_tenant = Ids.new_tenant_id()
    host_group = Ids.new_group_id(host_tenant)

    host_workspace =
      Repo.insert!(%Workspace{
        id: "wsp_host_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: ctx.sender["id"],
        salix_tenant_id: host_tenant,
        salix_group_id: host_group,
        group_generation: "collab-push-host",
        salix_router_agent_id: Ids.new_agent_id(host_group),
        salix_worker_agent_id: Ids.new_agent_id(host_group),
        billing_owner_id: "collab-push-host",
        name: "Host Workspace",
        status: "active"
      })

    row =
      Repo.insert!(%TaskCollaborator{
        id: "tcb_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        workspace_id: host_workspace.id,
        group_id: host_group,
        conversation_id: "cnv_collab_1",
        title: "Launch checklist",
        host_user_id: ctx.sender["id"],
        user_id: ctx.owner["id"],
        status: "invited"
      })

    assert :ok =
             CollaborationPush.perform(%Oban.Job{
               args: %{"kind" => "collaboration_invite", "id" => row.id}
             })

    assert_received {:apns_body, payload}
    assert payload["type"] == "collaboration_invite"
    assert payload["session_id"] == ctx.owner_session["id"]
    assert payload["workspace_id"] == ctx.workspace.id
    assert payload["group_id"] == ctx.workspace.salix_group_id
    assert payload["collaboration_id"] == row.id
    assert payload["aps"]["alert"]["body"] == "Alex 邀请你协作：Launch checklist"

    # Unregistered token is retired.
    assert Repo.get(Target, ctx.target_id) == nil
  end

  test "team collaboration invite push routes to invitee team workspace and skips inactive workspaces",
       ctx do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:apns_body, Jason.decode!(body)})
      Plug.Conn.send_resp(conn, 200, "")
    end)

    org_id = "org_push_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    team_tenant = Ids.new_tenant_id()
    host_group = Ids.new_group_id(team_tenant)
    invitee_group = Ids.new_group_id(team_tenant)

    host_team_ws =
      Repo.insert!(%Workspace{
        id: "wsp_host_team_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: ctx.sender["id"],
        salix_tenant_id: team_tenant,
        salix_group_id: host_group,
        group_generation: "collab-push-team-host",
        salix_router_agent_id: Ids.new_agent_id(host_group),
        salix_worker_agent_id: Ids.new_agent_id(host_group),
        billing_owner_id: "collab-push-team-host",
        name: "Acme Host",
        kind: "team",
        org_id: org_id,
        status: "active"
      })

    invitee_team_ws =
      Repo.insert!(%Workspace{
        id: "wsp_inv_team_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: ctx.owner["id"],
        salix_tenant_id: team_tenant,
        salix_group_id: invitee_group,
        group_generation: "collab-push-team-inv",
        salix_router_agent_id: Ids.new_agent_id(invitee_group),
        salix_worker_agent_id: Ids.new_agent_id(invitee_group),
        billing_owner_id: "collab-push-team-inv",
        name: "Acme Invitee",
        kind: "team",
        org_id: org_id,
        status: "active"
      })

    row =
      Repo.insert!(%TaskCollaborator{
        id: "tcb_team_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        workspace_id: host_team_ws.id,
        group_id: host_group,
        conversation_id: "cnv_team_collab_1",
        title: "Team roadmap",
        host_user_id: ctx.sender["id"],
        user_id: ctx.owner["id"],
        status: "invited"
      })

    assert :ok =
             CollaborationPush.perform(%Oban.Job{
               args: %{"kind" => "collaboration_invite", "id" => row.id}
             })

    assert_received {:apns_body, payload}
    assert payload["workspace_id"] == invitee_team_ws.id
    assert payload["group_id"] == invitee_team_ws.salix_group_id

    # If the host workspace is suspended, delivery is skipped.
    Repo.update_all(from(w in Workspace, where: w.id == ^host_team_ws.id),
      set: [status: "suspended"]
    )

    assert :ok =
             CollaborationPush.perform(%Oban.Job{
               args: %{"kind" => "collaboration_invite", "id" => row.id}
             })

    refute_received {:apns_body, _}
  end
end
