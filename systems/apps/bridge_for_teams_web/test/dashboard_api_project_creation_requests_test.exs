defmodule BridgeForTeamsWeb.DashboardAPIProjectCreationRequestsTest do
  @moduledoc """
  Agent Swarm creation through the dashboard API under strict Swarm
  governance: with the switch off a member creates a Swarm as before; with it
  on a member or an org admin gets 403 `swarm_creation_approval_required`
  and asks instead, and only the owner approves. An approved Swarm's Salix
  Group, made by the real reconciler, has its inbound whitelist on and its
  memory writes locked, and its one lead is the requester.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  import Ecto.Query

  alias BridgeForTeams.{Memberships, Observability, Repo}
  alias BridgeForTeams.Salix.{Erpc, Reconciler}
  alias BridgeForTeams.Schema.{Project, ProjectMembership}

  setup %{conn: conn} do
    SalixStore.S3.Fake.reset()
    %{conn: conn, user: owner, org: org} = register_and_log_in_user(%{conn: conn})
    drain_all()

    admin = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    member = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")

    %{
      conn: conn,
      owner: owner,
      org: org,
      admin_conn: log_in_user(build_conn(), admin),
      member: member,
      member_conn: log_in_user(build_conn(), member)
    }
  end

  defp api(org, rest), do: "/dashboard/api/v1/orgs/#{org.slug}#{rest}"
  defp data(%{"data" => data}), do: data

  defp strict!(conn, org) do
    conn
    |> put(api(org, "/settings/swarm-governance"), %{"strict_swarm_governance" => true})
    |> json_response(200)
  end

  defp drain_all do
    case Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end

  test "the Swarms page says who asks: anyone but an owner, once the switch is on", ctx do
    %{conn: conn, org: org, admin_conn: admin_conn, member_conn: member_conn} = ctx

    viewer = fn c -> c |> get(api(org, "/projects")) |> json_response(200) |> data() end

    for c <- [conn, admin_conn, member_conn] do
      assert %{"strict_swarm_governance" => false, "can_request" => false} = viewer.(c)["viewer"]
    end

    strict!(conn, org)

    assert %{"can_create" => true, "can_request" => false, "strict_swarm_governance" => true} =
             viewer.(conn)["viewer"]

    for c <- [admin_conn, member_conn] do
      assert %{"can_create" => false, "can_request" => true} = viewer.(c)["viewer"]
    end
  end

  test "off: a member creates a Swarm directly as before; nothing is asked", ctx do
    %{org: org, member_conn: member_conn} = ctx

    assert %{"name" => "Ops"} =
             member_conn
             |> post(api(org, "/projects"), %{"name" => "Ops", "slug" => "ops"})
             |> json_response(201)
             |> data()

    assert %{"error" => %{"code" => "swarm_governance_off"}} =
             member_conn
             |> post(api(org, "/project-creation-requests"), %{"name" => "Legal"})
             |> json_response(409)
  end

  test "on: a member asks, the owner approves, and the Swarm's Group is locked", ctx do
    %{conn: conn, org: org, admin_conn: admin_conn, member: member, member_conn: member_conn} =
      ctx

    strict!(conn, org)

    for c <- [member_conn, admin_conn] do
      assert %{"error" => %{"code" => "swarm_creation_approval_required"}} =
               c
               |> post(api(org, "/projects"), %{"name" => "Direct", "slug" => "direct"})
               |> json_response(403)
    end

    assert [_, _] =
             Observability.list_audit_logs(org.id, action: "project.created", result: "denied")

    assert %{"name" => "Board"} =
             conn
             |> post(api(org, "/projects"), %{"name" => "Board", "slug" => "board"})
             |> json_response(201)
             |> data()

    assert %{"request" => %{"id" => id, "status" => "pending", "lead" => %{"id" => lead_id}}} =
             member_conn
             |> post(api(org, "/project-creation-requests"), %{
               "name" => "Legal",
               "reason" => "Contracts"
             })
             |> json_response(201)
             |> data()

    assert lead_id == member.id

    # The org admin can neither decide nor read it; the owner and the
    # requester read it.
    admin_conn |> post(api(org, "/project-creation-requests/#{id}/approve")) |> json_response(403)
    admin_conn |> post(api(org, "/project-creation-requests/#{id}/reject")) |> json_response(403)
    admin_conn |> get(api(org, "/project-creation-requests/#{id}")) |> json_response(404)

    assert %{"requests" => []} =
             admin_conn
             |> get(api(org, "/project-creation-requests"))
             |> json_response(200)
             |> data()

    member_conn
    |> post(api(org, "/project-creation-requests/#{id}/approve"))
    |> json_response(403)

    assert %{"requests" => [%{"id" => ^id, "reason" => "Contracts"}]} =
             conn |> get(api(org, "/project-creation-requests")) |> json_response(200) |> data()

    assert %{"request" => %{"id" => ^id}} =
             member_conn
             |> get(api(org, "/project-creation-requests/#{id}"))
             |> json_response(200)
             |> data()

    assert %{"request" => %{"status" => "approved"}, "project" => %{"id" => project_id}} =
             conn
             |> post(api(org, "/project-creation-requests/#{id}/approve"))
             |> json_response(200)
             |> data()

    assert %{"error" => %{"code" => "request_not_pending"}} =
             conn
             |> post(api(org, "/project-creation-requests/#{id}/approve"))
             |> json_response(409)

    project = Repo.get!(Project, project_id)
    assert %Project{kind: "standard", name: "Legal"} = project

    assert [%ProjectMembership{user_id: ^lead_id, role: "admin"}] =
             Repo.all(from(m in ProjectMembership, where: m.project_id == ^project_id))

    drain_all()

    assert {:ok, group} = Erpc.get_group(project.salix_group_id)
    assert %{"restricted" => true} = group["inbound_whitelist"]
    assert %{"restricted" => true, "writers" => []} = group["memory_writers"]
    assert group["strict_governance"] == true
  end

  test "on: a requester cancels their own pending request; others cannot", ctx do
    %{conn: conn, org: org, admin_conn: admin_conn, member_conn: member_conn} = ctx
    strict!(conn, org)

    %{"request" => %{"id" => id}} =
      member_conn
      |> post(api(org, "/project-creation-requests"), %{"name" => "Legal"})
      |> json_response(201)
      |> data()

    admin_conn |> post(api(org, "/project-creation-requests/#{id}/cancel")) |> json_response(404)

    assert %{"request" => %{"status" => "cancelled"}} =
             member_conn
             |> post(api(org, "/project-creation-requests/#{id}/cancel"))
             |> json_response(200)
             |> data()

    conn |> post(api(org, "/project-creation-requests/#{id}/approve")) |> json_response(409)
  end
end
