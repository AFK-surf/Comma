defmodule CommaWeb.TeamWorkspacesWebTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  import Plug.Test
  import Plug.Conn

  alias Comma.Data.{TaskRequest, TaskRequestGrant, Workspace}
  alias Comma.{Repo, TeamWorkspaces, Workspaces}
  alias CommaWeb.{CftBridgeTools, Router, TaskRequestReceipts, TaskRequestTools}
  alias SalixStore.Ids

  defmodule FakeCftBridge do
    @behaviour Comma.Ports.CftBridge

    def set_handler(fun), do: Process.put({__MODULE__, :handler}, fun)
    defp call(op, args), do: Process.get({__MODULE__, :handler}).(op, args)

    @impl true
    def claim_pending_bindings(uid, email), do: call(:claim_pending_bindings, {uid, email})
    @impl true
    def list_pending_invitations(uid), do: call(:list_pending_invitations, uid)
    @impl true
    def check_org_slug_availability(uid, slug),
      do: call(:check_org_slug_availability, {uid, slug})

    @impl true
    def accept_member_binding(params), do: call(:accept_member_binding, params)
    @impl true
    def decline_member_binding(params), do: call(:decline_member_binding, params)
    @impl true
    def notify_member_account_deleted(params), do: call(:notify_member_account_deleted, params)
    @impl true
    def resolve_verified_member_binding(params), do: call(:resolve_member_binding, params)
    @impl true
    def verify_receipt_delivery(params), do: call(:verify_receipt_delivery, params)
    @impl true
    def list_active_org_bindings(org_id), do: call(:list_active_org_bindings, org_id)
    @impl true
    def list_accessible_swarms(org_id, bft_uid),
      do: call(:list_accessible_swarms, {org_id, bft_uid})

    @impl true
    def send_to_swarm(org_id, bft_uid, swarm_id, payload),
      do: call(:send_to_swarm, {org_id, bft_uid, swarm_id, payload})

    @impl true
    def create_self_serve_team_workspace(principal, params),
      do: call(:create_self_serve_team_workspace, {principal, params})

    @impl true
    def sole_owner_orgs_for_comma_user(uid), do: call(:sole_owner_orgs_for_comma_user, uid)

    @impl true
    def get_org_icon(org_id), do: call(:get_org_icon, org_id)

    @impl true
    def record_colleague_block(params), do: call(:record_colleague_block, params)
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      if SystemsRuntime.Proc.whereis(BillingCore.Repo),
        do: Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :auto)

      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)

      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    end)

    :ok
  end

  defp unique(prefix), do: "#{prefix}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

  defp create_user_and_token!(prefix) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{unique(prefix)}@comma.test"})
    {:ok, session} = Comma.Accounts.create_session(user["id"], [])
    {user, session["token"]}
  end

  defp provision_active_team!(user, org_id, org_name, bft_uid, tenant_id \\ Ids.new_tenant_id()) do
    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: org_name,
        org_salix_tenant_id: tenant_id,
        bft_user_id: bft_uid,
        comma_user_id: user["id"],
        binding_id: "bnd_#{bft_uid}",
        binding_version: 1
      })

    from(w in Workspace, where: w.id == ^ws["id"]) |> Repo.update_all(set: [status: "active"])
    {:ok, active} = Workspaces.get(ws["id"])
    active
  end

  defp call_router(method, path, token, body \\ nil) do
    conn =
      conn(method, path, if(body, do: Jason.encode!(body), else: ""))
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")

    Router.call(conn, Router.init([]))
  end

  test "Workspace grants preserve personal and organization admission and shared reads" do
    {owner, token} = create_user_and_token!("capability_owner")
    {other, other_token} = create_user_and_token!("capability_other")
    {:ok, standard} = Workspaces.create_for_user(owner["id"], %{"name" => "Personal"})
    {:ok, guest} = Workspaces.create_guest_for_user(owner["id"], Ids.new_tenant_id())
    team = provision_active_team!(owner, unique("capability_org"), "Example", "bft_capability")

    personal =
      ~w(personal_billing personal_llm_accounts local_computers voice personal_im
                  public_shares external_collaboration external_task_requests)a

    shared_recommendations = [:personal_recommendations]

    org = ~w(org_billing org_model_policy org_task_requests team_admin)a

    for workspace <- [standard, guest, team] do
      id = workspace["id"]
      from(w in Workspace, where: w.id == ^id) |> Repo.update_all(set: [status: "active"])
      team? = workspace["kind"] == "team"

      for capability <- [:workspace | personal ++ shared_recommendations ++ org] do
        expected =
          cond do
            capability in [:workspace | shared_recommendations] -> :ok
            capability in personal and not team? -> :ok
            capability in org and team? -> :ok
            capability == :personal_billing -> {:error, :team_workspace_billing_managed_by_org}
            capability == :team_admin -> {:error, :not_team_workspace}
            true -> {:error, :forbidden}
          end

        case expected do
          :ok ->
            assert {:ok, %{"id" => ^id}} =
                     Workspaces.authorize_capability(owner, %{}, id, capability)

          error ->
            assert Workspaces.authorize_capability(owner, %{}, id, capability) == error
        end
      end

      assert {:error, :forbidden} =
               Workspaces.authorize_capability(owner, %{}, id, :unclassified)

      assert {:error, :forbidden} =
               Workspaces.authorize_capability(other, %{}, id, :personal_billing)

      path = "/v1/comma/workspaces/#{id}"
      assert call_router(:get, path <> "/billing/summary", token).status == 200
      assert call_router(:get, path <> "/subscription-accounts", token).status == 200
      assert call_router(:get, path <> "/subscription-accounts", other_token).status == 403
      assert call_router(:get, path <> "/not-a-route", token).status == 404
    end

    assert {:error, :not_found} =
             Workspaces.authorize_capability(owner, %{}, "wsp_missing", :personal_billing)

    assert call_router(:get, "/v1/comma/workspaces/wsp_missing/subscription-accounts", token).status ==
             404
  end

  test "a Team Workspace cannot install a still.fail station" do
    {owner, token} = create_user_and_token!("station_owner")
    team = provision_active_team!(owner, unique("station_org"), "Example", "bft_station")
    tenant_id = team["salix_tenant_id"]
    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "Example", "product" => "cft"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(%{"name" => "Example"}, tenant_id, group_id)

    path = "/v1/comma/workspaces/#{team["id"]}/plugins/stillfail/install"

    response = call_router(:post, path, token, %{"contract" => "unified_v1"})
    assert response.status == 403
    assert Jason.decode!(response.resp_body)["error"] == "forbidden"
  end

  test "Workspace routes require an explicit policy at registration" do
    assert_raise ArgumentError, ~r/declare a Workspace authorization policy/, fn ->
      CommaWeb.WorkspaceRoutes.route_options!("/v1/comma/workspaces/:workspace_id/future", [])
    end
  end

  test "all 8 personal billing endpoints return 403 team_workspace_billing_managed_by_org and summary returns managed_by_org" do
    {user, token} = create_user_and_token!("bill_web")
    org_id = unique("org_bill")
    team_ws = provision_active_team!(user, org_id, "Bill Corp", "bft_bill")

    endpoints = [
      "/v1/comma/workspaces/#{team_ws["id"]}/billing/checkout",
      "/v1/comma/workspaces/#{team_ws["id"]}/billing/portal",
      "/v1/comma/workspaces/#{team_ws["id"]}/billing/subscription/change",
      "/v1/comma/workspaces/#{team_ws["id"]}/billing/subscription/preview",
      "/v1/comma/workspaces/#{team_ws["id"]}/billing/subscription/cancel",
      "/v1/comma/workspaces/#{team_ws["id"]}/billing/store/intent",
      "/v1/comma/workspaces/#{team_ws["id"]}/billing/store/transactions",
      "/v1/comma/workspaces/#{team_ws["id"]}/billing/redeem"
    ]

    for path <- endpoints do
      conn = call_router(:post, path, token, %{})
      assert conn.status == 403, "expected 403 for #{path}, got #{conn.status}: #{conn.resp_body}"
      assert Jason.decode!(conn.resp_body)["error"] == "team_workspace_billing_managed_by_org"
    end

    summary_conn =
      call_router(:get, "/v1/comma/workspaces/#{team_ws["id"]}/billing/summary", token)

    assert summary_conn.status == 200
    body = Jason.decode!(summary_conn.resp_body)
    assert body["workspace_kind"] == "team"
    assert body["org_id"] == org_id
    assert body["org_name"] == "Bill Corp"
    assert body["managed_by_org"] == true
    assert body["active_grants"] == []
    assert body["active_subscription"] == nil
    assert body["team_pool"]["org_id"] == org_id
    assert body["team_pool"]["pool_total_credits"] == 0
    assert body["team_pool"]["pool_used_credits"] == 0
    assert body["team_pool"]["pool_remaining_credits"] == 0
    assert body["team_pool"]["purchased_seats"] == 0
    assert body["team_pool"]["member_cap_credits"] == 80_000_000
    assert body["team_pool"]["member_used_credits"] == 0
    assert body["team_pool"]["member_remaining_credits"] == 80_000_000
    assert body["team_pool"]["effective_remaining_credits"] == 0
    assert Map.has_key?(body["team_pool"], "period_start")
    assert Map.has_key?(body["team_pool"], "period_end")

    # Verify colleague list & connect Contract B shape
    {colleague, _ctoken} = create_user_and_token!("bill_colleague")

    colleague_ws =
      provision_active_team!(
        colleague,
        org_id,
        "Bill Corp",
        "bft_colleague",
        team_ws["salix_tenant_id"]
      )

    colleagues_conn =
      call_router(:get, "/v1/comma/workspaces/#{team_ws["id"]}/team-colleagues", token)

    assert colleagues_conn.status == 200

    assert %{
             "colleagues" => [
               %{
                 "bft_user_id" => "bft_colleague",
                 "comma_user_id" => colleague_uid,
                 "workspace_id" => colleague_ws_id,
                 "connected" => false
               }
             ]
           } = Jason.decode!(colleagues_conn.resp_body)

    assert colleague_uid == colleague["id"]
    assert colleague_ws_id == colleague_ws["id"]

    connect_conn =
      call_router(
        :post,
        "/v1/comma/workspaces/#{team_ws["id"]}/team-colleagues/connect",
        token,
        %{"colleague_workspace_id" => colleague_ws["id"]}
      )

    assert connect_conn.status == 200
    assert %{"grant" => %{"mode" => "review"}} = Jason.decode!(connect_conn.resp_body)
  end

  test "a member's billing summary counts the team pool in the current service window, as the admin console does" do
    {user, token} = create_user_and_token!("pool_window")
    org_id = unique("org_pool_window")
    team_ws = provision_active_team!(user, org_id, "Window Corp", "bft_pool_window")
    pool = BillingCore.TeamWorkspacePools.pool_billing_account_id(org_id)
    now = SystemsClock.utc_now()
    period_start = DateTime.add(now, -3_600)
    period_end = DateTime.add(now, 25 * 86_400)

    # A grant carried over from earlier windows, 60M of it used there, and a
    # prepaid pack.
    for {key, credits, expires_at} <- [
          {"carried", 100_000_000, DateTime.add(now, 40 * 86_400)},
          {"prepaid", 50_000_000, nil}
        ] do
      {:ok, _} =
        BillingCore.Credits.issue_grant(%{
          repo: BillingCore.Repo,
          billing_account_id: pool,
          credits: credits,
          valid_from: DateTime.add(now, -60 * 86_400),
          expires_at: expires_at,
          source_type: "manual_contract",
          source_id: "test:#{org_id}:#{key}",
          source_event_id: "test:#{org_id}:#{key}",
          idempotency_key: "test:#{org_id}:#{key}"
        })
    end

    sql! = &Ecto.Adapters.SQL.query!(BillingCore.Repo, &1, &2)

    sql!.(
      "UPDATE credit_grants SET remaining_credits = 40000000 WHERE source_id = $1",
      ["test:#{org_id}:carried"]
    )

    sql!.(
      """
      INSERT INTO team_workspace_pool_windows
        (id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at)
      VALUES ($1, $2, $3, 0, $4, $5, $6)
      """,
      ["tpw_#{org_id}", org_id, pool, period_start, period_end, now]
    )

    sql!.(
      """
      INSERT INTO team_workspace_member_usage_windows
        (org_id, bft_user_id, window_id, member_billing_account_id, period_start, period_end,
         used_credits, pool_debited_credits, updated_at)
      VALUES ($1, 'bft_pool_window', $2, $3, $4, $5, 7000000, 7000000, $6)
      """,
      [org_id, "tpw_#{org_id}", team_ws["billing_account_id"], period_start, period_end, now]
    )

    conn = call_router(:get, "/v1/comma/workspaces/#{team_ws["id"]}/billing/summary", token)
    assert conn.status == 200
    team_pool = Jason.decode!(conn.resp_body)["team_pool"]

    {:ok, %{pool: admin}} = BillingCore.TeamWorkspacePools.get_org_usage_snapshot(org_id, now)

    assert team_pool["pool_used_credits"] == admin.used_credits
    assert team_pool["pool_used_credits"] == 7_000_000
    assert team_pool["pool_remaining_credits"] == 90_000_000
    assert team_pool["pool_total_credits"] == 97_000_000
    assert team_pool["pool_prepaid_credits"] == 50_000_000

    assert {:ok, start_at, 0} = DateTime.from_iso8601(team_pool["period_start"])
    assert {:ok, end_at, 0} = DateTime.from_iso8601(team_pool["period_end"])
    assert DateTime.compare(start_at, period_start) == :eq
    assert DateTime.compare(end_at, period_end) == :eq
  end

  test "a member's billing summary reads seats from the org's own account" do
    billing_sql! = &Ecto.Adapters.SQL.query!(BillingCore.Repo, &1, &2)

    own_account! = fn org_id, account_id ->
      :ok =
        BillingCore.Accounts.ensure_account(%{
          repo: BillingCore.Repo,
          billing_account_id: account_id,
          surface: "bridge",
          product_owner_type: "organization",
          product_owner_id: org_id
        })
    end

    summary = fn org_id, prefix ->
      {user, token} = create_user_and_token!(prefix)
      team_ws = provision_active_team!(user, org_id, "Seats Corp", "bft_" <> prefix)
      conn = call_router(:get, "/v1/comma/workspaces/#{team_ws["id"]}/billing/summary", token)
      assert conn.status == 200
      Jason.decode!(conn.resp_body)["team_pool"]
    end

    # An unmanaged org has no seat licensing; that is not a billing outage.
    unmanaged = unique("org_seats_unmanaged")
    own_account!.(unmanaged, BillingCore.TeamWorkspacePools.org_billing_account_id(unmanaged))

    assert %{"purchased_seats" => nil, "seats_unavailable" => false} =
             summary.(unmanaged, "seats_unmanaged")

    # A legacy org's seats are paid on its `bridge-ba-*` account.
    legacy = unique("org_seats_legacy")
    legacy_account = "bridge-ba-" <> legacy
    own_account!.(legacy, legacy_account)
    now = SystemsClock.utc_now()

    billing_sql!.(
      "UPDATE billing_accounts SET teams_subscription_required = true WHERE id = $1",
      [legacy_account]
    )

    billing_sql!.(
      """
      INSERT INTO billing_packages (code, surface, name, status, inserted_at, updated_at)
      VALUES ('bridge_teams_seat_quarterly', 'bridge', 'Teams', 'active', now(), now())
      ON CONFLICT (code) DO NOTHING
      """,
      []
    )

    billing_sql!.(
      """
      INSERT INTO billing_package_versions (
        id, package_code, version, surface, kind, billing_period, grant_credits,
        grant_period, currency, amount_minor, usage_policy, effective_at, status, inserted_at
      ) VALUES (
        'pkgv_bridge_teams_2026_11', 'bridge_teams_seat_quarterly', '2026-11', 'bridge',
        'subscription', 'quarter', 0, 'current_period', 'usd', 24000, '{}'::jsonb,
        '2026-01-01 00:00:00Z'::timestamptz, 'active', now()
      )
      ON CONFLICT (package_code, version) DO NOTHING
      """,
      []
    )

    billing_sql!.(
      """
      INSERT INTO billing_subscriptions (
        id, billing_account_id, surface, product_owner_type, product_owner_id,
        package_code, package_version, source_type, source_id, source_event_id,
        idempotency_key, source_metadata, status, inserted_at, updated_at
      ) VALUES ($1, $2, 'bridge', 'organization', $3, 'bridge_teams_seat_quarterly', '2026-11',
        'stripe_subscription', $1, $1, $1, '{}'::jsonb, 'active', now(), now())
      """,
      ["sub_" <> legacy, legacy_account, legacy]
    )

    billing_sql!.(
      """
      INSERT INTO billing_subscription_cycles (
        id, subscription_id, billing_account_id, package_code, package_version,
        cycle_key, period_start, period_end, grant_idempotency_key,
        source_event_id, grant_source_type, source_metadata, status, inserted_at, updated_at
      ) VALUES ($1, $2, $3, 'bridge_teams_seat_quarterly', '2026-11', $1, $4, $5, $1, $1,
        'subscription_cycle', $6::jsonb, 'issued', now(), now())
      """,
      [
        "cycle_" <> legacy,
        "sub_" <> legacy,
        legacy_account,
        DateTime.add(now, -3_600, :second),
        DateTime.add(now, 86_400, :second),
        %{"payment_sources" => %{"pay_1" => %{"state" => "paid", "teams_seats" => 7}}}
      ]
    )

    assert %{"purchased_seats" => 7, "seats_unavailable" => false} =
             summary.(legacy, "seats_legacy")

    # Provisioning the member recorded the pool on the org's own account.
    assert BillingCore.TeamWorkspacePools.pool_org_billing_account_id(BillingCore.Repo, legacy) ==
             legacy_account
  end

  # Serves one avatar image, whatever its key.
  defmodule AvatarStorage do
    @moduledoc false
    @behaviour Comma.ProfileAvatar.Storage

    def start_put(_key, _content_type), do: {:error, :unused}
    def finish_put(_url, _path, _content_type, _size), do: {:error, :unused}
    def cancel_put(_url), do: :ok
    def get(_key), do: {:ok, "avatar-png"}
    def delete(_key), do: :ok
  end

  test "a colleague's avatar shows on People before the account connects to them" do
    previous = SystemsRuntime.get_env(:comma_core, :profile_avatar)
    SystemsRuntime.put_env(:comma_core, :profile_avatar, adapter: AvatarStorage, bucket: "test")
    on_exit(fn -> SystemsRuntime.put_env(:comma_core, :profile_avatar, previous) end)

    {user, token} = create_user_and_token!("face_web")
    org_id = unique("org_face")
    team_ws = provision_active_team!(user, org_id, "Face Corp", "bft_face")
    {colleague, _} = create_user_and_token!("face_colleague")

    colleague_ws =
      provision_active_team!(
        colleague,
        org_id,
        "Face Corp",
        "bft_face_colleague",
        team_ws["salix_tenant_id"]
      )

    Repo.insert!(%Comma.Accounts.UserAvatar{
      id: "avt_face",
      user_id: colleague["id"],
      object_key: "users/#{colleague["id"]}/avt_face.png",
      content_type: "image/png",
      byte_size: 10,
      status: "active"
    })

    Repo.get!(Comma.Accounts.User, colleague["id"])
    |> Ecto.Changeset.change(avatar_id: "avt_face")
    |> Repo.update!()

    list = call_router(:get, "/v1/comma/workspaces/#{team_ws["id"]}/team-colleagues", token)

    assert %{"colleagues" => [%{"avatar_id" => "avt_face", "connected" => false}]} =
             Jason.decode!(list.resp_body)

    path =
      "/v1/comma/workspaces/#{team_ws["id"]}/team-colleagues/#{colleague_ws["id"]}/avatar/avt_face"

    face = call_router(:get, path, token)
    assert face.status == 200
    assert face.resp_body == "avatar-png"

    # Someone of another organization reads no face through their own Team Workspace.
    {stranger, stranger_token} = create_user_and_token!("face_stranger")
    stranger_ws = provision_active_team!(stranger, unique("org_other"), "Other", "bft_other")

    other =
      call_router(
        :get,
        "/v1/comma/workspaces/#{stranger_ws["id"]}/team-colleagues/#{colleague_ws["id"]}/avatar/avt_face",
        stranger_token
      )

    assert other.status == 404

    # A colleague who left the organization (Workspace suspended) is listed no more, nor is their face read.
    from(w in Workspace, where: w.id == ^colleague_ws["id"])
    |> Repo.update_all(set: [status: "suspended"])

    assert call_router(:get, path, token).status == 404
  end

  test "People's reads of a Team Workspace still being set up answer 202 workspace_provisioning, not 503" do
    {user, token} = create_user_and_token!("people_provisioning")

    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: unique("org_provisioning"),
        org_name: "Example Org",
        org_salix_tenant_id: Ids.new_tenant_id(),
        bft_user_id: "bft_provisioning",
        comma_user_id: user["id"],
        binding_id: "bnd_provisioning",
        binding_version: 1
      })

    assert ws["status"] == "provisioning"

    for path <- [
          "/v1/comma/workspaces/#{ws["id"]}/task-request-grants",
          "/v1/comma/task-request-targets?workspace_id=#{ws["id"]}"
        ] do
      conn = call_router(:get, path, token)
      assert conn.status == 202, path

      assert %{"error" => "workspace_provisioning", "retry_after_seconds" => wait} =
               Jason.decode!(conn.resp_body)

      assert is_integer(wait) and wait > 0
    end
  end

  test "a colleague sends to a Team Workspace without Connect, a block refuses them for good, and unblocking restores" do
    org_id = unique("org_block")
    {owner, owner_token} = create_user_and_token!("block_owner")
    {colleague, colleague_token} = create_user_and_token!("block_colleague")
    tenant = Ids.new_tenant_id()
    owner_ws = provision_active_team!(owner, org_id, "Example Org", unique("bft_owner"), tenant)

    colleague_ws =
      provision_active_team!(colleague, org_id, "Example Org", unique("bft_colleague"), tenant)

    test_pid = self()
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeCftBridge)

    FakeCftBridge.set_handler(fn :record_colleague_block, params ->
      send(test_pid, {:audit, params.action, params.comma_user_id})
      :ok
    end)

    targets = fn ->
      conn =
        call_router(
          :get,
          "/v1/comma/task-request-targets?workspace_id=#{colleague_ws["id"]}",
          colleague_token
        )

      assert conn.status == 200
      Jason.decode!(conn.resp_body)["data"]
    end

    send_to = fn grant_id, key ->
      call_router(
        :post,
        "/v1/comma/task-request-targets/#{URI.encode_www_form(grant_id)}/requests",
        colleague_token,
        %{
          "content" => "Review the sample sheet.",
          "client_request_id" => key,
          "sender_workspace_id" => colleague_ws["id"]
        }
      )
    end

    # No Connect: the owner's Team Workspace is already a target, and the first request makes its grant.
    assert [%{"grant_id" => implicit, "workspace" => %{"id" => owner_ws_id}}] = targets.()
    assert owner_ws_id == owner_ws["id"]
    first = send_to.(implicit, "req-1")
    assert first.status == 201
    assert %{"status" => "pending"} = Jason.decode!(first.resp_body)

    [%{"grant_id" => grant_id}] = targets.()
    refute grant_id == implicit

    # The owner blocks: the waiting request is declined, the grant is gone, and no way back in works.
    block =
      call_router(
        :post,
        "/v1/comma/workspaces/#{owner_ws["id"]}/task-request-blocks",
        owner_token,
        %{"user_id" => colleague["id"]}
      )

    assert block.status == 200
    assert_received {:audit, "blocked", owner_id}
    assert owner_id == owner["id"]

    assert [] = targets.()

    assert Repo.one!(
             from(r in TaskRequest,
               where: r.sender_user_id == ^colleague["id"],
               select: r.status
             )
           ) == "declined"

    assert send_to.(grant_id, "req-2").status == 404
    blocked = send_to.(implicit, "req-3")
    assert blocked.status == 403
    assert Jason.decode!(blocked.resp_body)["error"] == "task_request_blocked"

    reconnect =
      call_router(
        :post,
        "/v1/comma/workspaces/#{colleague_ws["id"]}/team-colleagues/connect",
        colleague_token,
        %{"colleague_workspace_id" => owner_ws["id"]}
      )

    assert reconnect.status == 403

    listed =
      call_router(:get, "/v1/comma/workspaces/#{owner_ws["id"]}/task-request-blocks", owner_token)

    assert [%{"id" => blocked_id}] = Jason.decode!(listed.resp_body)["data"]
    assert blocked_id == colleague["id"]

    # Unblocked, the colleague reaches the Workspace again.
    unblock =
      call_router(
        :delete,
        "/v1/comma/workspaces/#{owner_ws["id"]}/task-request-blocks/#{colleague["id"]}",
        owner_token
      )

    assert unblock.status == 200
    assert_received {:audit, "unblocked", _owner}
    assert [%{"grant_id" => again}] = targets.()
    assert send_to.(again, "req-4").status == 201
  end

  test "block persists across suspend/reactivate, broadcasts sent_changed, and unblocks even after colleague workspace deletion" do
    org_id = unique("org_block_lifecycle")
    {owner, owner_token} = create_user_and_token!("block_lc_owner")
    {colleague, colleague_token} = create_user_and_token!("block_lc_colleague")
    tenant = Ids.new_tenant_id()
    owner_bft = unique("bft_lc_o")
    colleague_bft = unique("bft_lc_c")
    owner_ws = provision_active_team!(owner, org_id, "Lifecycle Org", owner_bft, tenant)
    colleague_ws = provision_active_team!(colleague, org_id, "Lifecycle Org", colleague_bft, tenant)

    # Subscribe to colleague's org-scoped sent_changed PubSub topic before blocking (with 0 pending requests).
    :ok = Comma.TaskRequests.subscribe_sent(colleague, colleague_ws)

    assert call_router(
             :post,
             "/v1/comma/workspaces/#{owner_ws["id"]}/task-request-blocks",
             owner_token,
             %{"user_id" => colleague["id"]}
           ).status == 200

    colleague_id = colleague["id"]
    assert_received {:sent_task_requests_changed, ^colleague_id, {:org, ^org_id}}

    # Suspending and reactivating owner's Team Workspace preserves the blocked row.
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: owner_bft,
               binding_id: "bnd_#{owner_bft}",
               binding_version: 2
             })

    assert Repo.exists?(
             from(g in TaskRequestGrant,
               where:
                 g.workspace_id == ^owner_ws["id"] and g.grantee_user_id == ^colleague["id"] and
                   g.status == "blocked"
             )
           )

    # Reactivating owner's Team Workspace restores membership while preserving the blocked row.
    assert {:ok, _} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "Lifecycle Org",
               org_salix_tenant_id: tenant,
               bft_user_id: owner_bft,
               comma_user_id: owner["id"],
               binding_id: "bnd_#{owner_bft}",
               binding_version: 3
             })

    Repo.update_all(from(w in Workspace, where: w.id == ^owner_ws["id"]),
      set: [status: "active"]
    )

    # Even if colleague's Team Workspace is deleted, owner can still unblock the colleague.
    Repo.update_all(from(w in Workspace, where: w.id == ^colleague_ws["id"]),
      set: [status: "deleted"]
    )

    assert call_router(
             :delete,
             "/v1/comma/workspaces/#{owner_ws["id"]}/task-request-blocks/#{colleague["id"]}",
             owner_token
           ).status == 200

    refute Repo.exists?(
             from(g in TaskRequestGrant,
               where:
                 g.workspace_id == ^owner_ws["id"] and g.grantee_user_id == ^colleague["id"] and
                   g.status == "blocked"
             )
           )

    # Expired personal invites do not count toward the 100-grant limit.
    {:ok, personal} = Workspaces.create_for_user(colleague["id"], %{"name" => "Personal"})
    Repo.update_all(from(w in Workspace, where: w.id == ^personal["id"]), set: [status: "active"])
    past = DateTime.add(SystemsClock.utc_now(), -3600, :second)

    for i <- 1..100 do
      Repo.insert!(%TaskRequestGrant{
        id: unique("trg_exp_#{i}"),
        workspace_id: personal["id"],
        created_by: colleague["id"],
        status: "invited",
        mode: "review",
        daily_limit: 10,
        pending_limit: 5,
        invite_token: unique("tok_exp_#{i}"),
        invite_expires_at: past
      })
    end

    assert call_router(
             :post,
             "/v1/comma/workspaces/#{personal["id"]}/task-request-grants",
             colleague_token,
             %{}
           ).status == 201
  end

  test "only the owner of a Team Workspace blocks for it" do
    org_id = unique("org_block_owner")
    {owner, _owner_token} = create_user_and_token!("block_only_owner")
    {colleague, colleague_token} = create_user_and_token!("block_not_owner")
    tenant = Ids.new_tenant_id()
    owner_ws = provision_active_team!(owner, org_id, "Example Org", unique("bft_o"), tenant)

    _colleague_ws =
      provision_active_team!(colleague, org_id, "Example Org", unique("bft_c"), tenant)

    conn =
      call_router(
        :post,
        "/v1/comma/workspaces/#{owner_ws["id"]}/task-request-blocks",
        colleague_token,
        %{"user_id" => colleague["id"]}
      )

    assert conn.status in [403, 404]
  end

  test "team workspace rejects personal LLM subscription accounts, API keys and model discovery" do
    {user, token} = create_user_and_token!("byok_web")
    team_ws = provision_active_team!(user, unique("org_byok"), "Byok Corp", "bft_byok")
    base = "/v1/comma/workspaces/#{team_ws["id"]}"

    # An account already in the Team Workspace's tenant stays hidden: apps that
    # list accounts get an empty page.
    assert {:ok, _profile} =
             SalixAgent.AccountPool.create(team_ws["salix_tenant_id"], %{
               "credential_kind" => "provider_api_key",
               "source" => "custom",
               "api_key" => "sk-byok-team-secret",
               "base_url" => "https://models.example.test/v1",
               "protocol" => "chat_completions",
               "models" => ["byok-model"]
             })

    for path <- [base <> "/subscription-accounts", base <> "/subscription-accounts?view=profiles"] do
      conn = call_router(:get, path, token)
      assert conn.status == 200, "expected 200 for #{path}, got #{conn.status}: #{conn.resp_body}"
      assert Jason.decode!(conn.resp_body) == %{"accounts" => [], "next" => ""}
    end

    endpoints = [
      {:post, base <> "/subscription-accounts"},
      {:patch, base <> "/subscription-accounts/acct_1"},
      {:delete, base <> "/subscription-accounts/acct_1"},
      {:post, base <> "/subscription-accounts/acct_1/quota"},
      {:post, base <> "/subscription-accounts/acct_1/quota/reset"},
      {:post, base <> "/subscription-accounts/oauth"},
      {:post, base <> "/subscription-accounts/oauth/acct_1"},
      {:post, base <> "/model-discovery"}
    ]

    for {method, path} <- endpoints do
      conn = call_router(method, path, token, %{"api_key" => "sk-test"})

      assert conn.status == 403,
             "expected 403 for #{method} #{path}, got #{conn.status}: #{conn.resp_body}"

      assert Jason.decode!(conn.resp_body)["error"] == "forbidden"
    end
  end

  test "invitation endpoints degrade safely when BFT is unavailable and work when configured" do
    {user, token} = create_user_and_token!("inv_web")
    SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)

    conn = call_router(:get, "/v1/comma/me/team-workspace-invitations", token)
    assert conn.status == 200
    assert %{"invitations" => [], "degraded" => true} = Jason.decode!(conn.resp_body)

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeCftBridge)
    org_id = unique("org_inv")
    user_id = user["id"]

    FakeCftBridge.set_handler(fn
      :claim_pending_bindings, _ ->
        {:ok, 0}

      :list_pending_invitations, ^user_id ->
        {:ok,
         [
           %{
             "binding_id" => "bnd_1",
             "binding_version" => 1,
             "org_id" => org_id,
             "org_name" => "Invite Corp",
             "comma_email" => user["email"],
             "invited_at" => "2026-11-27T00:00:00Z"
           }
         ]}

      :accept_member_binding, %{comma_user_id: uid, binding_id: "bnd_1", binding_version: 1} ->
        {:ok, ws} =
          TeamWorkspaces.provision_for_member(%{
            org_id: org_id,
            org_name: "Invite Corp",
            org_salix_tenant_id: Ids.new_tenant_id(),
            bft_user_id: "bft_inv_1",
            comma_user_id: uid,
            binding_id: "bnd_1",
            binding_version: 1
          })

        {:ok, %{workspace_id: ws["id"]}}

      :decline_member_binding, %{binding_id: "bnd_2", binding_version: 1} ->
        :ok
    end)

    list_conn = call_router(:get, "/v1/comma/me/team-workspace-invitations", token)
    assert list_conn.status == 200

    assert %{"invitations" => [%{"binding_id" => "bnd_1"}], "degraded" => false} =
             Jason.decode!(list_conn.resp_body)

    accept_conn =
      call_router(
        :post,
        "/v1/comma/me/team-workspace-invitations/bnd_1/accept",
        token,
        %{"binding_version" => 1}
      )

    assert accept_conn.status == 200

    assert %{"workspace" => %{"kind" => "team", "org_id" => ^org_id}} =
             Jason.decode!(accept_conn.resp_body)

    decline_conn =
      call_router(
        :post,
        "/v1/comma/me/team-workspace-invitations/bnd_2/decline",
        token,
        %{"binding_version" => 1}
      )

    assert decline_conn.status == 200
    assert %{"status" => "declined"} = Jason.decode!(decline_conn.resp_body)
  end

  test "CFT TaskRequestTools rejects external_or_mixed audience (Vamo) and TaskRequestReceipts drops revoked receipts" do
    {alice, _token} = create_user_and_token!("cft_alice")
    org_id = unique("org_cft")
    team_ws = provision_active_team!(alice, org_id, "CFT Corp", "bft_cft_a")

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeCftBridge)

    origin = %{
      "provider" => "slack",
      "principal_ref" => %{"connect_id" => "cnt_slack_1", "subject_id" => "U_ALICE"},
      "agent_group_id" => "grp_cft_vamo",
      "source_message_id" => "msg_1",
      "tenant_id" => "tnt_#{org_id}",
      "provider_context" => %{"channel_id" => "C_VAMO", "thread_ts" => "1700.1"}
    }

    ctx = %{group_id: "grp_cft_vamo", tenant_id: "tnt_#{org_id}", acting: {:person, origin, nil}}

    # External/mixed audience (Vamo): refuses exposing employee directory
    FakeCftBridge.set_handler(fn :resolve_member_binding, params ->
      assert params.origin_thread_id == "1700.1"
      assert params.origin_message_ref["source_message_id"] == "msg_1"

      {:ok,
       %{
         org_id: org_id,
         bft_user_id: "bft_cft_a",
         comma_user_id: alice["id"],
         team_workspace_id: team_ws["id"],
         binding_id: "bnd_bft_cft_a",
         binding_version: 1,
         audience_scope: :external_or_mixed,
         can_access_group: true
       }}
    end)

    assert {:error, :external_audience_forbidden} = TaskRequestTools.targets(ctx)

    # Internal-only audience: allows own team workspace without grant
    FakeCftBridge.set_handler(fn :resolve_member_binding, _params ->
      {:ok,
       %{
         org_id: org_id,
         bft_user_id: "bft_cft_a",
         comma_user_id: alice["id"],
         team_workspace_id: team_ws["id"],
         binding_id: "bnd_bft_cft_a",
         binding_version: 1,
         audience_scope: :internal_only,
         can_access_group: true
       }}
    end)

    assert {:ok, %{"targets" => [%{"workspace_id" => ws_id, "own" => true}]}} =
             TaskRequestTools.targets(ctx)

    assert ws_id == team_ws["id"]

    # Late receipt delivery after project permission revoked: verify_receipt_delivery returns allowed: false -> dropped cleanly
    req =
      Repo.insert!(%TaskRequest{
        id: "trq_" <> unique("rcpt"),
        workspace_id: team_ws["id"],
        org_id: org_id,
        sender_user_id: alice["id"],
        client_request_id: unique("crid"),
        title: "Check report",
        content: "Check report",
        status: "accepted",
        task_status: "completed",
        task_reply: "Secret internal result",
        expires_at: DateTime.add(SystemsClock.timestamp(:utc_datetime_usec), 3600, :second),
        source: %{
          "group_id" => "grp_cft_internal",
          "provider" => "slack",
          "context" => %{"channel_id" => "C_INT", "thread_ts" => "1700.2"},
          "cft_org_id" => org_id,
          "cft_sender_bft_user_id" => "bft_cft_a",
          "cft_binding_id" => "bnd_bft_cft_a",
          "cft_binding_version" => 1,
          "cft_origin_thread_id" => "1700.2",
          "cft_audience_scope" => "internal_only"
        }
      })

    FakeCftBridge.set_handler(fn :verify_receipt_delivery, params ->
      assert params.org_id == org_id
      assert params.origin_thread_id == "1700.2"
      {:ok, %{allowed: false, reason: :project_role_revoked}}
    end)

    assert :ok =
             TaskRequestReceipts.perform(%Oban.Job{
               args: %{"request_id" => req.id, "tell" => true}
             })
  end

  test "CftBridgeTools only permits active team workspaces with closed comma_user principal" do
    {alice, _token} = create_user_and_token!("cft_tool")
    org_id = unique("org_tool")
    team_ws = provision_active_team!(alice, org_id, "Tool Corp", "bft_tool_a")

    {:ok, boot} = Comma.WorkspaceBootstrap.ensure_default(alice["id"])
    personal_ws_id = boot["workspace"]["id"]

    from(w in Workspace, where: w.id == ^personal_ws_id)
    |> Repo.update_all(set: [status: "active"])

    {:ok, personal_ws} = Workspaces.get(personal_ws_id)

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeCftBridge)

    FakeCftBridge.set_handler(fn
      :list_accessible_swarms, {^org_id, "bft_tool_a"} ->
        {:ok, [%{"id" => "swm_1", "name" => "Engineering"}]}
    end)

    origin = %{"principal_ref" => %{"subject_id" => alice["id"]}}

    assert {:ok, %{"swarms" => [%{"id" => "swm_1"}]}} =
             CftBridgeTools.swarms(%{
               group_id: team_ws["default_group_id"],
               acting: {:person, origin, nil}
             })

    # Personal workspace is forbidden
    assert {:error, :forbidden} =
             CftBridgeTools.swarms(%{
               group_id: personal_ws["default_group_id"],
               acting: {:person, origin, nil}
             })

    # The owner's id without a person-authored seal, or under a schedule,
    # does not command the tool.
    for unsealed <- [
          %{
            "provider" => "internal",
            "participant_id" => alice["id"],
            "source_actor_type" => "agent"
          },
          %{
            "provider" => "slack",
            "participant_id" => alice["id"],
            "source_actor_type" => "user"
          },
          %{
            "provider" => "schedule",
            "authority" => %{
              "integrity" => "command",
              "principal" => "schedule|sch_1|comma_user|" <> alice["id"]
            }
          }
        ] do
      assert {:error, :forbidden} =
               CftBridgeTools.swarms(%{
                 group_id: team_ws["default_group_id"],
                 acting: {:person, unsealed, nil}
               })
    end
  end

  test "CommaWeb.Application injects default CftBridge adapters on startup" do
    assert Comma.Ports.CftBridge.impl() == Comma.Ports.CftBridge.Erpc

    assert SystemsRuntime.get_env(:salix_agent, :cft_bridge_adapter_mod) ==
             CommaWeb.CftBridgeTools

    assert SystemsRuntime.get_env(:salix_voice, :metering_retry_mod) ==
             Comma.Workers.VoiceMeteringRetry
  end

  test "TaskRequestTools fails closed on BFT unavailable and TaskRequestReceipts binds recipient vs sender" do
    {alice, token_a} = create_user_and_token!("rcpt_a")
    {bob, _token_b} = create_user_and_token!("rcpt_b")
    org_id = unique("org_rcpt")
    ws_a = provision_active_team!(alice, org_id, "Rcpt Corp", "bft_rcpt_a")
    ws_b = provision_active_team!(bob, org_id, "Rcpt Corp", "bft_rcpt_b", ws_a["salix_tenant_id"])

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeCftBridge)

    # 1. GET /team-workspace-invitations triggers synchronous claim_pending_bindings
    parent = self()

    FakeCftBridge.set_handler(fn
      :claim_pending_bindings, {uid, email} ->
        send(parent, {:claimed, uid, email})
        {:ok, 1}

      :list_pending_invitations, _uid ->
        {:ok, []}
    end)

    conn = call_router(:get, "/v1/comma/me/team-workspace-invitations", token_a)
    assert conn.status == 200
    assert_received {:claimed, claimed_uid, _email}
    assert claimed_uid == alice["id"]

    # 2. Signal endpoint rejects team workspace with 403
    sig_conn =
      call_router(:get, "/v1/comma/workspaces/#{ws_a["id"]}/integrations/signal", token_a)

    assert sig_conn.status == 403

    # 3. TaskRequestTools fails closed when BFT is unreachable (never falls back to personal domain)
    FakeCftBridge.set_handler(fn :resolve_member_binding, params ->
      assert params.provider == "slack"
      assert params.provider_subject_type == "user_id"
      {:error, :bft_subsystem_unavailable}
    end)

    ctx = %{
      tenant_id: "ten_cft_offline",
      group_id: "grp_cft_offline",
      acting:
        {:person,
         %{
           "provider" => "slack",
           "source_message_id" => "msg_off",
           "agent_group_id" => "grp_cft_offline",
           "principal_ref" => %{"connect_id" => "conn_1", "subject_id" => "U_ALICE"},
           "provider_context" => %{"channel_id" => "C1", "thread_ts" => "1.1"}
         }, nil}
    }

    assert {:error, :bft_subsystem_unavailable} = TaskRequestTools.targets(ctx)

    # 3b. Paired :not_cft_org vs :not_member contract + Feishu sender_open_id derivation
    feishu_ctx = %{
      tenant_id: "ten_feishu_1",
      group_id: "grp_feishu_1",
      acting:
        {:person,
         %{
           "provider" => "feishu",
           "source_message_id" => "msg_fs",
           "agent_group_id" => "grp_feishu_1",
           "principal_ref" => %{"connect_id" => "conn_fs", "subject_id" => "ou_123"},
           "provider_context" => %{"chat_id" => "oc_1", "sender_open_id" => "ou_123"}
         }, nil}
    }

    FakeCftBridge.set_handler(fn :resolve_member_binding, params ->
      assert params.provider == "feishu"
      assert params.provider_subject_type == "open_id"
      {:error, :not_member}
    end)

    assert {:error, :not_member} = TaskRequestTools.targets(feishu_ctx)

    FakeCftBridge.set_handler(fn :resolve_member_binding, _params ->
      {:error, :not_cft_org}
    end)

    # :not_cft_org falls back to personal domain: conn_fs/ou_123 isn't linked, and with no
    # connect to send a private link through, the Router gets guidance and no link at all.
    assert {:ok, %{"status" => "link_required", "delivery" => "unavailable"} = guidance} =
             TaskRequestTools.targets(feishu_ctx)

    refute Jason.encode!(guidance) =~ "link="

    # 4. Alice -> Bob delegation snapshots recipient binding at send time;
    #    - when Bob's local workspace is still active at v1, BFT verify_receipt_delivery receives v1 snapshot
    #    - when Bob's local workspace is suspended or rebound to v2, receipt is dropped locally BEFORE calling BFT!
    {:ok, grant} =
      Comma.TaskRequests.ensure_org_colleague_grant(Repo.get!(Workspace, ws_b["id"]), alice["id"])

    {:ok, sent_view} =
      Comma.TaskRequests.send_request(
        alice,
        %{},
        grant["id"],
        %{"content" => "Delegated task", "client_request_id" => unique("crid")},
        org_id: org_id,
        source: %{
          "group_id" => "grp_cft_int",
          "provider" => "slack",
          "context" => %{"channel_id" => "C_INT", "thread_ts" => "1700.9"},
          "cft_org_id" => org_id,
          "cft_sender_bft_user_id" => "bft_rcpt_a",
          "cft_sender_binding_id" => "bnd_bft_rcpt_a",
          "cft_sender_binding_version" => 1,
          "cft_origin_thread_id" => "1700.9",
          "cft_audience_scope" => "internal_only"
        }
      )

    from(r in TaskRequest, where: r.id == ^sent_view["id"])
    |> Repo.update_all(set: [status: "accepted", task_status: "completed", task_reply: "Done"])

    # While Bob's local workspace still matches the v1 snapshot, verify_receipt_delivery receives both snapshots
    FakeCftBridge.set_handler(fn :verify_receipt_delivery, params ->
      send(parent, {:verify_receipt, params})
      {:ok, %{allowed: false}}
    end)

    assert :ok =
             TaskRequestReceipts.perform(%Oban.Job{
               args: %{"request_id" => sent_view["id"], "tell" => true}
             })

    assert_received {:verify_receipt, params}
    assert params.sender_bft_user_id == "bft_rcpt_a"
    assert params.sender_binding_id == "bnd_bft_rcpt_a"
    assert params.sender_binding_version == 1
    assert params.recipient_bft_user_id == "bft_rcpt_b"
    assert params.binding_id == "bnd_bft_rcpt_b"
    assert params.binding_version == 1

    # Once Bob's local workspace is suspended (e.g. account deletion before BFT async catches up),
    # receipt MUST drop locally even if BFT would still return allowed: true!
    from(w in Workspace, where: w.id == ^ws_b["id"])
    |> Repo.update_all(set: [status: "suspended"])

    FakeCftBridge.set_handler(fn :verify_receipt_delivery, _params ->
      flunk("must drop locally when recipient workspace is suspended")
    end)

    assert :ok =
             TaskRequestReceipts.perform(%Oban.Job{
               args: %{"request_id" => sent_view["id"], "tell" => true}
             })

    # Rebinding Bob's workspace in-place to binding_version 2 also drops the old v1 request locally
    from(w in Workspace, where: w.id == ^ws_b["id"])
    |> Repo.update_all(
      set: [status: "active", binding_id: "bnd_bft_rcpt_b_v2", binding_version: 2]
    )

    assert :ok =
             TaskRequestReceipts.perform(%Oban.Job{
               args: %{"request_id" => sent_view["id"], "tell" => true}
             })

    # Restore Bob to active v1, then suspend/rebind SENDER (Alice) locally:
    # receipt MUST ALSO drop locally without calling BFT!
    from(w in Workspace, where: w.id == ^ws_b["id"])
    |> Repo.update_all(set: [status: "active", binding_id: "bnd_bft_rcpt_b", binding_version: 1])

    from(w in Workspace, where: w.id == ^ws_a["id"])
    |> Repo.update_all(set: [status: "suspended"])

    FakeCftBridge.set_handler(fn :verify_receipt_delivery, _params ->
      flunk("must drop locally when sender workspace is suspended")
    end)

    assert :ok =
             TaskRequestReceipts.perform(%Oban.Job{
               args: %{"request_id" => sent_view["id"], "tell" => true}
             })

    from(w in Workspace, where: w.id == ^ws_a["id"])
    |> Repo.update_all(
      set: [status: "active", binding_id: "bnd_bft_rcpt_a_v2", binding_version: 2]
    )

    assert :ok =
             TaskRequestReceipts.perform(%Oban.Job{
               args: %{"request_id" => sent_view["id"], "tell" => true}
             })

    # 4b. Explicit invalid / blank / non-string provider_subject_type is preserved as-is
    #     (never normalized to nil or inferred) and mismatched sender_open_id != subject is NOT guessed
    invalid_type_ctx = %{
      tenant_id: "ten_feishu_2",
      group_id: "grp_feishu_2",
      acting:
        {:person,
         %{
           "provider" => "feishu",
           "provider_subject_type" => "bogus_type",
           "source_message_id" => "msg_bogus",
           "agent_group_id" => "grp_feishu_2",
           "principal_ref" => %{"connect_id" => "conn_fs", "subject_id" => "ou_999"},
           "provider_context" => %{"chat_id" => "oc_1", "sender_open_id" => "ou_999"}
         }, nil}
    }

    FakeCftBridge.set_handler(fn :resolve_member_binding, params ->
      assert params.provider_subject_type == "bogus_type"
      {:error, :invalid_subject_type}
    end)

    assert {:error, :invalid_subject_type} = TaskRequestTools.targets(invalid_type_ctx)

    blank_type_ctx =
      update_in(invalid_type_ctx, [:acting], fn {kind, origin, source} ->
        {kind, put_in(origin, ["provider_subject_type"], "   "), source}
      end)

    FakeCftBridge.set_handler(fn :resolve_member_binding, params ->
      assert params.provider_subject_type == ""
      {:error, :invalid_subject_type}
    end)

    assert {:error, :invalid_subject_type} = TaskRequestTools.targets(blank_type_ctx)

    non_string_type_ctx =
      update_in(invalid_type_ctx, [:acting], fn {kind, origin, source} ->
        {kind, put_in(origin, ["provider_subject_type"], 123), source}
      end)

    FakeCftBridge.set_handler(fn :resolve_member_binding, params ->
      assert params.provider_subject_type == 123
      {:error, :invalid_subject_type}
    end)

    assert {:error, :invalid_subject_type} = TaskRequestTools.targets(non_string_type_ctx)

    mismatch_ctx = %{
      tenant_id: "ten_feishu_3",
      group_id: "grp_feishu_3",
      acting:
        {:person,
         %{
           "provider" => "feishu",
           "source_message_id" => "msg_mm",
           "agent_group_id" => "grp_feishu_3",
           "principal_ref" => %{"connect_id" => "conn_fs", "subject_id" => "other_id"},
           "provider_context" => %{"chat_id" => "oc_1", "sender_open_id" => "ou_different"}
         }, nil}
    }

    FakeCftBridge.set_handler(fn :resolve_member_binding, params ->
      assert params.provider_subject_type == nil
      {:error, :not_member}
    end)

    assert {:error, :not_member} = TaskRequestTools.targets(mismatch_ctx)

    # 4c. GET /v1/comma/collaborations?workspace_id=... isolates team vs personal collaborations
    #     and TaskRequests.subscribe_sent isolates org vs personal SSE invalidations
    :ok = Comma.TaskRequests.subscribe_sent(alice, %{"kind" => "standard"})
    :ok = Comma.TaskRequests.subscribe_sent(alice, ws_a)

    collab_row =
      Repo.insert!(%Comma.Data.TaskCollaborator{
        id: "tcb_" <> unique("c"),
        workspace_id: ws_a["id"],
        group_id: ws_a["default_group_id"],
        conversation_id: "conv_" <> unique("c"),
        title: "Team Collab",
        host_user_id: alice["id"],
        user_id: bob["id"],
        status: "invited",
        inserted_at: SystemsClock.timestamp(:utc_datetime_usec),
        updated_at: SystemsClock.timestamp(:utc_datetime_usec)
      })

    # Bob without workspace_id sees personal domain only (does NOT see team collaboration)
    {_, token_b} = create_user_and_token!("collab_b_tok")
    _ = token_b
    {:ok, personal_list} = Comma.Collaborations.list(bob, %{})
    refute Enum.any?(personal_list, &(&1["id"] == collab_row.id))

    # Bob with team workspace_id DOES see Alice's team collaboration invite
    {:ok, team_list} = Comma.Collaborations.list(bob, %{}, workspace_id: ws_b["id"])
    assert Enum.any?(team_list, &(&1["id"] == collab_row.id))

    # 5. Org-domain request missing cft_* fields in source is dropped fail-closed (never calls BFT or delivers)
    incomplete_req =
      Repo.insert!(%TaskRequest{
        id: "trq_" <> unique("incomp"),
        workspace_id: ws_b["id"],
        org_id: org_id,
        sender_user_id: alice["id"],
        client_request_id: unique("crid"),
        title: "Missing cft source",
        content: "Missing cft source",
        status: "accepted",
        task_status: "completed",
        task_reply: "Should drop",
        expires_at: DateTime.add(SystemsClock.timestamp(:utc_datetime_usec), 3600, :second),
        source: %{
          "group_id" => "grp_cft_int",
          "provider" => "slack",
          "context" => %{"channel_id" => "C_INT", "thread_ts" => "1700.10"}
        }
      })

    FakeCftBridge.set_handler(fn :verify_receipt_delivery, _params ->
      flunk("must drop fail-closed before calling verify_receipt_delivery")
    end)

    assert :ok =
             TaskRequestReceipts.perform(%Oban.Job{
               args: %{"request_id" => incomplete_req.id, "tell" => true}
             })

    # 6. SalixClient.suspend_workspace_scope returns {:skip, :reactivated} when workspace has been reactivated
    assert {:skip, :reactivated} =
             CommaWeb.SalixClient.suspend_workspace_scope(%{
               "id" => ws_b["id"],
               "salix_tenant_id" => ws_b["salix_tenant_id"],
               "default_group_id" => ws_b["default_group_id"],
               "binding_version" => 0
             })
  end

  test "a sandbox L4ES holds suspended in an active Team Workspace enqueues its resumption once" do
    {user, _token} = create_user_and_token!("resume_fenced")
    ws = provision_active_team!(user, unique("org_rf"), "RF Corp", unique("bft_rf"))
    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    ws = Map.merge(ws, %{"salix_tenant_id" => tenant_id, "salix_group_id" => group_id})

    from(w in Workspace, where: w.id == ^ws["id"])
    |> Repo.update_all(
      set: [salix_tenant_id: ws["salix_tenant_id"], salix_group_id: ws["salix_group_id"]]
    )

    jobs = fn ->
      Repo.all(
        from(j in Oban.Job,
          where:
            j.worker == "Comma.Workers.TeamWorkspaceResumption" and
              j.args["workspace_id"] == ^ws["id"] and j.state == "available"
        )
      )
    end

    Repo.delete_all(
      from(j in Oban.Job, where: j.worker == "Comma.Workers.TeamWorkspaceResumption")
    )

    for _ <- 1..2 do
      assert :ok =
               CommaWeb.Coding.SandboxAdmission.resume_fenced(
                 ws["salix_tenant_id"],
                 ws["salix_group_id"]
               )
    end

    assert [_one] = jobs.()

    # A suspended one is left to its suspension.
    Repo.delete_all(
      from(j in Oban.Job, where: j.worker == "Comma.Workers.TeamWorkspaceResumption")
    )

    from(w in Workspace, where: w.id == ^ws["id"]) |> Repo.update_all(set: [status: "suspended"])

    :ok =
      CommaWeb.Coding.SandboxAdmission.resume_fenced(ws["salix_tenant_id"], ws["salix_group_id"])

    assert [] = jobs.()
  end

  test "Team Workspace suspension deletes the group's inbound and voice keys, and a late job spares keys minted after rebinding" do
    alias Salix.Control.{GroupApiKeys, Groups, Tenants}

    {user, _token} = create_user_and_token!("a4_keys")
    org_id = unique("org_a4")
    ws = provision_active_team!(user, org_id, "A4 Corp", unique("bft_a4"))

    {:ok, tenant} = Tenants.create(%{"name" => "A4 Team"})
    {:ok, group} = Groups.create(%{"name" => "A4 Seat"}, tenant["tenant_id"])
    tenant_id = tenant["tenant_id"]
    group_id = group["group_id"]

    from(w in Workspace, where: w.id == ^ws["id"])
    |> Repo.update_all(set: [salix_tenant_id: tenant_id, salix_group_id: group_id])

    # The same user's keys in another tenant's group (a personal workspace or
    # another organization's seat) are out of scope.
    {:ok, other_tenant} = Tenants.create(%{"name" => "A4 Personal"})
    {:ok, other_group} = Groups.create(%{"name" => "Personal"}, other_tenant["tenant_id"])

    mint = fn tenant_id, group_id, kind ->
      {:ok, %{"key" => raw}} =
        GroupApiKeys.create(
          group_id,
          tenant_id,
          %{"name" => "k"},
          "comma_user:" <> user["id"],
          kind
        )

      assert {:ok, _record} = GroupApiKeys.validate(raw)
      raw
    end

    inbound = mint.(tenant_id, group_id, "inbound")
    voice = mint.(tenant_id, group_id, "voice")
    other_inbound = mint.(other_tenant["tenant_id"], other_group["group_id"], "inbound")
    other_voice = mint.(other_tenant["tenant_id"], other_group["group_id"], "voice")

    set_seat = fn status, version ->
      from(w in Workspace, where: w.id == ^ws["id"])
      |> Repo.update_all(set: [status: status, binding_version: version])
    end

    suspend_job = fn version ->
      Comma.Workers.TeamWorkspaceSuspension.perform(%Oban.Job{
        args: %{
          "workspace_id" => ws["id"],
          "user_id" => user["id"],
          "binding_id" => "bnd_a4",
          "binding_version" => version
        }
      })
    end

    set_seat.("suspended", 2)
    assert :ok = suspend_job.(2)

    assert {:error, :unauthorized} = GroupApiKeys.validate(inbound)
    assert {:error, :unauthorized} = GroupApiKeys.validate(voice)
    assert {:ok, _record} = GroupApiKeys.validate(other_inbound)
    assert {:ok, _record} = GroupApiKeys.validate(other_voice)

    # Rebound at v3: a key minted now survives a replay of the v2 job, both
    # while the seat is active and after a later v4 suspension that has not
    # yet run its own job.
    set_seat.("active", 3)
    rebound_inbound = mint.(tenant_id, group_id, "inbound")
    rebound_voice = mint.(tenant_id, group_id, "voice")

    assert :ok = suspend_job.(2)
    assert {:ok, _record} = GroupApiKeys.validate(rebound_inbound)
    assert {:ok, _record} = GroupApiKeys.validate(rebound_voice)

    set_seat.("suspended", 4)
    assert :ok = suspend_job.(2)
    assert {:ok, _record} = GroupApiKeys.validate(rebound_inbound)
    assert {:ok, _record} = GroupApiKeys.validate(rebound_voice)

    assert :ok = suspend_job.(4)
    assert {:error, :unauthorized} = GroupApiKeys.validate(rebound_inbound)
    assert {:error, :unauthorized} = GroupApiKeys.validate(rebound_voice)
    assert {:ok, _record} = GroupApiKeys.validate(other_inbound)
  end

  describe "GET /v1/comma/me/team-workspaces/slug-availability" do
    @slug_path "/v1/comma/me/team-workspaces/slug-availability"

    test "returns the BFT verdict for the signed-in user" do
      {user, token} = create_user_and_token!("slug_web")
      SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeCftBridge)
      test_pid = self()

      FakeCftBridge.set_handler(fn :check_org_slug_availability, {uid, slug} ->
        send(test_pid, {:checked, uid, slug})

        case slug do
          " Acme " -> {:ok, %{slug: "acme", available: true, reason: nil}}
          "pricing" -> {:ok, %{slug: "pricing", available: false, reason: :reserved}}
          "spam" -> {:error, :rate_limited}
          "down" -> {:error, :rate_limiter_unavailable}
        end
      end)

      conn = call_router(:get, @slug_path <> "?slug=%20Acme%20", token)
      assert conn.status == 200

      assert Jason.decode!(conn.resp_body) == %{
               "slug" => "acme",
               "available" => true,
               "reason" => nil
             }

      user_id = user["id"]
      assert_received {:checked, ^user_id, " Acme "}

      conn = call_router(:get, @slug_path <> "?slug=pricing", token)
      assert conn.status == 200
      assert %{"available" => false, "reason" => "reserved"} = Jason.decode!(conn.resp_body)

      conn = call_router(:get, @slug_path <> "?slug=spam", token)
      assert conn.status == 429
      assert get_resp_header(conn, "retry-after") == ["2"]

      conn = call_router(:get, @slug_path <> "?slug=down", token)
      assert conn.status == 503

      conn = call_router(:get, @slug_path, token)
      assert conn.status == 400
      assert Jason.decode!(conn.resp_body)["error"] == "invalid_slug"
    end

    test "requires a signed-in registered user" do
      conn = Router.call(conn(:get, @slug_path <> "?slug=acme"), Router.init([]))
      assert conn.status == 401
      refute CommaWeb.GuestRoutes.allowed?("GET", @slug_path)
    end

    test "fails closed when BFT is not configured" do
      {_user, token} = create_user_and_token!("slug_web_down")
      SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)

      conn = call_router(:get, @slug_path <> "?slug=acme", token)
      assert conn.status == 503
      assert Jason.decode!(conn.resp_body)["error"] == "bft_subsystem_unavailable"
    end
  end

  describe "POST /v1/comma/me/team-workspaces" do
    @create_path "/v1/comma/me/team-workspaces"

    test "creates the Organization through CFT and returns the ready Team Workspace" do
      {user, token} = create_user_and_token!("create_web")
      SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeCftBridge)
      test_pid = self()
      org_id = unique("org_create")

      # CFT provisions the creator's Team Workspace through Comma, as `accept_member_binding/1` does.
      FakeCftBridge.set_handler(fn :create_self_serve_team_workspace, {principal, params} ->
        send(test_pid, {:create, principal, params})

        {:ok, ws} =
          TeamWorkspaces.provision_for_member(%{
            org_id: org_id,
            org_name: params.name,
            org_salix_tenant_id: Ids.new_tenant_id(),
            bft_user_id: "bft_create",
            comma_user_id: principal.comma_user_id,
            binding_id: "bnd_create",
            binding_version: 1
          })

        {:ok,
         %{
           org_id: org_id,
           org_name: params.name,
           org_slug: "acme-labs",
           billing_tier: "self_serve",
           role: "owner",
           binding_id: "bnd_create",
           binding_version: 1,
           workspace_id: ws["id"],
           workspace: ws
         }}
      end)

      conn =
        call_router(:post, @create_path, token, %{
          "name" => "Acme Labs",
          "slug" => "acme-labs",
          "idempotency_key" => "create-key-1"
        })

      assert conn.status == 201
      body = Jason.decode!(conn.resp_body)

      assert body["organization"] == %{
               "id" => org_id,
               "name" => "Acme Labs",
               "slug" => "acme-labs",
               "billing_tier" => "self_serve",
               "role" => "owner"
             }

      assert body["workspace"]["kind"] == "team"
      assert body["workspace"]["org_id"] == org_id
      assert body["workspace"]["owner_user_id"] == user["id"]
      assert {:ok, %{"kind" => "team"}} = Workspaces.get(body["workspace"]["id"])

      user_id = user["id"]
      email = user["email"]

      assert_received {:create,
                       %{
                         comma_user_id: ^user_id,
                         kind: "registered",
                         email: ^email,
                         email_verified: true,
                         status: "active",
                         source: "comma_client"
                       },
                       %{name: "Acme Labs", slug: "acme-labs", idempotency_key: "create-key-1"}}

      # The idempotency key may also come in the standard header.
      conn =
        conn(:post, @create_path, Jason.encode!(%{"name" => "Acme Labs"}))
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("idempotency-key", "create-key-2")
        |> Router.call(Router.init([]))

      assert conn.status == 201
      assert_received {:create, _principal, %{slug: nil, idempotency_key: "create-key-2"}}
    end

    test "maps CFT refusals to HTTP statuses" do
      {_user, token} = create_user_and_token!("create_web_err")
      SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeCftBridge)

      FakeCftBridge.set_handler(fn :create_self_serve_team_workspace, {_principal, params} ->
        {:error, String.to_existing_atom(params.name)}
      end)

      for {reason, status} <- [
            {"slug_taken", 409},
            {"idempotency_key_conflict", 409},
            {"reserved_slug", 422},
            {"invalid_slug", 422},
            {"invalid_name", 422},
            {"invalid_idempotency_key", 400},
            {"self_serve_org_limit_reached", 429},
            {"rate_limited", 429},
            {"rate_limiter_unavailable", 503},
            {"team_workspace_provisioning_failed", 503},
            {"guest_not_allowed", 403}
          ] do
        conn = call_router(:post, @create_path, token, %{"name" => reason})
        assert conn.status == status, reason
        assert Jason.decode!(conn.resp_body)["error"] == reason
      end

      conn = call_router(:post, @create_path, token, %{"name" => "rate_limited"})
      assert get_resp_header(conn, "retry-after") == ["60"]

      SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
      conn = call_router(:post, @create_path, token, %{"name" => "Down"})
      assert conn.status == 503
      assert Jason.decode!(conn.resp_body)["error"] == "bft_subsystem_unavailable"
    end

    test "requires a signed-in, registered, active account" do
      conn = Router.call(conn(:post, @create_path, "{}"), Router.init([]))
      assert conn.status == 401
      refute CommaWeb.GuestRoutes.allowed?("POST", @create_path)

      {user, token} = create_user_and_token!("create_web_guest")
      SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeCftBridge)
      FakeCftBridge.set_handler(fn op, _args -> flunk("CFT called: #{op}") end)

      from(u in Comma.Accounts.User, where: u.id == ^user["id"])
      |> Repo.update_all(set: [kind: "guest", email: "#{unique("g")}@guest.comma.invalid"])

      conn = call_router(:post, @create_path, token, %{"name" => "Guest Co"})
      assert conn.status == 403
    end
  end

  describe "Team Workspace org projection in the workspace payload" do
    # 1x1 PNG.
    @png Base.decode64!(
           "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
         )

    defp png_data_url, do: "data:image/png;base64," <> Base.encode64(@png)
    defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

    defp project_org!(ws_id, icon_hash) do
      from(w in Workspace, where: w.id == ^ws_id)
      |> Repo.update_all(
        set: [org_slug: "acme", org_icon_hash: icon_hash, org_status: "active", org_role: "admin"]
      )
    end

    defp active_standard!(user) do
      {:ok, ws} = Workspaces.create_for_user(user["id"], %{"name" => "Mine"})
      from(w in Workspace, where: w.id == ^ws["id"]) |> Repo.update_all(set: [status: "active"])
      ws
    end

    test "the list carries a Team Workspace's org fields and an icon URL, never the icon" do
      {user, token} = create_user_and_token!("org_payload")
      team = provision_active_team!(user, unique("org_payload"), "Acme", "bft_payload")
      standard = active_standard!(user)
      hash = sha256(png_data_url())
      project_org!(team["id"], hash)

      conn = call_router(:get, "/v1/comma/workspaces", token)
      assert conn.status == 200
      refute conn.resp_body =~ "data:image"
      data = Jason.decode!(conn.resp_body)["data"]

      assert %{
               "org_slug" => "acme",
               "org_icon_hash" => ^hash,
               "org_status" => "active",
               "org_role" => "admin"
             } = listed_team = Enum.find(data, &(&1["id"] == team["id"]))

      assert listed_team["org_icon_url"] ==
               "/v1/comma/workspaces/#{team["id"]}/org-icon?v=#{hash}"

      listed_standard = Enum.find(data, &(&1["id"] == standard["id"]))

      for key <- ~w(org_slug org_icon_hash org_icon_url org_status org_role),
          do: assert(listed_standard[key] == nil)

      project_org!(team["id"], nil)
      conn = call_router(:get, "/v1/comma/workspaces/#{team["id"]}", token)
      assert %{"org_slug" => "acme", "org_icon_url" => nil} = Jason.decode!(conn.resp_body)
    end

    test "org-icon serves the caller's Team Workspace icon and refuses everything else" do
      {user, token} = create_user_and_token!("org_icon")
      {_other, other_token} = create_user_and_token!("org_icon_other")
      org_id = unique("org_icon")
      team = provision_active_team!(user, org_id, "Acme", "bft_icon")
      standard = active_standard!(user)
      path = "/v1/comma/workspaces/#{team["id"]}/org-icon"
      SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeCftBridge)
      test_pid = self()
      Process.put(:org_icon, {:ok, png_data_url()})

      FakeCftBridge.set_handler(fn :get_org_icon, ^org_id ->
        send(test_pid, :icon_read)
        Process.get(:org_icon)
      end)

      hash = sha256(png_data_url())
      etag = ~s("#{hash}")

      conn = call_router(:get, path <> "?v=" <> hash, token)
      assert conn.status == 200
      assert conn.resp_body == @png
      assert get_resp_header(conn, "content-type") == ["image/png"]
      assert get_resp_header(conn, "etag") == [etag]
      assert get_resp_header(conn, "cache-control") == ["private, max-age=86400"]

      # Unversioned or stale `?v=` must not be cached for 24h so an updated icon is not stuck behind HTTP cache.
      for unpinned <- [path, path <> "?v=stale"] do
        conn = call_router(:get, unpinned, token)
        assert conn.status == 200
        assert conn.resp_body == @png
        assert get_resp_header(conn, "etag") == [etag]
        assert get_resp_header(conn, "cache-control") == ["private, no-cache"]
      end

      conn =
        conn(:get, path)
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("if-none-match", ~s(W/"old", #{etag}))
        |> Router.call(Router.init([]))

      assert conn.status == 304
      assert conn.resp_body == ""

      Process.put(:org_icon, {:ok, nil})
      assert call_router(:get, path, token).status == 404

      Process.put(:org_icon, {:ok, "data:image/gif;base64," <> Base.encode64("GIF89a")})
      conn = call_router(:get, path, token)
      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"] == "org_icon_unsupported"

      Process.put(:org_icon, {:error, :bft_subsystem_unavailable})
      assert call_router(:get, path, token).status == 503

      for _ <- 1..7, do: assert_received(:icon_read)

      # Another account's Team Workspace, and a personal workspace, never reach CFT.
      assert call_router(:get, path, other_token).status == 403

      assert call_router(:get, "/v1/comma/workspaces/#{standard["id"]}/org-icon", token).status ==
               403

      refute_received :icon_read
    end
  end

  describe "Team Workspace feature flag" do
    setup do
      for key <- [:team_workspaces_enabled, :team_workspaces_org_ids] do
        previous = SystemsRuntime.get_env(:comma_core, key)

        on_exit(fn ->
          if is_nil(previous),
            do: SystemsRuntime.delete_env(:comma_core, key),
            else: SystemsRuntime.put_env(:comma_core, key, previous)
        end)
      end

      SystemsRuntime.put_env(:comma_core, :team_workspaces_enabled, false)
      SystemsRuntime.put_env(:comma_core, :team_workspaces_org_ids, [])
      SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeCftBridge)
      :ok
    end

    defp listed(token) do
      conn = call_router(:get, "/v1/comma/workspaces", token)
      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      {Enum.map(body["data"], & &1["kind"]), body["can_create_team_workspace"]}
    end

    defp invite_handler(user, invited_org_id, test_pid) do
      user_id = user["id"]

      fn
        :claim_pending_bindings, _ ->
          {:ok, 0}

        :list_pending_invitations, ^user_id ->
          {:ok,
           [
             %{
               "binding_id" => "bnd_flag",
               "binding_version" => 1,
               "org_id" => invited_org_id,
               "org_name" => "Invite Corp",
               "comma_email" => user["email"],
               "invited_at" => "2026-12-04T00:00:00Z"
             }
           ]}

        op, args ->
          send(test_pid, {:cft_call, op, args})
          {:error, :unexpected}
      end
    end

    test "while off, a member neither lists, opens, creates nor is invited to a Team Workspace" do
      {user, token} = create_user_and_token!("flag_off")
      {:ok, standard} = Workspaces.create_for_user(user["id"], %{"name" => "Mine"})

      from(w in Workspace, where: w.id == ^standard["id"])
      |> Repo.update_all(set: [status: "active"])

      team = provision_active_team!(user, unique("flag_org"), "Acme", "bft_flag_off")
      FakeCftBridge.set_handler(invite_handler(user, unique("flag_invite"), self()))

      assert listed(token) == {["standard"], false}
      assert call_router(:get, "/v1/comma/workspaces/#{team["id"]}", token).status == 404

      assert call_router(:get, "/v1/comma/workspaces/#{team["id"]}/team-colleagues", token).status ==
               404

      create = call_router(:post, "/v1/comma/me/team-workspaces", token, %{"name" => "New Co"})
      assert create.status == 403
      assert Jason.decode!(create.resp_body)["error"] == "team_workspaces_unavailable"

      slug =
        call_router(:get, "/v1/comma/me/team-workspaces/slug-availability?slug=new-co", token)

      assert slug.status == 403

      invitations = call_router(:get, "/v1/comma/me/team-workspace-invitations", token)
      assert %{"invitations" => []} = Jason.decode!(invitations.resp_body)

      accept =
        call_router(:post, "/v1/comma/me/team-workspace-invitations/bnd_flag/accept", token, %{
          "binding_version" => 1
        })

      assert accept.status == 404
      refute_received {:cft_call, _op, _args}

      # Nothing was suspended: the Team Workspace is still there for when the flag turns on.
      assert {:ok, %{"status" => "active"}} = Workspaces.get(team["id"])
      SystemsRuntime.put_env(:comma_core, :team_workspaces_enabled, true)
      assert listed(token) == {["standard", "team"], true}
    end

    test "an opened Organization shows its Team Workspace and invitations to its members, and an admin has all" do
      {user, token} = create_user_and_token!("flag_org")
      org_id = unique("flag_open_org")
      invited_org_id = unique("flag_open_invite")
      provision_active_team!(user, org_id, "Acme", "bft_flag_org")
      FakeCftBridge.set_handler(invite_handler(user, invited_org_id, self()))

      SystemsRuntime.put_env(:comma_core, :team_workspaces_org_ids, [org_id, invited_org_id])
      assert listed(token) == {["team"], false}
      invitations = call_router(:get, "/v1/comma/me/team-workspace-invitations", token)

      assert %{"invitations" => [%{"binding_id" => "bnd_flag"}]} =
               Jason.decode!(invitations.resp_body)

      SystemsRuntime.put_env(:comma_core, :team_workspaces_org_ids, [])

      {:ok, admin} =
        Comma.Accounts.create_user(%{"email" => "#{unique("flag_admin")}@comma.surf"})

      {:ok, admin_session} = Comma.Accounts.create_session(admin["id"], [])
      provision_active_team!(admin, unique("flag_admin_org"), "Internal", "bft_flag_admin")
      assert listed(admin_session["token"]) == {["team"], true}
    end
  end
end
