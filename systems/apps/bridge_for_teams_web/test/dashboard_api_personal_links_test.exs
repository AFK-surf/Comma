defmodule BridgeForTeamsWeb.DashboardAPIPersonalLinksTest do
  @moduledoc """
  The dashboard side of personal Comma links and the task handoff switches:
  owners and admins alone change the switches (audited, a member's attempt
  refused and audited), and a member approves a link only for their own
  membership, with the grant Comma then completes.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BridgeForTeams.{Memberships, Observability, PersonalBridge}

  setup %{conn: conn}, do: register_and_log_in_user(%{conn: conn})

  test "switches: off by default, owner writes are audited, members get 403", %{
    conn: conn,
    org: org,
    user: owner
  } do
    path = "/dashboard/api/v1/orgs/#{org.slug}/settings/task-handoff"

    assert %{"data" => %{"allow_cft_to_personal" => false, "allow_personal_to_cft" => false}} =
             conn |> get(path) |> json_response(200)

    assert %{"data" => %{"allow_cft_to_personal" => false, "allow_personal_to_cft" => true}} =
             conn |> put(path, %{"allow_personal_to_cft" => true}) |> json_response(200)

    assert [audit] = Observability.list_audit_logs(org.id, action: "org.task_handoff.updated")
    assert audit.actor_user_id == owner.id

    member = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    member_conn = log_in_user(build_conn(), member)

    assert %{"error" => %{"code" => "forbidden"}} =
             member_conn |> get(path) |> json_response(403)

    assert %{"error" => %{"code" => "forbidden"}} =
             member_conn |> put(path, %{"allow_cft_to_personal" => true}) |> json_response(403)

    assert [_denied] =
             Observability.list_audit_logs(org.id,
               action: "org.task_handoff.updated",
               result: "denied"
             )

    refute PersonalBridge.handoff_policy(
             BridgeForTeams.Repo.get!(BridgeForTeams.Schema.Organization, org.id)
           ).allow_cft_to_personal
  end

  test "CXO global read: off by default, owners alone turn it on", %{
    conn: conn,
    org: org
  } do
    path = "/dashboard/api/v1/orgs/#{org.slug}/settings/cxo-global-read"

    assert %{"data" => %{"enabled" => false, "effective_at" => nil}} =
             conn |> get(path) |> json_response(200)

    for role <- ~w(admin member) do
      other = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, other.id, role)

      assert %{"error" => %{"code" => "forbidden"}} =
               build_conn()
               |> log_in_user(other)
               |> put(path, %{"enabled" => true})
               |> json_response(403)
    end

    assert %{"error" => %{"code" => "invalid_policy"}} =
             conn |> put(path, %{"enabled" => "yes"}) |> json_response(422)

    assert %{"data" => %{"enabled" => true, "effective_at" => at}} =
             conn |> put(path, %{"enabled" => true}) |> json_response(200)

    assert is_binary(at)

    assert [_audit] =
             Observability.list_audit_logs(org.id,
               action: "org.cxo_global_read.updated",
               result: "ok"
             )
  end

  test "a member approves a link for their own membership; Comma completes it", %{
    conn: conn,
    org: org
  } do
    verifier = Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

    {:ok, %{request: request}} =
      PersonalBridge.start_personal_link(%{
        comma_user_id: "cu_owner_private",
        comma_email: "private@comma.test",
        code_challenge: Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)
      })

    assert %{"data" => %{"comma_email" => "private@comma.test", "orgs" => [listed]}} =
             conn
             |> post("/dashboard/api/v1/personal-links/describe", %{"request" => request})
             |> json_response(200)

    assert listed["org_id"] == org.id
    refute listed["linked"]

    # An organization the user is not a member of is not found.
    other = org_fixture()

    assert conn
           |> post("/dashboard/api/v1/orgs/#{other.slug}/personal-link/approve", %{
             "request" => request
           })
           |> json_response(404)

    assert %{"data" => %{"grant" => grant}} =
             conn
             |> post("/dashboard/api/v1/orgs/#{org.slug}/personal-link/approve", %{
               "request" => request
             })
             |> json_response(200)

    assert {:ok, _link} =
             PersonalBridge.complete_personal_link(%{
               comma_user_id: "cu_owner_private",
               grant: grant,
               code_verifier: verifier
             })

    assert %{"data" => %{"personal_links" => [%{"linked" => true}]}} =
             conn |> get("/dashboard/api/v1/personal-links") |> json_response(200)

    assert %{"data" => %{"linked" => false}} =
             conn
             |> delete("/dashboard/api/v1/orgs/#{org.slug}/personal-link")
             |> json_response(200)

    assert %{"error" => %{"code" => "not_linked"}} =
             conn
             |> delete("/dashboard/api/v1/orgs/#{org.slug}/personal-link")
             |> json_response(404)
  end
end
