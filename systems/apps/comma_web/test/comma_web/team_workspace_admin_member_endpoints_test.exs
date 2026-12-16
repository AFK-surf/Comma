defmodule CommaWeb.TeamWorkspaceAdminMemberEndpointsTest do
  @moduledoc """
  The Team Workspace member write routes end to end: the Comma router, the
  `:erpc` CFT adapter (local on the unified test node), and the live CFT
  membership, binding, and role rows.
  """
  use ExUnit.Case, async: false
  import Ecto.Query
  import Plug.Test
  import Plug.Conn

  alias BridgeForTeams.Schema.{AuditLog, OrgMemberCommaBinding, OrgMembership}
  alias Comma.Data.Workspace
  alias Comma.{Repo, TeamWorkspaces, Workspaces}
  alias CommaWeb.Router

  defmodule OlderBridge do
    def authorize_org_action(_principal, _ref, _cap, _opts), do: {:ok, %{}}
  end

  defmodule SeatStripe do
    def create_customer(_params, _opts), do: {:ok, %{"id" => "cus_comma_team_test"}}

    def create_checkout_session(_params, _opts),
      do: {:ok, %{"id" => "cs_comma_team_test", "url" => "https://checkout.stripe.test/seats"}}
  end

  defmodule AvatarStorage do
    def start_put(_key, _content_type), do: {:error, :unused}
    def finish_put(_url, _path, _content_type, _size), do: {:error, :unused}
    def cancel_put(_url), do: :ok
    def get(key), do: {:ok, "png:" <> key}
    def delete(_key), do: :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    bft_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BridgeForTeams.Repo, shared: true)
    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)

    prev_limit =
      SystemsRuntime.get_env(:bridge_for_teams_core, :team_workspace_admin_invite_limit)

    on_exit(fn ->
      # Hand later suites in this VM the repos' initial :auto mode.
      Ecto.Adapters.SQL.Sandbox.stop_owner(bft_owner)
      Ecto.Adapters.SQL.Sandbox.mode(BridgeForTeams.Repo, :auto)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      # A Repo this test started is already stopped here.
      if SystemsRuntime.Proc.whereis(BillingCore.Repo),
        do: Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :auto)

      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)

      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)

      if prev_limit,
        do:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            :team_workspace_admin_invite_limit,
            prev_limit
          ),
        else:
          SystemsRuntime.delete_env(:bridge_for_teams_core, :team_workspace_admin_invite_limit)
    end)

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, Comma.Ports.CftBridge.Erpc)

    {:ok, org} = BridgeForTeams.Orgs.create_org(%{name: "Acme", slug: "acme-#{uniq()}"})

    %{
      org: org,
      owner: team_member!(org, "owner"),
      admin: team_member!(org, "admin"),
      member: team_member!(org, "member")
    }
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  # A Comma account with an active Team Workspace, bound in CFT with `role`.
  defp team_member!(org, role) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{role}-#{uniq()}@comma.test"})
    {:ok, session} = Comma.Accounts.create_session(user["id"], [])

    {:ok, bft_user} =
      BridgeForTeams.Accounts.create_user(%{email: "#{role}-#{uniq()}@acme.test", name: role})

    {:ok, _} = BridgeForTeams.Memberships.put_org_member(org.id, bft_user.id, role)

    binding =
      %OrgMemberCommaBinding{}
      |> OrgMemberCommaBinding.changeset(%{
        org_id: org.id,
        user_id: bft_user.id,
        comma_email: user["email"],
        comma_user_id: user["id"],
        binding_version: 1,
        status: "provisioning"
      })
      |> BridgeForTeams.Repo.insert!()

    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org.id,
        org_name: org.name,
        org_salix_tenant_id: org.salix_tenant_id,
        bft_user_id: bft_user.id,
        comma_user_id: user["id"],
        binding_id: binding.id,
        binding_version: 1
      })

    from(w in Workspace, where: w.id == ^ws["id"]) |> Repo.update_all(set: [status: "active"])

    from(b in OrgMemberCommaBinding, where: b.id == ^binding.id)
    |> BridgeForTeams.Repo.update_all(set: [status: "active", team_workspace_id: ws["id"]])

    {:ok, ws} = Workspaces.get(ws["id"])
    %{user: user, token: session["token"], ws: ws, bft_user: bft_user}
  end

  defp call!(method, path, token, body \\ nil) do
    method
    |> conn(path, body)
    |> put_req_header("authorization", "Bearer " <> token)
    |> Router.call(Router.init([]))
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)

  defp members_path(%{ws: ws}, rest \\ ""),
    do: "/v1/comma/workspaces/#{ws["id"]}/team-admin/members" <> rest

  defp bft_role(org, user_id),
    do: BridgeForTeams.Repo.get_by!(OrgMembership, org_id: org.id, user_id: user_id).role

  test "an owner invites, re-roles, caps, unbinds, and removes from the app", ctx do
    %{org: org, owner: owner, member: member} = ctx
    email = "new-#{uniq()}@acme.test"

    conn =
      call!(:post, members_path(owner), owner.token, %{
        "email" => email,
        "role" => "admin",
        "cap_credits" => 3_000_000
      })

    assert conn.status == 200
    invited = json(conn)["member"]
    assert invited["role"] == "admin"
    assert invited["team_workspace"]["status"] == "pending_signup"
    assert invited["team_workspace"]["initial_cap_credits"] == 3_000_000
    new_id = invited["bft_user_id"]

    conn =
      call!(:patch, members_path(owner, "/#{new_id}/role"), owner.token, %{"role" => "member"})

    assert conn.status == 200
    assert bft_role(org, new_id) == "member"

    conn =
      call!(:patch, members_path(owner, "/#{new_id}/cap"), owner.token, %{"cap_credits" => 1})

    assert json(conn)["member"]["team_workspace"]["initial_cap_credits"] == 1

    # Suspend a colleague's workspace; they stay in the org.
    member_id = member.bft_user.id
    conn = call!(:delete, members_path(owner, "/#{member_id}/binding"), owner.token)
    assert conn.status == 200
    assert json(conn)["member"]["team_workspace"]["status"] == "unbound"
    assert bft_role(org, member_id) == "member"
    assert json(conn)["sync"] == "converged"
    assert {:ok, %{"status" => "suspended"}} = Workspaces.get(member.ws["id"])

    conn = call!(:delete, members_path(owner, "/#{new_id}"), owner.token)
    assert conn.status == 200
    assert json(conn)["removed"]["bft_user_id"] == new_id

    sources =
      BridgeForTeams.Repo.all(
        from(a in AuditLog,
          where: a.org_id == ^org.id and like(a.action, "org_member.%"),
          select: a.metadata["source"]
        )
      )

    assert length(sources) >= 5
    assert Enum.all?(sources, &(&1 == "comma_client"))
  end

  test "the seat checkout and invite endpoints enforce the current organization headcount", ctx do
    %{org: org, owner: owner, member: member} = ctx

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET teams_self_serve = true WHERE id = $1",
      [org.billing_account_id]
    )

    previous_base_url = SystemsRuntime.get_env(:salix_web, :public_base_url)
    on_exit(fn -> SystemsRuntime.put_env(:salix_web, :public_base_url, previous_base_url) end)

    path = fn actor -> "/v1/comma/workspaces/#{actor.ws["id"]}/team-admin/seats/checkout" end

    SystemsRuntime.put_env(:salix_web, :public_base_url, nil)

    assert %{status: 503} =
             unavailable = call!(:post, path.(owner), owner.token, %{"quantity" => 3})

    assert json(unavailable)["error"] == "team_seat_return_url_unavailable"
    SystemsRuntime.put_env(:salix_web, :public_base_url, "https://comma.example.com")

    assert call!(:post, path.(member), member.token, %{"quantity" => 3}).status == 403

    conn = call!(:post, path.(owner), owner.token, %{"quantity" => 3})
    assert {conn.status, json(conn)["error"]} == {409, "team_seat_price_not_configured"}

    assert {:ok, _} =
             BillingCommerce.sync_local_pricing_catalog(
               BridgeForTeams.TeamWorkspaceSeats.catalog()
             )

    {package, version, lookup} = BillingCore.TeamsAccess.self_serve_seat_product()

    assert {:ok, _} =
             BillingCommerce.put_provider_price(%{
               package_code: package,
               package_version: version,
               provider_lookup_key: lookup,
               provider: "stripe",
               provider_price_id: "price_comma_team_test",
               currency: "usd",
               amount_minor: 8_000
             })

    assert %{status: 402} = checkout = call!(:post, path.(owner), owner.token, %{"quantity" => 2})

    assert json(checkout) == %{
             "error" => "team_seat_limit_reached",
             "seat_limit" => 2,
             "occupied_seats" => 3
           }

    for {key, value} <- [stripe_api: SeatStripe, secret_key: "sk_test_comma_team"] do
      previous = SystemsRuntime.get_env(:billing_stripe, key)
      on_exit(fn -> SystemsRuntime.put_env(:billing_stripe, key, previous) end)
      SystemsRuntime.put_env(:billing_stripe, key, value)
    end

    assert %{status: 200} = checkout = call!(:post, path.(owner), owner.token, %{"quantity" => 3})
    assert json(checkout)["url"] == "https://checkout.stripe.test/seats"

    assert [[%{"tax_behavior" => "exclusive", "billing_mode" => "classic"}]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT subscription_checkout->'request' FROM billing_accounts WHERE id = $1",
               [org.billing_account_id]
             ).rows

    assert %{status: 402} =
             invite =
             call!(:post, members_path(owner), owner.token, %{"email" => "fourth@example.com"})

    assert json(invite) == %{
             "error" => "team_seat_limit_reached",
             "seat_limit" => 0,
             "occupied_seats" => 3
           }

    assert BridgeForTeams.Memberships.count_org_members(org.id) == 3
  end

  test "refusals map to stable statuses", ctx do
    %{org: org, owner: owner, admin: admin, member: member} = ctx

    assert %{status: 403, resp_body: body} =
             call!(:post, members_path(member), member.token, %{"email" => "x@acme.test"})

    assert Jason.decode!(body)["error"] == "insufficient_role"

    conn =
      call!(:patch, members_path(admin, "/#{owner.bft_user.id}/role"), admin.token, %{
        "role" => "member"
      })

    assert {conn.status, json(conn)["error"]} == {403, "owner_required"}

    conn =
      call!(:patch, members_path(owner, "/#{owner.bft_user.id}/role"), owner.token, %{
        "role" => "admin"
      })

    assert {conn.status, json(conn)["error"]} == {409, "last_owner"}

    conn = call!(:delete, members_path(admin, "/#{admin.bft_user.id}"), admin.token)
    assert {conn.status, json(conn)["error"]} == {409, "cannot_target_self"}

    conn = call!(:post, members_path(owner), owner.token, %{"email" => "nope"})
    assert {conn.status, json(conn)["error"]} == {422, "invalid_email"}

    conn = call!(:delete, members_path(owner, "/#{SystemsRuntime.Proc.uuid()}"), owner.token)
    assert {conn.status, json(conn)["error"]} == {404, "member_not_found"}

    SystemsRuntime.put_env(:bridge_for_teams_core, :team_workspace_admin_invite_limit,
      burst: 1,
      per_seconds: 86_400
    )

    assert call!(:post, members_path(admin), admin.token, %{"email" => "a-#{uniq()}@acme.test"}).status ==
             200

    conn = call!(:post, members_path(admin), admin.token, %{"email" => "b-#{uniq()}@acme.test"})
    assert {conn.status, json(conn)["error"]} == {429, "rate_limited"}

    # A demotion in CFT refuses the very next write.
    {:ok, _} = BridgeForTeams.Memberships.put_org_member(org.id, admin.bft_user.id, "member")
    conn = call!(:delete, members_path(admin, "/#{member.bft_user.id}/binding"), admin.token)
    assert {conn.status, json(conn)["error"]} == {403, "insufficient_role"}

    # CFT without the write callbacks fails closed.
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, OlderBridge)
    conn = call!(:delete, members_path(owner, "/#{member.bft_user.id}"), owner.token)
    assert {conn.status, json(conn)["error"]} == {503, "bft_subsystem_unavailable"}
  end

  defp put_avatar!(%{user: user}, avatar_id) do
    Repo.insert!(%Comma.Accounts.UserAvatar{
      id: avatar_id,
      user_id: user["id"],
      object_key: "users/#{user["id"]}/#{avatar_id}.png",
      content_type: "image/png",
      byte_size: 10,
      status: "active"
    })

    Repo.get!(Comma.Accounts.User, user["id"])
    |> Ecto.Changeset.change(avatar_id: avatar_id)
    |> Repo.update!()
  end

  test "each member row names the avatar of their active Team Workspace, and it reads", ctx do
    %{owner: owner, admin: admin, member: member} = ctx
    previous = SystemsRuntime.get_env(:comma_core, :profile_avatar)
    SystemsRuntime.put_env(:comma_core, :profile_avatar, adapter: AvatarStorage, bucket: "test")
    on_exit(fn -> SystemsRuntime.put_env(:comma_core, :profile_avatar, previous) end)

    put_avatar!(owner, "avt_owner")
    put_avatar!(member, "avt_member")
    # Invited, not joined: no active Team Workspace, so no face.
    conn = call!(:post, members_path(owner), owner.token, %{"email" => "new-#{uniq()}@acme.test"})
    invited = json(conn)["member"]["bft_user_id"]

    for viewer <- [owner, member] do
      conn = call!(:get, members_path(viewer), viewer.token)
      assert conn.status == 200
      rows = Map.new(json(conn)["members"], &{&1["bft_user_id"], &1["avatar"]})

      assert rows[owner.bft_user.id] == %{
               "workspace_id" => owner.ws["id"],
               "avatar_id" => "avt_owner"
             }

      assert rows[member.bft_user.id] == %{
               "workspace_id" => member.ws["id"],
               "avatar_id" => "avt_member"
             }

      assert Map.fetch!(rows, admin.bft_user.id) == nil
      assert Map.fetch!(rows, invited) == nil
    end

    # The owner reads the member's face where the row says.
    face =
      call!(
        :get,
        "/v1/comma/workspaces/#{owner.ws["id"]}/team-colleagues/#{member.ws["id"]}/avatar/avt_member",
        owner.token
      )

    assert face.status == 200
    assert face.resp_body == "png:users/#{member.user["id"]}/avt_member.png"
  end
end
