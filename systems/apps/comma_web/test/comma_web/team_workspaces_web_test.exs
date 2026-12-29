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

  defp call_router(method, path, token, body \\ nil, headers \\ []) do
    conn =
      conn(method, path, if(body, do: Jason.encode!(body), else: ""))
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")

    conn =
      Enum.reduce(headers, conn, fn {key, value}, acc ->
        put_req_header(acc, key, value)
      end)

    Router.call(conn, Router.init([]))
  end

  test "Workspace grants preserve personal and organization admission and shared reads" do
    {owner, token} = create_user_and_token!("capability_owner")
    {other, other_token} = create_user_and_token!("capability_other")
    {:ok, standard} = Workspaces.create_for_user(owner["id"], %{"name" => "Personal"})
    {:ok, guest} = Workspaces.create_guest_for_user(owner["id"], Ids.new_tenant_id())
    team = provision_active_team!(owner, unique("capability_org"), "Example", "bft_capability")

    personal =
      ~w(personal_billing personal_llm_accounts voice personal_im
                  public_shares external_collaboration external_task_requests)a

    shared = [:local_computers, :personal_recommendations]

    org = ~w(org_billing org_model_policy org_task_requests team_admin)a

    for workspace <- [standard, guest, team] do
      id = workspace["id"]
      from(w in Workspace, where: w.id == ^id) |> Repo.update_all(set: [status: "active"])
      team? = workspace["kind"] == "team"

      for capability <- [:workspace | personal ++ shared ++ org] do
        expected =
          cond do
            capability in [:workspace | shared] -> :ok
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

  test "a Team Workspace is authorized to install a still.fail station" do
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
    assert response.status == 200
    body = Jason.decode!(response.resp_body)
    assert is_binary(get_in(body, ["configuration", "value"]))
    assert String.starts_with?(get_in(body, ["configuration", "value"]), "comma ")
  end

  test "suspending a Team Workspace revokes active desktop connector credentials" do
    {owner, _token} = create_user_and_token!("suspend_conn_owner")
    team = provision_active_team!(owner, unique("suspend_conn_org"), "Conn Corp", "bft_conn")
    tenant_id = team["salix_tenant_id"]
    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "Conn Corp", "product" => "cft"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "Conn Corp"},
               tenant_id,
               group_id
             )

    assert {:ok, issued} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{})

    assert {:ok, ^tenant_id, %{"token_hash" => token_hash}} =
             SalixEnv.ConnectorTokens.validate_connector_token(issued["token"])

    assert SalixEnv.ConnectorTokens.credential_active?(token_hash)
    assert :ok = SalixEnv.ConnectorTokens.admit_registration(token_hash)

    from(w in Workspace, where: w.id == ^team["id"])
    |> Repo.update_all(set: [status: "suspended"])

    assert :ok =
             CommaWeb.SalixClient.suspend_workspace_scope(%{
               "id" => team["id"],
               "salix_tenant_id" => tenant_id,
               "default_group_id" => group_id,
               "binding_id" => team["binding_id"] || "bnd_conn",
               "binding_version" => 1
             })

    refute SalixEnv.ConnectorTokens.credential_active?(token_hash)
    assert {:error, _} = SalixEnv.ConnectorTokens.admit_registration(token_hash)
  end

  test "TeamWorkspaceSuspension revokes pre-suspension connectors even after fast reactivation while preserving post-reactivation connectors" do
    {owner, token} = create_user_and_token!("fast_reactivate_owner")
    org_id = unique("fast_reactivate_org")
    bft_user_id = unique("bft_fast")
    team = provision_active_team!(owner, org_id, "Fast Corp", bft_user_id)
    tenant_id = team["salix_tenant_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "Fast Corp", "product" => "cft"},
               tenant_id
             )

    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    from(w in Workspace, where: w.id == ^team["id"])
    |> Repo.update_all(set: [binding_version: 1])

    # Pre-suspension connector minted at binding_version 1
    pre_resp =
      call_router(:post, "/v1/comma/workspaces/#{team["id"]}/connector-token", token, %{})

    assert pre_resp.status == 201
    pre_body = Jason.decode!(pre_resp.resp_body)

    assert {:ok, ^tenant_id, %{"token_hash" => pre_hash}} =
             SalixEnv.ConnectorTokens.validate_connector_token(pre_body["token"])

    assert SalixEnv.ConnectorTokens.credential_active?(pre_hash)

    # Simulate suspend at binding_version 2 followed by fast reactivation to binding_version 3
    # BEFORE the Oban TeamWorkspaceSuspension job for binding_version 2 executes.
    from(w in Workspace, where: w.id == ^team["id"])
    |> Repo.update_all(set: [status: "active", binding_version: 3])

    post_resp =
      call_router(:post, "/v1/comma/workspaces/#{team["id"]}/connector-token", token, %{})

    assert post_resp.status == 201
    post_body = Jason.decode!(post_resp.resp_body)

    assert {:ok, ^tenant_id, %{"token_hash" => post_hash}} =
             SalixEnv.ConnectorTokens.validate_connector_token(post_body["token"])

    assert SalixEnv.ConnectorTokens.credential_active?(post_hash)

    # Delayed Oban job for suspension at binding_version 2 runs while workspace is active at v3.
    job = %Oban.Job{
      args: %{
        "workspace_id" => team["id"],
        "user_id" => owner["id"],
        "binding_id" => team["binding_id"] || "bnd_fast",
        "binding_version" => 2
      }
    }

    assert :ok = Comma.Workers.TeamWorkspaceSuspension.perform(job)

    refute SalixEnv.ConnectorTokens.credential_active?(pre_hash)
    assert {:error, _} = SalixEnv.ConnectorTokens.admit_registration(pre_hash)

    assert SalixEnv.ConnectorTokens.credential_active?(post_hash)
    assert :ok = SalixEnv.ConnectorTokens.admit_registration(post_hash)
  end

  test "Team Workspace connector minting refuses after suspension under the group credential lock" do
    {owner, token} = create_user_and_token!("lock_race_owner")
    org_id = unique("lock_race_org")
    bft_user_id = unique("bft_race")
    team = provision_active_team!(owner, org_id, "Race Corp", bft_user_id)
    tenant_id = team["salix_tenant_id"]
    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "Race Corp", "product" => "cft"},
               tenant_id
             )

    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    # Mint before suspension succeeds and tags binding_version
    ok_resp =
      call_router(:post, "/v1/comma/workspaces/#{team["id"]}/connector-token", token, %{})

    assert ok_resp.status == 201
    ok_body = Jason.decode!(ok_resp.resp_body)
    before_device_id = ok_body["device_id"]
    assert is_binary(before_device_id) and before_device_id != ""
    {:ok, before_dev} = SalixEnv.Registry.get_device(tenant_id, group_id, before_device_id)
    assert is_integer(before_dev["active_credential_binding_version"])

    # Suspend workspace in DB -> locked mint helper refuses and reserves nothing
    from(w in Workspace, where: w.id == ^team["id"])
    |> Repo.update_all(set: [status: "suspended", binding_version: 2])

    assert {:error, :workspace_suspended} =
             Comma.TeamWorkspaces.with_active_team_connector_lock(
               group_id,
               team["id"],
               owner["id"],
               fn _ws -> flunk("must not run mint after suspension") end
             )

    refused_resp =
      call_router(:post, "/v1/comma/workspaces/#{team["id"]}/connector-token", token, %{})

    assert refused_resp.status == 503
    assert {:ok, %{records: devices_after}} = SalixEnv.Registry.page_by_group(group_id, limit: 20)
    assert Enum.map(devices_after, & &1["device_id"]) == [before_device_id]
  end

  test "revoke_group_device_credentials paginates all pages and continues past a single unreachable device" do
    {owner, _token} = create_user_and_token!("paginate_owner")
    team = provision_active_team!(owner, unique("paginate_org"), "Page Corp", "bft_page")
    tenant_id = team["salix_tenant_id"]
    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "Page Corp", "product" => "cft"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "Page Corp"},
               tenant_id,
               group_id
             )

    hashes =
      for idx <- 1..3 do
        assert {:ok, issued} =
                 SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
                   "meta" => %{
                     "owner_user_id" => owner["id"],
                     "workspace_binding_version" => 1
                   }
                 })

        assert {:ok, ^tenant_id, %{"token_hash" => h} = rec} =
                 SalixEnv.ConnectorTokens.validate_connector_token(issued["token"])

        # Make device 1 look connected on an unreachable node so socket stop fails
        if idx == 1 do
          assert {:ok, _run_id, _dev} =
                   SalixEnv.Registry.connect(
                     "dead_unreachable_node@127.0.0.1",
                     %{
                       "tenant_id" => tenant_id,
                       "group_id" => group_id,
                       "device_id" => issued["device_id"],
                       "connector_id" => rec["connector_id"],
                       "workspace_binding_version" => 1
                     },
                     credential_generation: rec["credential_generation"],
                     connection_generation: 1,
                     transport_id: "dead-node-test"
                   )
        end

        h
      end

    # With page_limit: 1, pagination spans 3 pages; device 1's unreachable node returns an error,
    # yet devices 1, 2, AND 3 (last page) MUST all have their admission fences revoked.
    result =
      CommaWeb.SalixClient.revoke_group_device_credentials(group_id,
        page_limit: 1,
        max_binding_version: 2
      )

    assert {:error, _} = result

    for h <- hashes do
      refute SalixEnv.ConnectorTokens.credential_active?(h)
    end
  end

  test "provision_workspace_scope persists cloud_vm_retired on Team Workspace Groups and preserves VMM cloud_vm_station" do
    SalixAgent.TestSupport.configure_platform_models!()
    {owner, _token} = create_user_and_token!("vmm_team_owner")
    team = provision_active_team!(owner, unique("vmm_team_org"), "VMM Corp", "bft_vmm")
    tenant_id = team["salix_tenant_id"]
    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "VMM Corp", "product" => "cft"},
               tenant_id
             )

    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)
    assert {:ok, group} = Salix.Control.Groups.get(group_id, tenant_id)
    assert group["cloud_vm_retired"] == true
    assert {:ok, true} = SalixAgent.Sandboxes.cloud_vm_retired_status(group_id)

    # A non-team personal group remains non-retired ({:ok, false})
    {:ok, personal_ws} = Workspaces.create_for_user(owner["id"], %{"name" => "Personal Check"})

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "Personal Check", "product" => "comma"},
               personal_ws["salix_tenant_id"]
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "Personal Check"},
               personal_ws["salix_tenant_id"],
               personal_ws["default_group_id"]
             )

    assert {:ok, false} =
             SalixAgent.Sandboxes.cloud_vm_retired_status(personal_ws["default_group_id"])

    # Legacy Cloudflare workload -> cloud_vm_station is nil
    expected_vmm_id = SalixStore.RuntimeIds.cloud_vm_device_id(group_id)

    assert {:ok, wl, _} =
             SalixStore.Compute.ensure_group_workload(%{
               "tenant_id" => tenant_id,
               "group_id" => group_id,
               "provider" => "cloudflare",
               "provider_resource_id" => "cf_res_team_1",
               "device_id" => expected_vmm_id,
               "connector_id" => "conn_cf_1",
               "status" => "running"
             })

    assert {:ok, %{"task_place" => %{"cloud_vm_retired" => true, "cloud_vm_station" => nil}}} =
             CommaWeb.SalixClient.get_workspace_agent_models(team)

    # Agent VMM Host workload -> cloud_vm_station returns the VMM station device_id
    alias SalixStore.Compute.{Allocation, ProviderBinding}

    binding_id =
      SalixStore.Repo.one!(
        from(a in Allocation, where: a.id == ^wl["allocation_id"], select: a.provider_binding_id)
      )

    from(b in ProviderBinding, where: b.id == ^binding_id)
    |> SalixStore.Repo.update_all(set: [provider: "agent_vmm"])

    assert {:ok,
            %{
              "task_place" => %{
                "cloud_vm_retired" => true,
                "cloud_vm_station" => ^expected_vmm_id
              }
            }} = CommaWeb.SalixClient.get_workspace_agent_models(team)
  end

  test "Team suspension revokes claimed and pending Agent VMM Hosts up to binding_version while preserving post-reactivation Hosts" do
    SystemsRuntime.Test.put_env(:salix_web, :public_base_url, "https://api.example.test")

    SystemsRuntime.Test.put_env(
      :salix_store,
      :agent_vmm_connection_config,
      SalixStore.AgentVMMConnectionConfigFixtures.catalog()
    )

    {owner, _token} = create_user_and_token!("vmm_revoke_owner")
    {:ok, session} = Comma.Accounts.create_session(owner["id"], [])
    org_id = unique("vmm_revoke_org")
    bft_uid = unique("bft_vmm_rev")
    team = provision_active_team!(owner, org_id, "VMM Revoke Corp", bft_uid)
    tenant_id = team["salix_tenant_id"]
    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "VMM Revoke Corp", "product" => "cft"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "VMM Revoke Corp"},
               tenant_id,
               group_id
             )

    # Request + claim a v1 Agent VMM Host
    assert {:ok, desc_v1} =
             Comma.Compute.request_agent_vmm_install(owner, session, team["id"], %{
               "request_id" => unique("vmm_req_v1")
             })

    reg_v1_id = desc_v1.registration.id
    reg_v1_row = SalixStore.Repo.get!(SalixStore.AgentVMM.Registration, reg_v1_id)
    assert reg_v1_row.workspace_binding_version == 1

    pub1 = <<2>> <> SystemsRuntime.Proc.random_bytes(32)
    cred_v1 = Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

    assert {:ok, _conn_cfg} =
             SalixStore.AgentVMMRegistrations.claim(
               reg_v1_id,
               desc_v1.ticket,
               %{device_id: "vmm-host-1", root_public_key: pub1, root_key_revision: 1},
               cred_v1
             )

    assert :ok = SalixStore.AgentVMM.authenticate_registration(reg_v1_id, cred_v1)

    assert {:ok, :ok} =
             SalixStore.AgentVMM.observe_registration(reg_v1_id, "gw-1", %{
               "connectionEpoch" => "1",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    # Also request a pending (unclaimed) v1 Host
    assert {:ok, desc_pending_v1} =
             Comma.Compute.request_agent_vmm_install(owner, session, team["id"], %{
               "request_id" => unique("vmm_req_pending_v1")
             })

    # Suspend (v2), then fast-reactivate (v3) before delayed suspension worker runs
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               binding_id: "bnd_#{bft_uid}",
               binding_version: 2
             })

    assert {:ok, _} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "VMM Revoke Corp",
               org_salix_tenant_id: tenant_id,
               bft_user_id: bft_uid,
               comma_user_id: owner["id"],
               binding_id: "bnd_#{bft_uid}",
               binding_version: 3
             })

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])

    # Pre-suspension unclaimed v1 ticket MUST NOT be claimable after reactivation at v3
    pub_p = <<2>> <> SystemsRuntime.Proc.random_bytes(32)
    cred_p = Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

    assert {:error, :authorization_changed} =
             SalixStore.AgentVMMRegistrations.claim(
               desc_pending_v1.registration.id,
               desc_pending_v1.ticket,
               %{device_id: "vmm-host-pending", root_public_key: pub_p, root_key_revision: 1},
               cred_p
             )

    # New v3 Agent VMM Host registered after reactivation
    assert {:ok, desc_v3} =
             Comma.Compute.request_agent_vmm_install(owner, session, team["id"], %{
               "request_id" => unique("vmm_req_v3")
             })

    reg_v3_id = desc_v3.registration.id

    assert SalixStore.Repo.get!(SalixStore.AgentVMM.Registration, reg_v3_id).workspace_binding_version ==
             3

    pub3 = <<3>> <> SystemsRuntime.Proc.random_bytes(32)
    cred_v3 = Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

    assert {:ok, _conn_cfg} =
             SalixStore.AgentVMMRegistrations.claim(
               reg_v3_id,
               desc_v3.ticket,
               %{device_id: "vmm-host-3", root_public_key: pub3, root_key_revision: 1},
               cred_v3
             )

    assert :ok = SalixStore.AgentVMM.authenticate_registration(reg_v3_id, cred_v3)

    # Delayed suspension worker for v2 runs now: MUST revoke v1 Hosts (claimed & pending) and preserve v3 Host
    assert :ok =
             Comma.Workers.TeamWorkspaceSuspension.perform(%Oban.Job{
               args: %{
                 "workspace_id" => team["id"],
                 "user_id" => owner["id"],
                 "binding_id" => "bnd_#{bft_uid}",
                 "binding_version" => 2,
                 "suspended_at" => SystemsClock.system_time(:second)
               }
             })

    assert {:error, :unauthorized} =
             SalixStore.AgentVMM.authenticate_registration(reg_v1_id, cred_v1)

    assert {:error, :registration_inactive} =
             SalixStore.AgentVMM.observe_registration(reg_v1_id, "gw-1", %{
               "connectionEpoch" => "2",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    assert SalixStore.Repo.get!(SalixStore.AgentVMM.Registration, desc_pending_v1.registration.id).status ==
             "revoked"

    # Post-reactivation v3 Host stays active and authenticated
    assert :ok = SalixStore.AgentVMM.authenticate_registration(reg_v3_id, cred_v3)
  end

  test "in-place credential renewal on same stable device & socket updates connected binding_version so delayed suspend(v2) preserves v3" do
    {owner, token} = create_user_and_token!("renew_bv_owner")
    org_id = unique("renew_bv_org")
    bft_uid = unique("bft_renew_bv")
    team = provision_active_team!(owner, org_id, "Renew Corp", bft_uid)
    tenant_id = team["salix_tenant_id"]
    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "Renew Corp", "product" => "cft"},
               tenant_id
             )

    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    r1 =
      call_router(:post, "/v1/comma/workspaces/#{team["id"]}/connector-token", token, %{
        "name" => "MacBook",
        "expires_in_seconds" => 3600
      })

    assert r1.status == 201, "r1 got #{r1.status}: #{r1.resp_body}"
    b1 = Jason.decode!(r1.resp_body)
    assert {:ok, _, rec1} = SalixEnv.ConnectorTokens.validate_connector_token(b1["token"])

    assert {:ok, _transport1, connected1} =
             SalixEnv.Registry.connect(
               to_string(node()),
               %{
                 "tenant_id" => tenant_id,
                 "group_id" => group_id,
                 "device_id" => b1["device_id"],
                 "connector_id" => rec1["connector_id"],
                 "meta" => rec1["meta"],
                 "workspace_binding_version" => 1
               },
               credential_generation: rec1["credential_generation"],
               token_expires_at: rec1["expires_at"],
               connection_generation: 1,
               transport_id: "renew-inplace-t1"
             )

    assert connected1["connected_credential_binding_version"] == 1

    # Suspend (v2) then fast-reactivate (v3)
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               binding_id: "bnd_#{bft_uid}",
               binding_version: 2
             })

    assert {:ok, _} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "Renew Corp",
               org_salix_tenant_id: tenant_id,
               bft_user_id: bft_uid,
               comma_user_id: owner["id"],
               binding_id: "bnd_#{bft_uid}",
               binding_version: 3
             })

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])

    # Mint v3 credential on the SAME stable_device_id and renew IN PLACE on the SAME run
    r3 =
      call_router(:post, "/v1/comma/workspaces/#{team["id"]}/connector-token", token, %{
        "stable_device_id" => b1["device_id"],
        "name" => "MacBook",
        "expires_in_seconds" => 3600
      })

    assert r3.status == 201
    b3 = Jason.decode!(r3.resp_body)
    assert b3["device_id"] == b1["device_id"]
    assert {:ok, _, rec3} = SalixEnv.ConnectorTokens.validate_connector_token(b3["token"])
    h3 = :crypto.hash(:sha256, b3["token"]) |> Base.encode16(case: :lower)

    assert {:ok, renewed_dev} =
             SalixEnv.Registry.renew_run_credential(
               tenant_id,
               group_id,
               b1["device_id"],
               connected1["connector_run_id"],
               connected1["connection_generation"],
               %{
                 "connector_id" => rec3["connector_id"],
                 "credential_generation" => rec3["credential_generation"],
                 "expires_at" => rec3["expires_at"]
               }
             )

    assert renewed_dev["connected_credential_binding_version"] == 3

    # Delayed suspension worker for v2 runs: MUST keep both v3 credential AND live socket active
    assert :ok =
             Comma.Workers.TeamWorkspaceSuspension.perform(%Oban.Job{
               args: %{
                 "workspace_id" => team["id"],
                 "user_id" => owner["id"],
                 "binding_id" => "bnd_#{bft_uid}",
                 "binding_version" => 2,
                 "suspended_at" => SystemsClock.system_time(:second)
               }
             })

    assert SalixEnv.ConnectorTokens.credential_active?(h3)

    assert {:ok, true} =
             SalixEnv.Registry.connector_run_active?(
               tenant_id,
               group_id,
               b1["device_id"],
               connected1["connector_run_id"],
               connected1["connection_generation"]
             )
  end

  test "same-generation cross-node reconnect on v3 with unreachable old node does not let delayed suspend(v2) revoke v3 generation" do
    {owner, token} = create_user_and_token!("xnode_bv_owner")
    org_id = unique("xnode_bv_org")
    bft_uid = unique("bft_xnode_bv")
    team = provision_active_team!(owner, org_id, "XNode Corp", bft_uid)
    tenant_id = team["salix_tenant_id"]
    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "XNode Corp", "product" => "cft"},
               tenant_id
             )

    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    # Move Team Workspace to binding_version 3
    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [binding_version: 3])

    r3 =
      call_router(:post, "/v1/comma/workspaces/#{team["id"]}/connector-token", token, %{
        "name" => "XNode Mac"
      })

    assert r3.status == 201
    b3 = Jason.decode!(r3.resp_body)
    assert {:ok, _, rec3} = SalixEnv.ConnectorTokens.validate_connector_token(b3["token"])
    h3 = :crypto.hash(:sha256, b3["token"]) |> Base.encode16(case: :lower)

    # First connect on an unreachable node, then reconnect with the SAME generation on this node
    assert {:ok, _old_run, _} =
             SalixEnv.Registry.connect(
               "dead_unreachable_node@127.0.0.1",
               %{
                 "tenant_id" => tenant_id,
                 "group_id" => group_id,
                 "device_id" => b3["device_id"],
                 "connector_id" => rec3["connector_id"],
                 "workspace_binding_version" => 3
               },
               credential_generation: rec3["credential_generation"],
               connection_generation: 1,
               transport_id: "xnode-old-t1"
             )

    assert {:ok, _transport2, dev_after_xnode} =
             SalixEnv.Registry.connect(
               to_string(node()),
               %{
                 "tenant_id" => tenant_id,
                 "group_id" => group_id,
                 "device_id" => b3["device_id"],
                 "connector_id" => rec3["connector_id"],
                 "workspace_binding_version" => 3
               },
               credential_generation: rec3["credential_generation"],
               connection_generation: 2,
               transport_id: "xnode-live-t2"
             )

    pending_targets =
      get_in(dev_after_xnode, [
        "pending_connector_revocations",
        Integer.to_string(rec3["credential_generation"])
      ])

    assert [%{"reason" => "superseded", "workspace_binding_version" => 3}] = pending_targets

    # Delayed suspension worker for v2 MUST NOT revoke generation g3 or disconnect live_run
    assert :ok =
             CommaWeb.SalixClient.revoke_group_device_credentials(group_id,
               max_binding_version: 2
             )

    assert SalixEnv.ConnectorTokens.credential_active?(h3)

    assert {:ok, true} =
             SalixEnv.Registry.connector_run_active?(
               tenant_id,
               group_id,
               b3["device_id"],
               dev_after_xnode["connector_run_id"],
               dev_after_xnode["connection_generation"]
             )
  end

  test "account deletion / revoked session refuses Team connector lock even while workspace and membership remain active" do
    {owner, _token} = create_user_and_token!("del_lock_owner")
    {:ok, session} = Comma.Accounts.create_session(owner["id"], [])

    team =
      provision_active_team!(owner, unique("del_lock_org"), "Del Lock Corp", unique("bft_del"))

    group_id = team["default_group_id"]

    # Simulate AccountDeletion committing while Workspace and WorkspaceMembership stay active in grace period
    {:ok, _} = Comma.Accounts.Sessions.revoke_all(owner["id"], reason: "user_deletion_scheduled")

    from(u in Comma.Accounts.User, where: u.id == ^owner["id"])
    |> Repo.update_all(set: [deletion_scheduled_at: SystemsClock.utc_now()])

    # With session: refused as :unauthorized; callback never executes
    assert {:error, :unauthorized} =
             TeamWorkspaces.with_active_team_connector_lock(
               group_id,
               team["id"],
               owner["id"],
               fn _ -> flunk("must not run after session revocation") end,
               session: session
             )

    # Without session (station enrollment path): refused because deletion_scheduled_at is set
    assert {:error, :workspace_suspended} =
             TeamWorkspaces.with_active_team_connector_lock(
               group_id,
               team["id"],
               owner["id"],
               fn _ -> flunk("must not run for pending-deletion user") end
             )
  end

  test "revoke_group_device_credentials revokes offline legacy connectors and continues past corrupt device JSON across pages" do
    {owner, _token} = create_user_and_token!("corrupt_legacy_owner")

    team =
      provision_active_team!(owner, unique("corrupt_org"), "Corrupt Corp", unique("bft_corrupt"))

    tenant_id = team["salix_tenant_id"]
    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "Corrupt Corp", "product" => "cft"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "Corrupt Corp"},
               tenant_id,
               group_id
             )

    # Mint two healthy generation-bearing devices and sort them by device_id
    assert {:ok, issued_1} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Dev 1",
               "meta" => %{"workspace_binding_version" => 1}
             })

    assert {:ok, issued_2} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Dev 2",
               "meta" => %{"workspace_binding_version" => 1}
             })

    [issued_a, issued_d] = Enum.sort_by([issued_1, issued_2], & &1["device_id"])
    hash_a = :crypto.hash(:sha256, issued_a["token"]) |> Base.encode16(case: :lower)
    hash_d = :crypto.hash(:sha256, issued_d["token"]) |> Base.encode16(case: :lower)

    # Corrupt/unparseable JSON strictly BETWEEN issued_a and issued_d in S3 key order
    bad_dev_id = issued_a["device_id"] <> "_corrupt"
    bad_key = SalixStore.Keys.ctl_group_device(tenant_id, group_id, bad_dev_id)
    assert {:ok, _} = SalixStore.S3.put(bad_key, "{not-valid-json")

    # Offline pre-generation legacy connector strictly AFTER both healthy devices
    legacy_dev_id = "dev_zzzz_legacy_offline"
    legacy_key = SalixStore.Keys.ctl_group_device(tenant_id, group_id, legacy_dev_id)

    assert {:ok, _} =
             SalixStore.S3.put(
               legacy_key,
               Jason.encode!(%{
                 "tenant_id" => tenant_id,
                 "group_id" => group_id,
                 "device_id" => legacy_dev_id,
                 "connector_id" => "conn_legacy_offline_1",
                 "status" => "disconnected"
               })
             )

    assert {:ok, true} =
             SalixEnv.Registry.legacy_connector_credential_active?(
               tenant_id,
               group_id,
               legacy_dev_id,
               "conn_legacy_offline_1"
             )

    # Revoke with page_limit: 1 — returns the read error for Oban retry, YET revokes A, D, AND offline legacy
    assert {:error, {:device_read_failed, ^bad_key, _}} =
             CommaWeb.SalixClient.revoke_group_device_credentials(group_id,
               page_limit: 1,
               max_binding_version: 2
             )

    refute SalixEnv.ConnectorTokens.credential_active?(hash_a)
    refute SalixEnv.ConnectorTokens.credential_active?(hash_d)

    assert {:ok, false} =
             SalixEnv.Registry.legacy_connector_credential_active?(
               tenant_id,
               group_id,
               legacy_dev_id,
               "conn_legacy_offline_1"
             )
  end

  test "explicit cloud_vm binding and TaskPlace fail closed when Team lookup is unavailable while preserving Agent VMM Host" do
    defmodule FailingTeamLookup do
      def team_group?(_group_id), do: raise("comma db unavailable")
    end

    {owner, _token} = create_user_and_token!("failclosed_owner")
    team = provision_active_team!(owner, unique("fc_org"), "FC Corp", unique("bft_fc"))
    tenant_id = team["salix_tenant_id"]
    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "FC Corp", "product" => "cft"},
               tenant_id
             )

    # Legacy group WITHOUT persisted cloud_vm_retired
    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(%{"name" => "FC Corp"}, tenant_id, group_id)

    SystemsRuntime.Test.put_env(:salix_agent, :cloud_vm_retired, false)
    SystemsRuntime.Test.put_env(:salix_agent, :workspaces_mod, FailingTeamLookup)

    cloud_vm_dev = SalixStore.RuntimeIds.cloud_vm_device_id(group_id)

    assert {:error, :station_lookup_unavailable} =
             SalixAgent.StationBinding.runs_on(%{"kind" => "cloud_vm"}, group_id)

    assert {:error, :station_lookup_unavailable} =
             SalixAgent.StationBinding.runs_on(
               %{"kind" => "station", "device_id" => cloud_vm_dev},
               group_id
             )

    assert {:error, :task_place_unavailable} =
             SalixAgent.TaskPlace.put(tenant_id, group_id, %{"kind" => "cloud_vm"})

    assert {:error, :task_place_unavailable} =
             SalixAgent.TaskPlace.put(tenant_id, group_id, %{
               "kind" => "station",
               "device_id" => cloud_vm_dev
             })

    # Agent VMM Host binding remains allowed even when Team lookup fails
    assert {:ok, wl, _} =
             SalixStore.Compute.ensure_group_workload(%{
               "tenant_id" => tenant_id,
               "group_id" => group_id,
               "provider" => "cloudflare",
               "provider_resource_id" => "cf_fc_1",
               "device_id" => cloud_vm_dev,
               "connector_id" => "conn_fc_1",
               "status" => "running"
             })

    alias SalixStore.Compute.{Allocation, ProviderBinding}

    binding_id =
      SalixStore.Repo.one!(
        from(a in Allocation, where: a.id == ^wl["allocation_id"], select: a.provider_binding_id)
      )

    from(b in ProviderBinding, where: b.id == ^binding_id)
    |> SalixStore.Repo.update_all(set: [provider: "agent_vmm"])

    expected_station = %{"kind" => "station", "device_id" => cloud_vm_dev}

    assert {:ok, ^expected_station} =
             SalixAgent.StationBinding.runs_on(expected_station, group_id)

    assert {:ok, ^expected_station} =
             SalixAgent.TaskPlace.put(tenant_id, group_id, expected_station)
  end

  test "TeamWorkspaceSuspension scans group connectors only once and skips duplicate scan inside suspend_workspace_scope" do
    defmodule RecordingSalixClient do
      def suspend_workspace_scope(payload) do
        send(Process.whereis(:r3_suspend_recorder), {:suspend_scope, payload})
        :ok
      end

      def revoke_group_device_credentials(group_id, opts) do
        send(Process.whereis(:r3_suspend_recorder), {:revoke_connectors, group_id, opts})
        :ok
      end

      def revoke_group_agent_vmm_registrations(tenant_id, group_id, opts) do
        send(Process.whereis(:r3_suspend_recorder), {:revoke_vmm, tenant_id, group_id, opts})
        :ok
      end
    end

    Process.register(self(), :r3_suspend_recorder)

    on_exit(fn ->
      if Process.whereis(:r3_suspend_recorder), do: Process.unregister(:r3_suspend_recorder)
    end)

    {owner, _token} = create_user_and_token!("once_scan_owner")
    org_id = unique("once_scan_org")
    bft_uid = unique("bft_once_scan")
    team = provision_active_team!(owner, org_id, "Once Corp", bft_uid)

    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               binding_id: "bnd_#{bft_uid}",
               binding_version: 2
             })

    SystemsRuntime.Test.put_env(:comma_core, :salix_client, RecordingSalixClient)

    assert :ok =
             Comma.Workers.TeamWorkspaceSuspension.perform(%Oban.Job{
               args: %{
                 "workspace_id" => team["id"],
                 "user_id" => owner["id"],
                 "binding_id" => "bnd_#{bft_uid}",
                 "binding_version" => 2,
                 "suspended_at" => SystemsClock.system_time(:second)
               }
             })

    group_id = team["default_group_id"]
    tenant_id = team["salix_tenant_id"]

    assert_received {:revoke_connectors, ^group_id, [max_binding_version: 2]}
    assert_received {:revoke_vmm, ^tenant_id, ^group_id, [max_binding_version: 2]}

    assert_received {:suspend_scope,
                     %{"skip_connector_revocation" => true, "binding_version" => 2}}

    refute_received {:revoke_connectors, _, _}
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

    colleague_ws =
      provision_active_team!(colleague, org_id, "Lifecycle Org", colleague_bft, tenant)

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

    now = SystemsClock.utc_now()

    expired_rows =
      for i <- 1..100 do
        %{
          id: unique("trg_exp_#{i}"),
          workspace_id: personal["id"],
          created_by: colleague["id"],
          status: "invited",
          mode: "review",
          daily_limit: 10,
          pending_limit: 5,
          invite_token: unique("tok_exp_#{i}"),
          invite_expires_at: past,
          inserted_at: now,
          updated_at: now
        }
      end

    {100, nil} = Repo.insert_all(TaskRequestGrant, expired_rows)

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

  test "64-bit VMM binding_version enforces live auth/renewal immediately, preserves v3 dev-station-* workload across delayed v2 suspension, and fences active version bumps" do
    SystemsRuntime.Test.put_env(
      :salix_store,
      :agent_vmm_connection_config,
      SalixStore.AgentVMMConnectionConfigFixtures.catalog()
    )

    {owner, token} = create_user_and_token!("vmm_r4_live_owner")
    org_id = unique("org_vmm_r4")
    bft_user_id = unique("bft_vmm_r4")
    v1 = 3_000_000_001
    v2 = 3_000_000_002
    v3 = 3_000_000_003
    v4 = 3_000_000_004

    {:ok, team} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "VMM R4 Org",
        org_slug: unique("vmm-r4-org"),
        org_salix_tenant_id: SalixStore.Ids.new_tenant_id(),
        bft_user_id: bft_user_id,
        comma_user_id: owner["id"],
        binding_id: "bnd_vmm_r4",
        binding_version: v1
      })

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "R4 Team Tenant", "product" => "cft"},
               team["salix_tenant_id"]
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "R4 Team Group"},
               team["salix_tenant_id"],
               team["default_group_id"]
             )

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])
    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    ws_row = Comma.Repo.get!(Comma.Data.Workspace, team["id"])
    assert ws_row.binding_version == v1

    req1 =
      call_router(
        :post,
        "/v1/comma/workspaces/#{team["id"]}/compute-nodes/agent-vmm/registrations",
        token,
        %{},
        [{"idempotency-key", unique("req_vmm_r4_v1")}]
      )

    assert req1.status == 200, "req1 got #{req1.status}: #{req1.resp_body}"
    body1 = Jason.decode!(req1.resp_body)
    reg1_id = body1["registration"]["id"]
    ticket1 = body1["descriptor"]["ticket"]
    cred1 = String.duplicate("A", 43)

    {<<4, x1::binary-size(32), y1::binary-size(32)>>, _} =
      SystemsRuntime.Proc.generate_key(:ecdh, :secp256r1)

    pub1 = <<2 + Bitwise.band(:binary.last(y1), 1), x1::binary>>
    identity1 = %{device_id: "vmm-r4-host-1", root_public_key: pub1, root_key_revision: 1}

    assert {:ok, _cfg1} =
             SalixStore.AgentVMMRegistrations.claim(reg1_id, ticket1, identity1, cred1)

    reg1 = SalixStore.Repo.get!(SalixStore.AgentVMM.Registration, reg1_id)
    assert reg1.workspace_binding_version == v1
    assert :ok = SalixStore.AgentVMM.authenticate_registration(reg1_id, cred1)

    # Establish hello connection epoch so heartbeat observation works while active.
    assert {:ok, :ok} =
             SalixStore.AgentVMM.observe_registration(reg1_id, "gw-r4", %{
               "connectionEpoch" => "1",
               "inventoryWatermark" => 1,
               "inventory" => []
             })

    before_suspend_exp =
      SalixStore.Repo.get!(SalixStore.AgentVMM.Registration, reg1_id).authorization_expires_at

    # Suspend Team Workspace at v2 WITHOUT running the async suspension Oban job yet!
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_user_id,
               binding_id: "bnd_vmm_r4",
               binding_version: v2
             })

    # Live auth, idempotent claim replay, hello, heartbeat renewal, and command claim MUST fail IMMEDIATELY.
    assert {:error, :unauthorized} =
             SalixStore.AgentVMM.authenticate_registration(reg1_id, cred1)

    assert {:error, :authorization_changed} =
             SalixStore.AgentVMMRegistrations.claim(reg1_id, ticket1, identity1, cred1)

    assert {:error, :registration_inactive} =
             SalixStore.AgentVMM.observe_registration(reg1_id, "gw-r4", %{
               "connectionEpoch" => "2",
               "inventoryWatermark" => 2,
               "inventory" => []
             })

    assert {:error, :registration_inactive} =
             SalixStore.AgentVMM.settle_registration_observation(
               reg1_id,
               "gw-r4",
               "1",
               %{
                 "sequence" => 1,
                 "inventoryWatermark" => 2,
                 "health" => %{"status" => "healthy"}
               }
             )

    assert {:error, :unauthorized} =
             SalixStore.AgentVMM.claim_registration_command(reg1_id, "gw-r4", "1")

    after_rejected_exp =
      SalixStore.Repo.get!(SalixStore.AgentVMM.Registration, reg1_id).authorization_expires_at

    assert DateTime.compare(after_rejected_exp, before_suspend_exp) == :eq

    # Reactivate at v3, claim new VMM Host reg3, connect its managed dev-station-* workload.
    {:ok, _reactivated} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "VMM R4 Org",
        org_slug: team["slug"] || unique("vmm-r4-org-2"),
        org_salix_tenant_id: team["salix_tenant_id"],
        bft_user_id: bft_user_id,
        comma_user_id: owner["id"],
        binding_id: "bnd_vmm_r4",
        binding_version: v3
      })

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])

    req3 =
      call_router(
        :post,
        "/v1/comma/workspaces/#{team["id"]}/compute-nodes/agent-vmm/registrations",
        token,
        %{},
        [{"idempotency-key", unique("req_vmm_r4_v3")}]
      )

    assert req3.status == 200, "req3 got #{req3.status}: #{req3.resp_body}"
    body3 = Jason.decode!(req3.resp_body)
    reg3_id = body3["registration"]["id"]
    ticket3 = body3["descriptor"]["ticket"]
    cred3 = String.duplicate("B", 43)

    {<<4, x3::binary-size(32), y3::binary-size(32)>>, _} =
      SystemsRuntime.Proc.generate_key(:ecdh, :secp256r1)

    pub3 = <<2 + Bitwise.band(:binary.last(y3), 1), x3::binary>>
    identity3 = %{device_id: "vmm-r4-host-3", root_public_key: pub3, root_key_revision: 1}

    assert {:ok, _cfg3} =
             SalixStore.AgentVMMRegistrations.claim(reg3_id, ticket3, identity3, cred3)

    assert {:ok, :ok} =
             SalixStore.AgentVMM.observe_registration(reg3_id, "gw-r4", %{
               "connectionEpoch" => "3",
               "inventoryWatermark" => 1,
               "inventory" => []
             })

    assert {:ok, v3_workload} = SalixStore.ComputeGroupStation.prepare_registration(reg3_id, true)
    assert {:ok, v3_station_rec} = SalixStore.ComputeGroupStation.record(v3_workload)
    v3_device_id = v3_station_rec["device_id"]
    v3_connector_id = v3_station_rec["connector_id"]
    assert String.starts_with?(v3_device_id, "dev-station-")

    # Connect the managed VMM Station without user connector generation or workspace_binding_version.
    {:ok, _transport1, _dev} =
      SalixEnv.Registry.connect(
        "r4_vmm_node@127.0.0.1",
        %{
          "tenant_id" => team["salix_tenant_id"],
          "group_id" => team["default_group_id"],
          "name" => "VMM Station",
          "alias" => "vmm-station",
          "device_id" => v3_device_id,
          "connector_id" => v3_connector_id,
          "provider" => "agent_vmm",
          "managed_compute" => true,
          "workload_id" => v3_workload.id,
          "workload_generation" => v3_workload.generation
        },
        transport_id: v3_station_rec["env_id"]
      )

    # Run delayed v2 suspension Oban job now: MUST revoke reg1, preserve reg3 AND preserve v3 dev-station-* workload!
    delayed_v2_job = %Oban.Job{
      args: %{
        "workspace_id" => team["id"],
        "user_id" => owner["id"],
        "binding_id" => "bnd_vmm_r4",
        "binding_version" => v2
      }
    }

    assert :ok = Comma.Workers.TeamWorkspaceSuspension.perform(delayed_v2_job)

    assert SalixStore.Repo.get!(SalixStore.AgentVMM.Registration, reg1_id).status == "revoked"
    assert :ok = SalixStore.AgentVMM.authenticate_registration(reg3_id, cred3)

    assert {:ok, v3_dev_after} =
             SalixEnv.Registry.get_device(
               team["salix_tenant_id"],
               team["default_group_id"],
               v3_device_id
             )

    assert v3_dev_after["status"] == "connected"
    refute v3_connector_id in List.wrap(v3_dev_after["revoked_legacy_connector_ids"])

    # Reconnecting the same workload with its fixed connector_id still succeeds.
    assert {:ok, _transport2, _dev2} =
             SalixEnv.Registry.connect(
               "r4_vmm_node@127.0.0.1",
               %{
                 "tenant_id" => team["salix_tenant_id"],
                 "group_id" => team["default_group_id"],
                 "name" => "VMM Station",
                 "alias" => "vmm-station",
                 "device_id" => v3_device_id,
                 "connector_id" => v3_connector_id,
                 "provider" => "agent_vmm",
                 "managed_compute" => true,
                 "workload_id" => v3_workload.id,
                 "workload_generation" => v3_workload.generation
               },
               transport_id: v3_station_rec["env_id"]
             )

    # Active workspace direct binding_version bump (v3 -> v4) immediately cuts off reg3 AND enqueues cleanup for v3.
    {:ok, _bumped} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "VMM R4 Org",
        org_slug: team["slug"] || unique("vmm-r4-org-3"),
        org_salix_tenant_id: team["salix_tenant_id"],
        bft_user_id: bft_user_id,
        comma_user_id: owner["id"],
        binding_id: "bnd_vmm_r4",
        binding_version: v4
      })

    assert {:error, :unauthorized} =
             SalixStore.AgentVMM.authenticate_registration(reg3_id, cred3)

    assert {:error, :authorization_changed} =
             SalixStore.AgentVMMRegistrations.claim(reg3_id, ticket3, identity3, cred3)

    assert {:error, :registration_inactive} =
             SalixStore.AgentVMM.settle_registration_observation(
               reg3_id,
               "gw-r4",
               "3",
               %{
                 "sequence" => 2,
                 "inventoryWatermark" => 2,
                 "health" => %{"status" => "healthy"}
               }
             )

    enqueued_cleanup? =
      Comma.Repo.exists?(
        from(j in Oban.Job,
          where:
            j.worker == "Comma.Workers.TeamWorkspaceSuspension" and
              fragment("?->>'workspace_id' = ?", j.args, ^team["id"]) and
              fragment("(?->>'binding_version')::bigint = ?", j.args, ^v3)
        )
      )

    assert enqueued_cleanup?
  end

  test "non-map JSON and identity-less device records do not crash Team Workspace offboarding and still revoke sibling devices and VMM hosts" do
    {owner, token} = create_user_and_token!("nonmap_dev_owner")
    org_id = unique("org_nonmap")
    bft_user_id = unique("bft_nonmap")

    {:ok, team} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "NonMap Org",
        org_slug: unique("nonmap-org"),
        org_salix_tenant_id: SalixStore.Ids.new_tenant_id(),
        bft_user_id: bft_user_id,
        comma_user_id: owner["id"],
        binding_id: "bnd_nonmap",
        binding_version: 1
      })

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "R4 Team Tenant", "product" => "cft"},
               team["salix_tenant_id"]
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "R4 Team Group"},
               team["salix_tenant_id"],
               team["default_group_id"]
             )

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])
    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    # Valid sibling user connector
    conn_resp =
      call_router(:post, "/v1/comma/workspaces/#{team["id"]}/connector-token", token, %{
        "name" => "Healthy Mac"
      })

    assert conn_resp.status == 201
    conn_body = Jason.decode!(conn_resp.resp_body)
    valid_hash = :crypto.hash(:sha256, conn_body["token"]) |> Base.encode16(case: :lower)
    assert SalixEnv.ConnectorTokens.credential_active?(valid_hash)

    # Valid sibling VMM Host registration
    vmm_resp =
      call_router(
        :post,
        "/v1/comma/workspaces/#{team["id"]}/compute-nodes/agent-vmm/registrations",
        token,
        %{},
        [{"idempotency-key", unique("req_nonmap_vmm")}]
      )

    assert vmm_resp.status == 200, "vmm_resp got #{vmm_resp.status}: #{vmm_resp.resp_body}"
    reg_id = Jason.decode!(vmm_resp.resp_body)["registration"]["id"]

    # Seed malformed JSON records: null, array, and map missing identity fields (lexicographically before valid device)
    for {suffix, body} <- [
          {"dev_000_null", "null"},
          {"dev_001_array", "[]"},
          {"dev_002_empty_map", "{}"}
        ] do
      key =
        SalixStore.Keys.ctl_group_device(
          team["salix_tenant_id"],
          team["default_group_id"],
          suffix
        )

      assert {:ok, _} = SalixStore.S3.put(key, body)
    end

    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_user_id,
               binding_id: "bnd_nonmap",
               binding_version: 2
             })

    job = %Oban.Job{
      args: %{
        "workspace_id" => team["id"],
        "user_id" => owner["id"],
        "binding_id" => "bnd_nonmap",
        "binding_version" => 2
      }
    }

    assert {:error, {:device_read_failed, _key, _reason}} =
             Comma.Workers.TeamWorkspaceSuspension.perform(job)

    # Both the valid sibling user Connector AND the VMM Host MUST still be revoked despite corrupt JSON siblings.
    refute SalixEnv.ConnectorTokens.credential_active?(valid_hash)
    assert SalixStore.Repo.get!(SalixStore.AgentVMM.Registration, reg_id).status == "revoked"
  end

  test "still.fail plugin install failure cleans up the minted device and frees its directory slot" do
    {owner, token} = create_user_and_token!("sf_cleanup_owner")
    org_id = unique("org_sf_cleanup")

    {:ok, team} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "SF Cleanup Org",
        org_slug: unique("sf-cleanup-org"),
        org_salix_tenant_id: SalixStore.Ids.new_tenant_id(),
        bft_user_id: unique("bft_sf_cleanup"),
        comma_user_id: owner["id"],
        binding_id: "bnd_sf_cleanup",
        binding_version: 1
      })

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "R4 Team Tenant", "product" => "cft"},
               team["salix_tenant_id"]
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "R4 Team Group"},
               team["salix_tenant_id"],
               team["default_group_id"]
             )

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])
    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    defmodule FailingPluginsInstallStub do
      def install(_user, _session, _workspace_id, _plugin_id), do: {:error, :workspace_suspended}
    end

    prev_plugins_mod = SystemsRuntime.get_env(:comma_web, :plugins_mod)
    SystemsRuntime.put_env(:comma_web, :plugins_mod, FailingPluginsInstallStub)

    try do
      fail_resp =
        call_router(
          :post,
          "/v1/comma/workspaces/#{team["id"]}/plugins/stillfail/install",
          token,
          %{
            "contract" => "unified_v1"
          }
        )

      assert fail_resp.status != 200
    after
      if is_nil(prev_plugins_mod),
        do: SystemsRuntime.delete_env(:comma_web, :plugins_mod),
        else: SystemsRuntime.put_env(:comma_web, :plugins_mod, prev_plugins_mod)
    end

    assert {:ok, []} =
             SalixStore.StillfailStations.list_device_ids(
               team["salix_tenant_id"],
               team["default_group_id"]
             )

    # Retrying after recovery leaves exactly one still.fail device slot occupied.
    ok_resp =
      call_router(:post, "/v1/comma/workspaces/#{team["id"]}/plugins/stillfail/install", token, %{
        "contract" => "unified_v1"
      })

    assert ok_resp.status == 200

    assert {:ok, [_only_one_device]} =
             SalixStore.StillfailStations.list_device_ids(
               team["salix_tenant_id"],
               team["default_group_id"]
             )
  end

  test "Team Workspace suspension immediately rejects Connectors and live ConnectorSocket RPCs before Oban runs, and same-second active->active bumps advance Station member revocation monotonically" do
    {owner, token} = create_user_and_token!("r5_live_gate_owner")
    org_id = unique("org_r5_live_gate")
    org_slug = unique("r5-live-gate")
    bft_user_id = unique("bft_r5_live_gate")
    tenant_id = SalixStore.Ids.new_tenant_id()

    {:ok, team} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R5 Live Gate Co",
        org_slug: org_slug,
        org_salix_tenant_id: tenant_id,
        bft_user_id: bft_user_id,
        comma_user_id: owner["id"],
        binding_id: "bnd_r5_live_gate",
        binding_version: 1
      })

    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "R5 Live Gate Tenant", "product" => "cft"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "R5 Live Gate Group"},
               tenant_id,
               group_id
             )

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])
    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    # Mint a Team Workspace Desktop Connector token (v1)
    mint_conn =
      call_router(:post, "/v1/comma/workspaces/#{team["id"]}/connector-token", token, %{
        "name" => "R5 Mac"
      })

    assert mint_conn.status == 201
    mint_body = Jason.decode!(mint_conn.resp_body)
    raw_token = mint_body["token"]
    token_hash = :crypto.hash(:sha256, raw_token) |> Base.encode16(case: :lower)

    assert {:ok, ^tenant_id, rec} = SalixEnv.ConnectorTokens.validate_connector_token(raw_token)
    assert rec["meta"]["workspace_binding_version"] == 1
    assert SalixEnv.ConnectorTokens.credential_active?(token_hash)
    assert :ok = SalixEnv.ConnectorTokens.admit_registration(token_hash)

    # Construct a connected ConnectorSocket state holding this Team Connector's credential_meta
    socket_state = %SalixWeb.ConnectorSocket.State{
      env_id: "run_r5_live_gate",
      connector_run_id: "run_r5_live_gate",
      connection_generation: 1,
      tenant_id: tenant_id,
      group_id: group_id,
      device_id: rec["device_id"],
      connector_id: rec["connector_id"],
      managed_compute: false,
      credential_generation: rec["credential_generation"],
      credential_meta: rec["meta"],
      last_peer_heartbeat_ms: SystemsClock.monotonic_time(:millisecond)
    }

    # While active, heartbeat succeeds
    assert {:push, {:text, _}, _} = SalixWeb.ConnectorSocket.handle_info(:heartbeat, socket_state)

    # Suspend Team Workspace WITHOUT running TeamWorkspaceSuspension Oban worker
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_user_id,
               binding_id: "bnd_r5_live_gate",
               binding_version: 2
             })

    # Pre-Oban: credential_active?, admit_registration, live env_rpc & heartbeat ALL fail immediately!
    refute SalixEnv.ConnectorTokens.credential_active?(token_hash)
    assert {:error, :unauthorized} = SalixEnv.ConnectorTokens.admit_registration(token_hash)

    rpc_ref = make_ref()

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(
               {:env_rpc, rpc_ref, self(), %{"method" => "ping"}},
               socket_state
             )

    assert_received {:env_rpc_reply, ^rpc_ref, {:error, :connector_credential_revoked}}

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(:heartbeat, socket_state)

    # Reactivate to v3, then perform two consecutive active->active binding_version bumps at the EXACT SAME SECOND
    assert {:ok, _} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "R5 Live Gate Co",
               org_slug: org_slug,
               org_salix_tenant_id: tenant_id,
               bft_user_id: bft_user_id,
               comma_user_id: owner["id"],
               binding_id: "bnd_r5_live_gate",
               binding_version: 3
             })

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])

    wm_after_suspend =
      SalixStore.Stations.Revocations.max_revoked_at(group_id, "sub", owner["id"])

    assert is_integer(wm_after_suspend)

    # Freeze clock at the exact same second for back-to-back active->active bumps (v3->v4->v5)

    assert {:ok, _} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "R5 Live Gate Co",
               org_slug: org_slug,
               org_salix_tenant_id: tenant_id,
               bft_user_id: bft_user_id,
               comma_user_id: owner["id"],
               binding_id: "bnd_r5_live_gate",
               binding_version: 4
             })

    wm_after_v4 = SalixStore.Stations.Revocations.max_revoked_at(group_id, "sub", owner["id"])
    assert is_integer(wm_after_v4)
    assert wm_after_v4 > wm_after_suspend

    assert {:ok, _} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "R5 Live Gate Co",
               org_slug: org_slug,
               org_salix_tenant_id: tenant_id,
               bft_user_id: bft_user_id,
               comma_user_id: owner["id"],
               binding_id: "bnd_r5_live_gate",
               binding_version: 5
             })

    wm_after_v5 = SalixStore.Stations.Revocations.max_revoked_at(group_id, "sub", owner["id"])
    assert is_integer(wm_after_v5)
    assert wm_after_v5 > wm_after_v4
  end

  test "SalixEnv.Registry group device scan rejects mismatched key identity and non-map meta without crashing" do
    {owner, token} = create_user_and_token!("r5_reg_scan_owner")
    org_id = unique("org_r5_reg_scan")
    bft_user_id = unique("bft_r5_reg_scan")
    tenant_id = SalixStore.Ids.new_tenant_id()

    {:ok, team} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R5 Reg Scan Co",
        org_slug: unique("r5-reg-scan"),
        org_salix_tenant_id: tenant_id,
        bft_user_id: bft_user_id,
        comma_user_id: owner["id"],
        binding_id: "bnd_r5_reg_scan",
        binding_version: 1
      })

    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "R5 Reg Scan Tenant", "product" => "cft"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "R5 Reg Scan Group"},
               tenant_id,
               group_id
             )

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])
    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    mint_conn =
      call_router(:post, "/v1/comma/workspaces/#{team["id"]}/connector-token", token, %{
        "name" => "Healthy Mac"
      })

    assert mint_conn.status == 201
    healthy_device_id = Jason.decode!(mint_conn.resp_body)["device_id"]

    # Inject (1) a foreign-group record written under this group's key and (2) a corrupt record with string meta
    foreign_key = SalixStore.Keys.ctl_group_device(tenant_id, group_id, "dev_foreign_misplaced")
    corrupt_key = SalixStore.Keys.ctl_group_device(tenant_id, group_id, "dev_corrupt_meta")

    assert {:ok, _} =
             SalixStore.S3.put(
               foreign_key,
               Jason.encode!(%{
                 "tenant_id" => tenant_id,
                 "group_id" => "grp_other_group",
                 "device_id" => "dev_foreign_misplaced",
                 "meta" => %{}
               })
             )

    assert {:ok, _} =
             SalixStore.S3.put(
               corrupt_key,
               Jason.encode!(%{
                 "tenant_id" => tenant_id,
                 "group_id" => group_id,
                 "device_id" => "dev_corrupt_meta",
                 "meta" => "not-a-map"
               })
             )

    assert {:ok, %{records: devices, errors: errors}} =
             SalixEnv.Registry.page_by_group(group_id, limit: 100, on_read_error: :collect)

    assert Enum.map(devices, & &1["device_id"]) == [healthy_device_id]
    error_keys = Enum.map(errors, &elem(&1, 1)) |> MapSet.new()
    assert MapSet.member?(error_keys, foreign_key)
    assert MapSet.member?(error_keys, corrupt_key)
  end

  test "Team Workspace live ConnectorSocket rejects bidirectional frames, relay, tunnels, write streams, PubSub events, and Dashboard/legacy unversioned sockets immediately on suspend" do
    {owner, _token} = create_user_and_token!("r6_live_socket_owner")
    org_id = unique("org_r6_live_socket")
    org_slug = unique("r6-live-socket")
    bft_user_id = unique("bft_r6_live_socket")
    tenant_id = SalixStore.Ids.new_tenant_id()

    {:ok, team} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R6 Live Socket Co",
        org_slug: org_slug,
        org_salix_tenant_id: tenant_id,
        bft_user_id: bft_user_id,
        comma_user_id: owner["id"],
        binding_id: "bnd_r6_live_socket",
        binding_version: 1
      })

    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "R6 Live Socket Tenant", "product" => "cft"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "R6 Live Socket Group"},
               tenant_id,
               group_id
             )

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])
    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    # P1 #2: Salix Dashboard mint path (no meta / no workspace_binding_version passed)
    # must auto-stamp live Team workspace_id + workspace_binding_version.
    assert {:ok, dash_v1} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Dashboard Mac"
             })

    assert {:ok, ^tenant_id, dash_v1_rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(dash_v1["token"])

    assert dash_v1_rec["meta"]["workspace_id"] == team["id"]
    assert dash_v1_rec["meta"]["workspace_binding_version"] == 1

    # Live ConnectorSocket state (versioned + open tunnel + open write stream)
    versioned_state = %SalixWeb.ConnectorSocket.State{
      env_id: "env_r6_ver",
      connector_run_id: "run_r6_ver",
      device_id: dash_v1["device_id"],
      connector_id: dash_v1["connector_id"],
      credential_generation: dash_v1["credential_generation"],
      credential_meta: dash_v1_rec["meta"],
      live_authority_gated?: true,
      connection_generation: 1,
      tenant_id: tenant_id,
      group_id: group_id,
      managed_compute: false,
      last_peer_heartbeat_ms: SystemsClock.monotonic_time(:millisecond),
      connected_at_ms: SystemsClock.monotonic_time(:millisecond),
      tunnels: %{"tun_r6" => %{relay: self(), monitor: make_ref()}},
      write_streams: %{"ws_r6" => %{seq: 0, chunk: nil, finish: nil}}
    }

    # P1 #2: Legacy unversioned Team socket (empty credential_meta, no version, no station id)
    legacy_unversioned_state = %SalixWeb.ConnectorSocket.State{
      env_id: "env_r6_legacy",
      connector_run_id: "run_r6_legacy",
      device_id: "dev_r6_legacy",
      connector_id: "conn_r6_legacy",
      credential_generation: 1,
      credential_meta: %{},
      live_authority_gated?: :unknown,
      connection_generation: 1,
      tenant_id: tenant_id,
      group_id: group_id,
      managed_compute: false,
      last_peer_heartbeat_ms: SystemsClock.monotonic_time(:millisecond),
      connected_at_ms: SystemsClock.monotonic_time(:millisecond)
    }

    # While active on v1, both sockets pass heartbeat.
    assert {:push, {:text, _}, _} =
             SalixWeb.ConnectorSocket.handle_info(:heartbeat, versioned_state)

    assert {:push, {:text, _}, _} =
             SalixWeb.ConnectorSocket.handle_info(:heartbeat, legacy_unversioned_state)

    # Suspend Team Workspace WITHOUT running Oban and WITHOUT waiting for heartbeat.
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_user_id,
               binding_id: "bnd_r6_live_socket",
               binding_version: 2
             })

    # Control-plane inbound :text frame (heartbeat / request / metadata) immediately stops socket.
    hb_frame = Jason.encode!(%{"type" => "heartbeat"})

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_in({hb_frame, [opcode: :text]}, versioned_state)

    req_frame = Jason.encode!(%{"type" => "request", "method" => "task.index", "id" => "req_r6"})

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_in({req_frame, [opcode: :text]}, versioned_state)

    # Control-plane outbound RPC (exec / tunnel open) immediately rejects and stops socket.
    rpc_ref = make_ref()

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(
               {:env_rpc, rpc_ref, self(), %{"id" => "rpc_r6", "method" => "exec"}},
               versioned_state
             )

    assert_received {:env_rpc_reply, ^rpc_ref, {:error, :connector_credential_revoked}}

    # Control-plane read stream & write stream start immediately reject and stop socket.
    read_ref = make_ref()

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(
               {:env_read_stream, read_ref, self(), %{"id" => "rs_r6", "method" => "file.read"}},
               versioned_state
             )

    assert_received {:env_read_stream_reply, ^read_ref, {:error, :connector_credential_revoked}}

    begin_ref = make_ref()

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(
               {:env_write_stream, :begin, begin_ref, self(),
                %{"id" => "ws_begin_r6", "method" => "file.write"}},
               versioned_state
             )

    assert_received {:env_write_stream_reply, ^begin_ref, {:error, :connector_credential_revoked}}

    # P1 #1: Proactive PubSub notifications immediately stop socket.
    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(
               {:comma_station_ws, :authority_changed},
               versioned_state
             )

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(
               {:comma_station_ws, :revoke, %{}},
               versioned_state
             )

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(:connector_authority_revoked, versioned_state)

    # P1 #2: Legacy unversioned Team socket (empty credential_meta) is STILL rejected!
    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(:heartbeat, legacy_unversioned_state)

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_in(
               {hb_frame, [opcode: :text]},
               legacy_unversioned_state
             )

    # P1 #2: Dashboard mint while suspended fails closed.
    assert {:error, :workspace_suspended} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Suspended Dash Mac"
             })

    # P1 #2: Reactivate to v3 -> Dashboard mint stamps v3 and validates; v1 stays rejected.
    assert {:ok, _} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "R6 Live Socket Co",
               org_slug: org_slug,
               org_salix_tenant_id: tenant_id,
               bft_user_id: bft_user_id,
               comma_user_id: owner["id"],
               binding_id: "bnd_r6_live_socket",
               binding_version: 3
             })

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])

    assert {:ok, dash_v3} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Dashboard Mac v3"
             })

    assert {:ok, ^tenant_id, dash_v3_rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(dash_v3["token"])

    assert dash_v3_rec["meta"]["workspace_binding_version"] == 3

    refute SalixEnv.ConnectorTokens.credential_active?(dash_v1_rec["token_hash"])

    assert {:error, :unauthorized} =
             SalixEnv.ConnectorTokens.admit_registration(dash_v1_rec["token_hash"])
  end

  test "active->active binding_version bump leaves revocation watermark untouched on rollback and revokes prior member credentials across same-second bumps" do
    {owner, token} = create_user_and_token!("r6_bump_rev_owner")
    {:ok, _u, session} = Comma.Accounts.resolve_session(token)
    org_id = unique("org_r6_bump_rev")
    org_slug = unique("r6-bump-rev")
    bft_user_id = unique("bft_r6_bump_rev")
    tenant_id = SalixStore.Ids.new_tenant_id()

    {:ok, team} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R6 Bump Rev Co",
        org_slug: org_slug,
        org_salix_tenant_id: tenant_id,
        bft_user_id: bft_user_id,
        comma_user_id: owner["id"],
        binding_id: "bnd_r6_bump_rev",
        binding_version: 1
      })

    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "R6 Bump Rev Tenant", "product" => "cft"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "R6 Bump Rev Group"},
               tenant_id,
               group_id
             )

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])
    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    prior_salix_stations = SystemsRuntime.get_env(:salix_store, :stations)
    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)
    SystemsRuntime.put_env(:salix_store, :stations, kek: :binary.copy(<<0x5A>>, 32))

    on_exit(fn ->
      SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)

      if is_nil(prior_salix_stations),
        do: SystemsRuntime.delete_env(:salix_store, :stations),
        else: SystemsRuntime.put_env(:salix_store, :stations, prior_salix_stations)
    end)

    # Issue a real Station member credential on v1.
    assert {:ok, cred1} =
             Comma.Stations.issue_credential(owner, session, team["id"], %{
               "device" => String.duplicate("a", 64)
             })

    assert is_binary(cred1["credential"])

    # A rolled-back provision (unknown user) must NOT advance the SalixStore revocation watermark.
    assert {:error, :user_not_found} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "R6 Bump Rev Co",
               org_slug: org_slug,
               org_salix_tenant_id: tenant_id,
               bft_user_id: bft_user_id,
               comma_user_id: "69999999-9999-4999-8999-999999999999",
               binding_id: "bnd_r6_bump_rev",
               binding_version: 2
             })

    assert is_nil(SalixStore.Stations.Revocations.max_revoked_at(group_id, "sub", owner["id"]))

    # Commit active -> active bump v1 -> v2: advances watermark post-commit.
    assert {:ok, _} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "R6 Bump Rev Co",
               org_slug: org_slug,
               org_salix_tenant_id: tenant_id,
               bft_user_id: bft_user_id,
               comma_user_id: owner["id"],
               binding_id: "bnd_r6_bump_rev",
               binding_version: 2
             })

    rev1 = SalixStore.Stations.Revocations.max_revoked_at(group_id, "sub", owner["id"])
    assert is_integer(rev1)

    # Issue a fresh Station member credential on v2 (iat > rev1), then bump v2 -> v3 in same second.
    assert {:ok, cred2} =
             Comma.Stations.issue_credential(owner, session, team["id"], %{
               "device" => String.duplicate("b", 64)
             })

    assert is_binary(cred2["credential"])

    assert {:ok, _} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "R6 Bump Rev Co",
               org_slug: org_slug,
               org_salix_tenant_id: tenant_id,
               bft_user_id: bft_user_id,
               comma_user_id: owner["id"],
               binding_id: "bnd_r6_bump_rev",
               binding_version: 3
             })

    rev2 = SalixStore.Stations.Revocations.max_revoked_at(group_id, "sub", owner["id"])
    assert is_integer(rev2) and rev2 > rev1

    # P1 #2: Issue a new credential on v3 -> iat MUST be > rev2. Replaying the exact same
    #        bump event (e.g. Oban worker + retries) MUST keep max_revoked_at at rev2 so the
    #        newly issued credential is NEVER revoked!
    assert {:ok, cred3} =
             Comma.Stations.issue_credential(owner, session, team["id"], %{
               "device" => String.duplicate("c", 64)
             })

    assert cred3["issued_at"] > rev2

    assert :ok =
             Comma.Workers.TeamWorkspaceSuspension.perform(%Oban.Job{
               args: %{
                 "workspace_id" => team["id"],
                 "user_id" => owner["id"],
                 "binding_id" => "bnd_r6_bump_rev",
                 "binding_version" => 2,
                 "suspended_at" => rev2,
                 "guest_collaborator_ids" => [],
                 "removed_member_user_ids" => []
               }
             })

    rev2_after_replay =
      SalixStore.Stations.Revocations.max_revoked_at(group_id, "sub", owner["id"])

    assert rev2_after_replay == rev2
    assert cred3["issued_at"] > rev2_after_replay

    # P1 #2: Post-commit issuance window before Oban/HTTP writes SalixStore.Stations.Revocations:
    #        a committed pending Oban job with cutoff_future = rev2 + 50 MUST be flushed
    #        synchronously by issue_credential so the new credential's iat is strictly > cutoff_future.
    cutoff_future = rev2 + 50

    Oban.insert!(
      Comma.Oban,
      Comma.Workers.TeamWorkspaceSuspension.new(%{
        "workspace_id" => team["id"],
        "user_id" => owner["id"],
        "binding_id" => "bnd_r6_bump_rev",
        "binding_version" => 3,
        "suspended_at" => cutoff_future,
        "guest_collaborator_ids" => [],
        "removed_member_user_ids" => []
      })
    )

    assert {:ok, cred4} =
             Comma.Stations.issue_credential(owner, session, team["id"], %{
               "device" => String.duplicate("d", 64)
             })

    assert cred4["issued_at"] > cutoff_future

    assert SalixStore.Stations.Revocations.max_revoked_at(group_id, "sub", owner["id"]) ==
             cutoff_future
  end

  test "still.fail install failure compensates Salix plugin enablement and leaves zero leaked devices" do
    {owner, token} = create_user_and_token!("r6_stillfail_comp_owner")
    {:ok, _u, session} = Comma.Accounts.resolve_session(token)
    org_id = unique("org_r6_stillfail_comp")
    org_slug = unique("r6-stillfail-comp")
    bft_user_id = unique("bft_r6_stillfail_comp")
    tenant_id = SalixStore.Ids.new_tenant_id()

    {:ok, team} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "R6 Stillfail Comp Co",
        org_slug: org_slug,
        org_salix_tenant_id: tenant_id,
        bft_user_id: bft_user_id,
        comma_user_id: owner["id"],
        binding_id: "bnd_r6_stillfail_comp",
        binding_version: 1
      })

    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "R6 Stillfail Comp Tenant", "product" => "cft"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "R6 Stillfail Comp Group"},
               tenant_id,
               group_id
             )

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])
    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    assert {:ok, ids_before} = Comma.PluginInstallations.installed_plugin_ids(team["id"])
    refute MapSet.member?(ids_before, "stillfail")
    assert {:ok, []} = SalixEnv.StillfailDevices.list(group_id)

    defmodule R6SuspendAfterInstallPlugins do
      def install(user, session, workspace_id, plugin_id) do
        with {:ok, installed} <- Comma.Plugins.install(user, session, workspace_id, plugin_id) do
          import Ecto.Query

          from(w in Comma.Data.Workspace, where: w.id == ^workspace_id)
          |> Comma.Repo.update_all(set: [status: "suspended"])

          {:ok, installed}
        end
      end
    end

    prev_mod = SystemsRuntime.get_env(:comma_web, :plugins_mod)
    SystemsRuntime.put_env(:comma_web, :plugins_mod, R6SuspendAfterInstallPlugins)

    on_exit(fn ->
      if is_nil(prev_mod),
        do: SystemsRuntime.delete_env(:comma_web, :plugins_mod),
        else: SystemsRuntime.put_env(:comma_web, :plugins_mod, prev_mod)
    end)

    assert {:error, :workspace_suspended} =
             CommaWeb.PluginConnections.install(owner, session, team["id"], "stillfail")

    # Both Comma installation AND Salix enablement must be rolled back/disabled, with 0 devices.
    assert {:ok, ids_after} = Comma.PluginInstallations.installed_plugin_ids(team["id"])
    refute MapSet.member?(ids_after, "stillfail")

    {:ok, enablements} = SalixAgent.PluginStore.list_group_enablements(tenant_id, group_id)

    refute Enum.any?(enablements, fn e ->
             e["plugin_id"] == "stillfail" and e["enabled"] == true
           end)

    assert {:ok, []} = SalixEnv.StillfailDevices.list(group_id)
  end

  test "failed still.fail connect-line mint does not disable an already-installed Salix plugin" do
    {owner, token} = create_user_and_token!("r7_stillfail_keep_owner")
    {:ok, _u, session} = Comma.Accounts.resolve_session(token)
    tenant_id = SalixStore.Ids.new_tenant_id()

    team =
      provision_active_team!(
        owner,
        unique("org_r7_sf_keep"),
        "R7 SF Keep",
        unique("bft_sf"),
        tenant_id
      )

    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "R7 SF Keep Tenant", "product" => "cft"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "R7 SF Keep Group"},
               tenant_id,
               group_id
             )

    # First install succeeds.
    assert {:ok, _first} =
             CommaWeb.PluginConnections.install(owner, session, team["id"], "stillfail")

    assert {:ok, ids1} = Comma.PluginInstallations.installed_plugin_ids(team["id"])
    assert MapSet.member?(ids1, "stillfail")

    # Second install fails during mint (workspace suspended after plugins_mod.install).
    defmodule R7SuspendOnSecondInstallPlugins do
      def install(user, session, workspace_id, plugin_id) do
        with {:ok, installed} <- Comma.Plugins.install(user, session, workspace_id, plugin_id) do
          import Ecto.Query

          from(w in Comma.Data.Workspace, where: w.id == ^workspace_id)
          |> Comma.Repo.update_all(set: [status: "suspended"])

          {:ok, installed}
        end
      end
    end

    prev_mod = SystemsRuntime.get_env(:comma_web, :plugins_mod)
    SystemsRuntime.put_env(:comma_web, :plugins_mod, R7SuspendOnSecondInstallPlugins)

    on_exit(fn ->
      if is_nil(prev_mod),
        do: SystemsRuntime.delete_env(:comma_web, :plugins_mod),
        else: SystemsRuntime.put_env(:comma_web, :plugins_mod, prev_mod)
    end)

    assert {:error, :workspace_suspended} =
             CommaWeb.PluginConnections.install(owner, session, team["id"], "stillfail")

    # Because stillfail was already installed before the failing attempt, Salix enablement MUST stay enabled!
    {:ok, enablements} = SalixAgent.PluginStore.list_group_enablements(tenant_id, group_id)

    assert Enum.any?(enablements, fn e ->
             e["plugin_id"] == "stillfail" and e["enabled"] == true
           end)
  end

  test "ConnectorSocket gates legacy device_kind Team tokens, skips DB on Personal Desktop and Team data-plane frames, and enforces partition-safe control-plane cutoff" do
    {member, _member_token} = create_user_and_token!("r10_socket_policy")
    org_id = unique("org_r10_policy")
    bft_uid = unique("bft_r10_policy")
    tenant_id = SalixStore.Ids.new_tenant_id()
    team = provision_active_team!(member, org_id, "R10 Policy Co", bft_uid, tenant_id)
    group_id = team["default_group_id"]

    # 1. Personal Desktop Connector: live_authority_gated? == false -> 0 DB queries across 40+ callbacks.
    {personal_user, _personal_token} = create_user_and_token!("r10_personal_fastpath")
    personal_tenant_id = SalixStore.Ids.new_tenant_id()
    personal_group_id = SalixStore.Ids.new_group_id(personal_tenant_id)

    personal_ws =
      Repo.insert!(%Workspace{
        id: "wsp_r10_personal_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        name: "R10 Personal",
        kind: "standard",
        status: "active",
        owner_user_id: personal_user["id"],
        salix_tenant_id: personal_tenant_id,
        salix_group_id: personal_group_id,
        group_generation: "gen_1",
        salix_router_agent_id: "agt_r10_personal",
        billing_owner_id: personal_user["id"]
      })

    personal_rec = %{
      "tenant_id" => personal_ws.salix_tenant_id,
      "group_id" => personal_ws.salix_group_id,
      "device_id" => "dev_r10_personal",
      "meta" => %{
        "owner_user_id" => personal_user["id"],
        "workspace_id" => personal_ws.id,
        "surface" => "comma",
        "credential_origin" => "workspace_connector"
      }
    }

    refute SalixEnv.ConnectorTokens.live_authority_gated?(personal_rec)

    personal_state = %SalixWeb.ConnectorSocket.State{
      env_id: "env_r10_personal",
      connector_run_id: "run_r10_personal",
      device_id: "dev_r10_personal",
      connector_id: "conn_r10_personal",
      credential_generation: 1,
      credential_meta: personal_rec["meta"],
      live_authority_gated?: false,
      connection_generation: 1,
      tenant_id: personal_ws.salix_tenant_id,
      group_id: personal_ws.salix_group_id,
      managed_compute: false,
      last_peer_heartbeat_ms: SystemsClock.monotonic_time(:millisecond),
      connected_at_ms: SystemsClock.monotonic_time(:millisecond),
      tunnels: %{"tun_p" => %{relay: self(), monitor: make_ref()}}
    }

    handler_id = "r10-sql-count-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    counter = :counters.new(1, [:atomics])

    :ok =
      :telemetry.attach_many(
        handler_id,
        [[:comma, :repo, :query], [:salix_store, :repo, :query]],
        fn _event, _meas, _meta, ctr -> :counters.add(ctr, 1, 1) end,
        counter
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    hb_frame = Jason.encode!(%{"type" => "heartbeat"})
    before_personal = :counters.get(counter, 1)

    Enum.reduce(1..20, personal_state, fn _, st ->
      assert {:ok, st} = SalixWeb.ConnectorSocket.handle_in({hb_frame, [opcode: :text]}, st)
      assert {:push, _, st} = SalixWeb.ConnectorSocket.handle_info(:heartbeat, st)
      st
    end)

    assert :counters.get(counter, 1) - before_personal == 0

    # 2. P1 #2: Legacy device_kind (pre-upgrade still.fail) credential WITHOUT
    #    workspace_binding_version on an initial Team Workspace binding (v1)
    #    MUST be classified live_authority_gated? == true via team_workspace_group?/2.
    legacy_stillfail_rec = %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "device_id" => "dev_r10_legacy_sf",
      "meta" => %{
        "owner_user_id" => member["id"],
        "workspace_id" => team["id"],
        "device_kind" => "stillfail",
        "surface" => "comma"
      }
    }

    assert SalixEnv.ConnectorTokens.live_authority_gated?(legacy_stillfail_rec)
    assert SalixEnv.ConnectorTokens.credential_live_authorized?(legacy_stillfail_rec)

    legacy_sf_state = %SalixWeb.ConnectorSocket.State{
      env_id: "env_r10_legacy_sf",
      connector_run_id: "run_r10_legacy_sf",
      device_id: "dev_r10_legacy_sf",
      connector_id: "conn_r10_legacy_sf",
      credential_generation: 1,
      credential_meta: legacy_stillfail_rec["meta"],
      live_authority_gated?: :unknown,
      connection_generation: 1,
      tenant_id: tenant_id,
      group_id: group_id,
      managed_compute: false,
      last_peer_heartbeat_ms: SystemsClock.monotonic_time(:millisecond),
      connected_at_ms: SystemsClock.monotonic_time(:millisecond),
      tunnels: %{"tun_t" => %{relay: self(), monitor: make_ref()}},
      write_streams: %{"ws_t" => %{seq: 0, chunk: nil, finish: nil, timeout_timer: nil}}
    }

    assert {:push, {:text, _}, legacy_sf_state} =
             SalixWeb.ConnectorSocket.handle_info(:heartbeat, legacy_sf_state)

    assert legacy_sf_state.live_authority_gated? == true

    # 3. Data-plane frames on a live Team Workspace socket incur ZERO Postgres queries
    #    (20 inbound binary/stream + 20 outbound tunnel_send / relay_packet).
    stream_frame =
      Jason.encode!(%{
        "type" => "stream",
        "id" => "unknown_stream",
        "stream" => %{"channel" => "stdout", "bytes" => "hi", "seq" => 1}
      })

    before_data = :counters.get(counter, 1)

    legacy_sf_state =
      Enum.reduce(1..20, legacy_sf_state, fn _, st ->
        assert {:ok, st} = SalixWeb.ConnectorSocket.handle_in({stream_frame, [opcode: :text]}, st)

        assert {:ok, st} =
                 SalixWeb.ConnectorSocket.handle_in({<<1, 2, 3>>, [opcode: :binary]}, st)

        assert {:push, _, st} =
                 SalixWeb.ConnectorSocket.handle_info(
                   {:env_tunnel_send, self(), "tun_t", %{"channel" => "tcp", "bytes" => "x"}},
                   st
                 )

        assert {:ok, st} =
                 SalixWeb.ConnectorSocket.handle_info(
                   {:station_relay_packet, "peer_1", {tenant_id, group_id}, <<9, 8>>},
                   st
                 )

        st
      end)

    assert :counters.get(counter, 1) - before_data == 0

    # 4. Simulate pre-existing network partition (DB suspended directly WITHOUT any
    #    PubSub event or cluster RPC): ZERO 5-second positive cache means the very
    #    next control-plane operation or heartbeat rejects immediately!
    from(w in Workspace, where: w.id == ^team["id"])
    |> Repo.update_all(set: [status: "suspended", binding_version: 2])

    rpc_ref = make_ref()

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(
               {:env_rpc, rpc_ref, self(), %{"id" => "rpc_part", "method" => "exec"}},
               legacy_sf_state
             )

    assert_received {:env_rpc_reply, ^rpc_ref, {:error, :connector_credential_revoked}}

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(:heartbeat, legacy_sf_state)

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_in({hb_frame, [opcode: :text]}, legacy_sf_state)

    # Active data-plane socket also disconnects immediately upon PubSub authority event.
    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(
               {:comma_station_ws, :authority_changed},
               legacy_sf_state
             )
  end

  test "ConnectorSocket deduplicates group_topic subscriptions across real mesh on/off & renewal, and suspend publishes to legacy Comma workspace topic" do
    prior_comma_stations = SystemsRuntime.get_env(:comma_core, :stations)
    prior_salix_stations = SystemsRuntime.get_env(:salix_store, :stations)
    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)
    SystemsRuntime.put_env(:salix_store, :stations, kek: :binary.copy(<<0x5A>>, 32))

    SystemsRuntime.put_env(:comma_core, :stations,
      origin: "https://api.comma.test",
      relay_urls: ["https://relay.comma.test"]
    )

    on_exit(fn ->
      if is_nil(prior_comma_stations),
        do: SystemsRuntime.delete_env(:comma_core, :stations),
        else: SystemsRuntime.put_env(:comma_core, :stations, prior_comma_stations)

      if is_nil(prior_salix_stations),
        do: SystemsRuntime.delete_env(:salix_store, :stations),
        else: SystemsRuntime.put_env(:salix_store, :stations, prior_salix_stations)
    end)

    {member, _token} = create_user_and_token!("r10_pubsub_dedup")
    org_id = unique("org_r10_dedup")
    bft_uid = unique("bft_r10_dedup")
    team = provision_active_team!(member, org_id, "R10 Dedup Org", bft_uid)

    tenant_id = team["salix_tenant_id"]
    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "R10 Dedup Tenant", "product" => "comma"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "R10 Dedup Group"},
               tenant_id,
               group_id
             )

    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    # Mint a live Team Workspace connector token + renew token for the same device.
    assert {:ok, tok1} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Dedup Mac",
               "expires_in_seconds" => 600,
               "meta" => %{"owner_user_id" => member["id"], "workspace_id" => team["id"]}
             })

    assert {:ok, ^tenant_id, rec1} =
             SalixEnv.ConnectorTokens.validate_connector_token(tok1["token"])

    {:ok, transport_id, %{"connector_run_id" => run_id, "connection_generation" => conn_gen}} =
      SalixEnv.Registry.connect(
        Atom.to_string(node()),
        %{
          "tenant_id" => tenant_id,
          "group_id" => group_id,
          "device_id" => tok1["device_id"],
          "connector_id" => tok1["connector_id"],
          "meta" => rec1["meta"]
        },
        credential_generation: tok1["credential_generation"],
        token_expires_at: rec1["expires_at"]
      )

    # Initialize ConnectorSocket in current process so we observe PubSub
    # deliveries directly across init -> real signed mesh enable -> renew -> real mesh_unlisten.
    state =
      case SalixWeb.ConnectorSocket.init(
             env_id: transport_id,
             connection_generation: conn_gen,
             connector_run_id: run_id,
             device_id: tok1["device_id"],
             connector_id: tok1["connector_id"],
             credential_generation: tok1["credential_generation"],
             credential_meta: rec1["meta"],
             tenant_id: tenant_id,
             group_id: group_id,
             owner_user_id: member["id"],
             managed_compute: false
           ) do
        {:push, _, st} -> st
        {:ok, st} -> st
      end

    assert state.live_authority_gated? == true
    assert state.subscribed_group_topic? == true
    assert is_binary(state.relay_challenge) and state.relay_challenge != ""

    # P2 #4: Send a REAL Ed25519-signed relay_register with mesh: true so StationRelay accepts it.
    {pub_key, priv_key} = SystemsRuntime.Proc.generate_key(:eddsa, :ed25519)
    endpoint_id = Base.encode16(pub_key, case: :lower)
    relay_msg = "comma-salix-relay-v1:" <> state.connector_run_id <> ":" <> state.relay_challenge

    relay_sig =
      Base.encode64(SystemsRuntime.Proc.sign(:eddsa, :none, relay_msg, [priv_key, :ed25519]))

    mesh_on =
      Jason.encode!(%{
        "type" => "request",
        "method" => "relay_register",
        "id" => "mesh_on_1",
        "params" => %{
          "endpoint_id" => endpoint_id,
          "signature" => relay_sig,
          "mesh" => true
        }
      })

    assert {:push, {:text, mesh_on_raw}, state} =
             SalixWeb.ConnectorSocket.handle_in({mesh_on, [opcode: :text]}, state)

    mesh_on_reply = Jason.decode!(mesh_on_raw)

    assert %{
             "id" => "mesh_on_1",
             "type" => "response",
             "result" => %{"ok" => true, "mesh" => %{"workspace" => ^group_id}, "mesh_seq" => 0}
           } = mesh_on_reply

    assert state.mesh_seq == 0
    assert state.subscribed_group_topic? == true

    # Renew credential on the same socket.
    assert {:ok, tok2} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Dedup Mac",
               "expires_in_seconds" => 600,
               "stable_device_id" => tok1["device_id"],
               "meta" => %{"owner_user_id" => member["id"], "workspace_id" => team["id"]}
             })

    renew_frame =
      Jason.encode!(%{
        "type" => "request",
        "method" => "connector_credential_renew",
        "id" => "renew_1",
        "params" => %{"token" => tok2["token"]}
      })

    assert {:push, {:text, renew_raw}, state} =
             SalixWeb.ConnectorSocket.handle_in({renew_frame, [opcode: :text]}, state)

    assert %{"id" => "renew_1", "type" => "response"} = Jason.decode!(renew_raw)
    assert state.credential_generation == tok2["credential_generation"]

    # Broadcast ONE revocation on group_topic -> must arrive EXACTLY ONCE (not 2x or 3x!).
    SalixStore.Stations.Events.revoked(group_id, %{
      "kind" => "sub",
      "subject" => "u_test",
      "at" => 1
    })

    assert_received {:comma_station_ws, :revoke, %{"subject" => "u_test"}}
    refute_received {:comma_station_ws, :revoke, %{"subject" => "u_test"}}

    # P2 #4: Trigger real mesh_unlisten by demoting the member to read-only ("viewer"),
    # which keeps Team live authority active while device_mesh/1 returns nil on relay_register.
    {1, _} =
      Repo.update_all(
        from(m in Comma.Data.WorkspaceMembership,
          where: m.workspace_id == ^team["id"] and m.user_id == ^member["id"]
        ),
        set: [role: "viewer"]
      )

    mesh_off =
      Jason.encode!(%{
        "type" => "request",
        "method" => "relay_register",
        "id" => "mesh_off_1",
        "params" => %{
          "endpoint_id" => endpoint_id,
          "signature" => relay_sig,
          "mesh" => true
        }
      })

    assert {:push, {:text, mesh_off_raw}, state} =
             SalixWeb.ConnectorSocket.handle_in({mesh_off, [opcode: :text]}, state)

    assert %{"id" => "mesh_off_1", "type" => "response", "result" => %{"ok" => true}} ==
             Jason.decode!(mesh_off_raw)

    assert is_nil(state.mesh_seq)
    assert state.subscribed_group_topic? == true

    # Live authority subscription on group_topic MUST still be active after mesh_unlisten.
    SalixStore.Stations.Events.revoked(group_id, %{
      "kind" => "sub",
      "subject" => "u_after_mesh_off",
      "at" => 2
    })

    assert_received {:comma_station_ws, :revoke, %{"subject" => "u_after_mesh_off"}}
    refute_received {:comma_station_ws, :revoke, %{"subject" => "u_after_mesh_off"}}

    # Rolling-upgrade compatibility: suspend_for_member publishes on BOTH
    # group_topic AND legacy Comma.Stations.Window workspace_topic when window is open.
    legacy_topic = Comma.Stations.Window.listen_group(group_id)
    on_exit(fn -> Comma.Stations.Window.unlisten(legacy_topic) end)

    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               binding_id: team["binding_id"],
               binding_version: 2
             })

    assert_received {:comma_station_ws, :revoke, %{}}

    if Comma.Stations.Window.open?() do
      assert_received {:comma_station_ws, :revoke, %{}}
    end

    # The live Team socket (even after mesh_unlisten) disconnects immediately on the revoke event.
    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info({:comma_station_ws, :revoke, %{}}, state)
  end

  test "Team Workspace member device station receives no org tenant LLM profiles and is refused share.get/share.lend while Personal station still receives its accounts" do
    {member, _token} = create_user_and_token!("r11_team_profiles")
    org_id = unique("org_r11_prof")
    bft_uid = unique("bft_r11_prof")
    team = provision_active_team!(member, org_id, "R11 Profiles Org", bft_uid)

    tenant_id = team["salix_tenant_id"]
    group_id = team["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "R11 Team Tenant", "product" => "comma"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "R11 Team Group"},
               tenant_id,
               group_id
             )

    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team)

    # Plant an org-level Anthropic API key in the Team Workspace's shared tenant.
    assert {:ok, org_account} =
             SalixAgent.AccountPool.create(tenant_id, %{
               "credential_kind" => "provider_api_key",
               "source" => "anthropic",
               "api_key" => "sk-ant-org-secret-r11-never-leak",
               "name" => "Org Shared Anthropic"
             })

    assert {:ok, tok} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Member Laptop",
               "meta" => %{"owner_user_id" => member["id"], "workspace_id" => team["id"]}
             })

    assert {:ok, ^tenant_id, rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(tok["token"])

    {:ok, _transport_id, %{"connector_run_id" => run_id}} =
      SalixEnv.Registry.connect(
        Atom.to_string(node()),
        %{
          "tenant_id" => tenant_id,
          "group_id" => group_id,
          "device_id" => tok["device_id"],
          "connector_id" => tok["connector_id"],
          "meta" => rec["meta"]
        },
        credential_generation: tok["credential_generation"]
      )

    team_conn = %{
      tenant_id: tenant_id,
      group_id: group_id,
      device_id: tok["device_id"],
      connector_run_id: run_id,
      owner_user_id: member["id"]
    }

    # P1 #1: Team member is an enroller (can enroll local computers) yet MUST NOT
    # be lent the org tenant's LLM accounts via StationProfiles or share.*.
    assert SalixStore.StationMembers.enroller?(tenant_id, group_id, member["id"]) == true

    assert SalixStore.StationMembers.device_accounts_allowed?(tenant_id, group_id, member["id"]) ==
             false

    assert {:ok, []} = SalixWeb.StationProfiles.profiles(team_conn)

    org_share_id =
      "sh-" <>
        (:crypto.hash(:sha256, tenant_id <> ":" <> org_account["id"])
         |> Base.encode32(case: :lower, padding: false)
         |> binary_part(0, 24))

    assert {:error, "this station is not lent the workspace's accounts"} =
             SalixWeb.StationProfiles.handle(team_conn, "share.get", %{"id" => org_share_id})

    assert {:error, "this station is not lent the workspace's accounts"} =
             SalixWeb.StationProfiles.handle(team_conn, "share.lend", %{"id" => org_share_id})

    # P1 #1 (Round 12): Member's Agent VMM Host `group_station` Workload connection
    # omits `owner_user_id` and invokes both `profiles/1` and `handle/4` with
    # `%{"owner" => "group_station"}`. It MUST ALSO receive 0 org accounts and
    # be refused `share.get` / `share.lend`.
    assert SalixStore.StationMembers.workspace_accounts_allowed?(tenant_id, group_id) == false

    team_vmm_conn = Map.delete(team_conn, :owner_user_id)
    assert {:ok, _} = SalixEnv.StationConnection.authorize(team_vmm_conn)
    assert {:ok, []} = SalixWeb.StationProfiles.profiles(team_vmm_conn)

    # A membership read that fails (here: in a transaction a failed statement
    # aborted) is no answer. The station is sent nothing and keeps what it was
    # lent, instead of an empty list that takes its accounts away.
    Comma.Repo.transaction(fn ->
      assert {:error, _} = Comma.Repo.query("SELECT 1/0")
      assert {:error, _} = SalixWeb.StationProfiles.profiles(team_vmm_conn)
      assert {:error, _} = SalixWeb.StationProfiles.profiles(team_conn)
      Comma.Repo.rollback(:read_failed)
    end)

    assert {:error, "this station does not share that"} =
             SalixWeb.StationProfiles.handle(
               team_vmm_conn,
               %{"owner" => "group_station"},
               "share.get",
               %{"id" => org_share_id}
             )

    assert {:error, "this station does not share that"} =
             SalixWeb.StationProfiles.handle(
               team_vmm_conn,
               %{"owner" => "group_station"},
               "share.lend",
               %{"id" => org_share_id}
             )

    # Control: a Personal ("standard") Workspace owner's device station STILL receives its own account.
    {p_user, _p_token} = create_user_and_token!("r11_personal_profiles")
    p_tenant_id = SalixStore.Ids.new_tenant_id()
    p_group_id = SalixStore.Ids.new_group_id(p_tenant_id)

    p_ws =
      Repo.insert!(%Workspace{
        id: "wsp_r11_personal_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        name: "Personal Profiles WS",
        owner_user_id: p_user["id"],
        billing_owner_id: p_user["id"],
        kind: "standard",
        status: "active",
        salix_tenant_id: p_tenant_id,
        salix_group_id: p_group_id,
        group_generation: "gen_1",
        salix_router_agent_id: "agt_r11_personal"
      })

    Repo.insert!(%Comma.Data.WorkspaceMembership{
      workspace_id: p_ws.id,
      user_id: p_user["id"],
      role: "owner",
      status: "active"
    })

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "R11 Personal Tenant", "product" => "comma"},
               p_tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "R11 Personal Group"},
               p_tenant_id,
               p_group_id
             )

    assert {:ok, p_account} =
             SalixAgent.AccountPool.create(p_tenant_id, %{
               "credential_kind" => "provider_api_key",
               "source" => "anthropic",
               "api_key" => "sk-ant-personal-ok-r11",
               "name" => "Personal Anthropic"
             })

    assert {:ok, p_tok} =
             SalixEnv.ConnectorTokens.create_group_connector_token(p_group_id, p_tenant_id, %{
               "name" => "Personal Mac",
               "meta" => %{"owner_user_id" => p_user["id"], "workspace_id" => p_ws.id}
             })

    assert {:ok, ^p_tenant_id, p_rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(p_tok["token"])

    {:ok, _p_transport, %{"connector_run_id" => p_run_id}} =
      SalixEnv.Registry.connect(
        Atom.to_string(node()),
        %{
          "tenant_id" => p_tenant_id,
          "group_id" => p_group_id,
          "device_id" => p_tok["device_id"],
          "connector_id" => p_tok["connector_id"],
          "meta" => p_rec["meta"]
        },
        credential_generation: p_tok["credential_generation"]
      )

    p_conn = %{
      tenant_id: p_tenant_id,
      group_id: p_group_id,
      device_id: p_tok["device_id"],
      connector_run_id: p_run_id,
      owner_user_id: p_user["id"]
    }

    assert SalixStore.StationMembers.device_accounts_allowed?(
             p_tenant_id,
             p_group_id,
             p_user["id"]
           ) ==
             true

    assert {:ok, [shared]} = SalixWeb.StationProfiles.profiles(p_conn)
    assert shared["profile"]["key"] == "sk-ant-personal-ok-r11"

    assert {:ok, %{"profile" => %{"key" => "sk-ant-personal-ok-r11"}}} =
             SalixWeb.StationProfiles.handle(p_conn, "share.get", %{"id" => shared["id"]})

    # P1-1: Real Agent VMM Host Workload owner (both `group_station` and `group_default`
    # with `provider: "agent_vmm"`) on Team Workspace is denied org LLM accounts on BOTH
    # a full Comma node AND a standalone Salix node (`:station_members == []`).
    for vmm_owner <- [
          %{"owner" => "group_station", "provider" => "agent_vmm"},
          %{"owner" => "group_default", "provider" => "agent_vmm"}
        ] do
      assert {:error, "this station does not share that"} =
               SalixWeb.StationProfiles.handle(
                 team_vmm_conn,
                 vmm_owner,
                 "share.get",
                 %{"id" => org_share_id}
               )

      assert {:error, "this station does not share that"} =
               SalixWeb.StationProfiles.handle(
                 team_vmm_conn,
                 vmm_owner,
                 "share.lend",
                 %{"id" => org_share_id}
               )
    end

    # P1-1: Platform-hosted Cloudflare default Cloud VM (`owner: "group_default",
    # provider: "cloudflare"`) RETAINS workspace LLM accounts (both full Comma and standalone).
    assert {:ok, %{"profile" => %{"key" => "sk-ant-org-secret-r11-never-leak"}}} =
             SalixWeb.StationProfiles.handle(
               team_vmm_conn,
               %{"owner" => "group_default", "provider" => "cloudflare"},
               "share.get",
               %{"id" => org_share_id}
             )

    # P2-3: Platform-hosted L4ES coding sandbox on Team Workspace (`owner: "coding_task",
    # provider: "l4es"`) RETAINS access to its assigned org account so runtime picker,
    # placement validation, and delivered profiles stay consistent.
    for coding_owner <- [
          %{"owner" => "coding_task", "provider" => "l4es", "account_id" => org_account["id"]},
          %{"owner" => "coding_task", "provider" => "l4es"}
        ] do
      assert {:ok, %{"profile" => %{"key" => "sk-ant-org-secret-r11-never-leak"}}} =
               SalixWeb.StationProfiles.handle(
                 team_vmm_conn,
                 coding_owner,
                 "share.get",
                 %{"id" => org_share_id}
               )
    end

    # Control: Personal ("standard") Workspace Workload (`group_station`, `provider: "agent_vmm"`)
    # STILL receives its own account on a full Comma node.
    assert SalixStore.StationMembers.vmm_host_accounts_allowed?(p_tenant_id, p_group_id) == true
    p_vmm_conn = Map.delete(p_conn, :owner_user_id)
    assert {:ok, [vmm_shared]} = SalixWeb.StationProfiles.profiles(p_vmm_conn)
    assert vmm_shared["profile"]["key"] == "sk-ant-personal-ok-r11"

    assert {:ok, %{"profile" => %{"key" => "sk-ant-personal-ok-r11"}}} =
             SalixWeb.StationProfiles.handle(
               p_vmm_conn,
               %{"owner" => "group_station", "provider" => "agent_vmm"},
               "share.get",
               %{"id" => vmm_shared["id"]}
             )

    # P1-1 Standalone Salix topology (`COMMA_SUBSYSTEMS=salix` where `CommaWeb.Application`
    # is NOT started, so `:salix_store, :station_members` is `[]`):
    # `vmm_host_accounts_allowed?/2` MUST fail closed (`false`), so neither Team nor
    # unverified VMM Hosts can pull org LLM accounts without explicit product authorization,
    # while platform-hosted L4ES coding sandboxes keep working.
    prev_members = SystemsRuntime.get_env(:salix_store, :station_members)
    SystemsRuntime.put_env(:salix_store, :station_members, [])

    try do
      assert SalixStore.StationMembers.vmm_host_accounts_allowed?(tenant_id, group_id) == false

      assert SalixStore.StationMembers.vmm_host_accounts_allowed?(p_tenant_id, p_group_id) ==
               false

      assert {:ok, []} = SalixWeb.StationProfiles.profiles(team_vmm_conn)

      assert {:error, "this station does not share that"} =
               SalixWeb.StationProfiles.handle(
                 team_vmm_conn,
                 %{"owner" => "group_station", "provider" => "agent_vmm"},
                 "share.get",
                 %{"id" => org_share_id}
               )

      assert {:ok, %{"profile" => %{"key" => "sk-ant-org-secret-r11-never-leak"}}} =
               SalixWeb.StationProfiles.handle(
                 team_vmm_conn,
                 %{
                   "owner" => "coding_task",
                   "provider" => "l4es",
                   "account_id" => org_account["id"]
                 },
                 "share.get",
                 %{"id" => org_share_id}
               )

      assert {:ok, %{"profile" => %{"key" => "sk-ant-org-secret-r11-never-leak"}}} =
               SalixWeb.StationProfiles.handle(
                 team_vmm_conn,
                 %{"owner" => "group_default", "provider" => "cloudflare"},
                 "share.get",
                 %{"id" => org_share_id}
               )
    after
      if is_nil(prev_members),
        do: SystemsRuntime.delete_env(:salix_store, :station_members),
        else: SystemsRuntime.put_env(:salix_store, :station_members, prev_members)
    end

    assert is_binary(p_account["id"])
  end

  defmodule R11UnavailableTeamWorkspaces do
    def team_workspace_group_status(_tenant_id, _group_id), do: :unavailable
    def connector_credential_authorized?(_tenant_id, _group_id, _meta), do: false
    def prepare_connector_mint_meta(_tenant_id, _group_id, _meta), do: {:error, :unavailable}
  end

  test "unavailable Comma.Repo classification fails closed and never permanently exempts legacy Team sockets" do
    {member, _token} = create_user_and_token!("r11_repo_unavail")
    org_id = unique("org_r11_unavail")
    bft_uid = unique("bft_r11_unavail")
    team = provision_active_team!(member, org_id, "R11 Unavail Org", bft_uid)

    tenant_id = team["salix_tenant_id"]
    group_id = team["default_group_id"]

    # Legacy unversioned Team credential (no workspace_binding_version, no enrolled_station_id).
    legacy_rec = %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "meta" => %{"owner_user_id" => member["id"], "device_kind" => "mac"}
    }

    prev_mod = SystemsRuntime.get_env(:salix_env, :team_workspaces_mod)
    SystemsRuntime.put_env(:salix_env, :team_workspaces_mod, R11UnavailableTeamWorkspaces)

    on_exit(fn ->
      if is_nil(prev_mod),
        do: SystemsRuntime.delete_env(:salix_env, :team_workspaces_mod),
        else: SystemsRuntime.put_env(:salix_env, :team_workspaces_mod, prev_mod)
    end)

    # P1 #2: While Repo classification is :unavailable, live_authority_gated? MUST return true
    # (never permanently exempt!) and live authorization MUST fail closed (false).
    assert SalixEnv.ConnectorTokens.live_authority_gated?(legacy_rec) == true
    assert SalixEnv.ConnectorTokens.credential_live_authorized?(legacy_rec) == false

    # Restore real TeamWorkspaces (simulating Repo recovery).
    if is_nil(prev_mod),
      do: SystemsRuntime.delete_env(:salix_env, :team_workspaces_mod),
      else: SystemsRuntime.put_env(:salix_env, :team_workspaces_mod, prev_mod)

    assert Comma.TeamWorkspaces.team_workspace_group_status(tenant_id, group_id) == :yes
    assert SalixEnv.ConnectorTokens.live_authority_gated?(legacy_rec) == true
    assert SalixEnv.ConnectorTokens.credential_live_authorized?(legacy_rec) == true

    # Suspend the Team Workspace after Repo recovery -> live socket disconnects on heartbeat & control op.
    assert :ok =
             TeamWorkspaces.suspend_for_member(%{
               org_id: org_id,
               bft_user_id: bft_uid,
               binding_id: team["binding_id"],
               binding_version: 2
             })

    assert SalixEnv.ConnectorTokens.credential_live_authorized?(legacy_rec) == false

    recovered_state = %SalixWeb.ConnectorSocket.State{
      env_id: "env_r11_recovered",
      tenant_id: tenant_id,
      group_id: group_id,
      device_id: "dev_r11_recovered",
      connector_run_id: "run_r11_recovered",
      owner_user_id: member["id"],
      credential_meta: legacy_rec["meta"],
      live_authority_gated?: true,
      managed_compute: false
    }

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(:heartbeat, recovered_state)

    req_frame = Jason.encode!(%{"type" => "request", "method" => "ping", "id" => "r11_1"})

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_in({req_frame, [opcode: :text]}, recovered_state)
  end

  test "real Comma.TeamWorkspaces distinguishes standalone Salix from transient Comma.Repo outage across Team, Personal, and BFT records" do
    {member, _token} = create_user_and_token!("r13_release_modes")
    org_id = unique("org_r13_modes")
    bft_uid = unique("bft_r13_modes")
    team = provision_active_team!(member, org_id, "R13 Modes Org", bft_uid)

    team_tenant_id = team["salix_tenant_id"]
    team_group_id = team["default_group_id"]

    # Confirm durable Team Workspace marker was persisted into SalixStore.TenantConfigs.
    assert {:ok, %{"value" => %{"kind" => "team"}}} =
             SalixStore.TenantConfigs.get(
               team_tenant_id,
               "team_workspace_group:" <> team_group_id
             )

    # Legacy unversioned Team Connector (NO workspace_id, NO workspace_binding_version).
    legacy_team_rec = %{
      "tenant_id" => team_tenant_id,
      "group_id" => team_group_id,
      "meta" => %{"owner_user_id" => member["id"], "device_kind" => "mac"}
    }

    # Real Personal ("standard") Station record (ALWAYS carries workspace_id + surface="comma").
    {p_user, _p_tok} = create_user_and_token!("r13_personal_standalone")
    p_tenant_id = SalixStore.Ids.new_tenant_id()
    p_group_id = SalixStore.Ids.new_group_id(p_tenant_id)
    p_ws_id = "wsp_r13_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    Repo.insert!(%Workspace{
      id: p_ws_id,
      name: "R13 Personal WS",
      owner_user_id: p_user["id"],
      billing_owner_id: p_user["id"],
      kind: "standard",
      status: "active",
      salix_tenant_id: p_tenant_id,
      salix_group_id: p_group_id,
      group_generation: "gen_1",
      salix_router_agent_id: "agt_r13_personal"
    })

    # Admit real Personal and BFT stations into SalixStore.Stations so live roster
    # checks succeed on standalone Salix just as in real production enrollments!
    {:ok, _} =
      Salix.Control.Tenants.create_preallocated(
        %{"name" => "R13 Personal Standalone Tenant", "product" => "comma"},
        p_tenant_id
      )

    {:ok, _} =
      Salix.Control.Groups.create_preallocated(
        %{"name" => "R13 Personal Standalone Group"},
        p_tenant_id,
        p_group_id
      )

    p_st_id =
      :crypto.hash(:sha256, "r13_personal_#{p_ws_id}") |> Base.encode16(case: :lower)

    {:ok, p_st_row, _} =
      SalixStore.Stations.admit(p_tenant_id, p_group_id, p_st_id, %{name: "Personal Mac"})

    personal_station_rec = %{
      "tenant_id" => p_tenant_id,
      "group_id" => p_group_id,
      "meta" => %{
        "owner_user_id" => p_user["id"],
        "workspace_id" => p_ws_id,
        "surface" => "comma",
        "enrolled_station_id" => p_st_row.id,
        "enrolled_station_at" => DateTime.to_unix(p_st_row.enrolled_at, :microsecond)
      }
    }

    personal_desktop_rec = %{
      "tenant_id" => p_tenant_id,
      "group_id" => p_group_id,
      "meta" => %{
        "owner_user_id" => p_user["id"],
        "workspace_id" => p_ws_id,
        "surface" => "comma"
      }
    }

    # Real BFT Station record (ALWAYS carries workspace_id + surface="bft").
    bft_tenant_id = SalixStore.Ids.new_tenant_id()
    bft_group_id = SalixStore.Ids.new_group_id(bft_tenant_id)
    bft_ws_id = "ws_bft_r13_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} =
      Salix.Control.Tenants.create_preallocated(
        %{"name" => "R13 BFT Standalone Tenant", "product" => "comma"},
        bft_tenant_id
      )

    {:ok, _} =
      Salix.Control.Groups.create_preallocated(
        %{"name" => "R13 BFT Standalone Group"},
        bft_tenant_id,
        bft_group_id
      )

    bft_st_id =
      :crypto.hash(:sha256, "r13_bft_#{bft_ws_id}") |> Base.encode16(case: :lower)

    {:ok, bft_st_row, _} =
      SalixStore.Stations.admit(bft_tenant_id, bft_group_id, bft_st_id, %{name: "BFT Host"})

    bft_station_rec = %{
      "tenant_id" => bft_tenant_id,
      "group_id" => bft_group_id,
      "meta" => %{
        "workspace_id" => bft_ws_id,
        "surface" => "bft",
        "enrolled_station_id" => bft_st_row.id,
        "enrolled_station_at" => DateTime.to_unix(bft_st_row.enrolled_at, :microsecond)
      }
    }

    prev_repo_proc = SystemsRuntime.get_env(:comma_core, :team_workspaces_repo_process)
    prev_start_repo = SystemsRuntime.get_env(:comma_core, :start_repo)
    prev_subsystems = SystemsRuntime.get_env(:comma, :enabled_subsystems)

    on_exit(fn ->
      if is_nil(prev_repo_proc),
        do: SystemsRuntime.delete_env(:comma_core, :team_workspaces_repo_process),
        else: SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, prev_repo_proc)

      if is_nil(prev_start_repo),
        do: SystemsRuntime.delete_env(:comma_core, :start_repo),
        else: SystemsRuntime.put_env(:comma_core, :start_repo, prev_start_repo)

      if is_nil(prev_subsystems),
        do: SystemsRuntime.delete_env(:comma, :enabled_subsystems),
        else: SystemsRuntime.put_env(:comma, :enabled_subsystems, prev_subsystems)
    end)

    # P2-4: Online hot read paths (`connector_credential_authorized?/3` and
    # `team_workspace_group_status/2`) MUST be strictly read-only (ZERO writes to
    # `tenant_configs`!). Verify via telemetry counter on SalixStore.Repo.
    write_counter = :atomics.new(1, signed: false)
    handler_id = "r14-readonly-check-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:salix_store, :repo, :query],
      fn _event, _meas, %{query: q}, counter ->
        if is_binary(q) and String.contains?(q, "tenant_configs") and
             (String.starts_with?(q, "INSERT") or String.starts_with?(q, "UPDATE")) do
          :atomics.add(counter, 1, 1)
        end
      end,
      write_counter
    )

    try do
      assert Comma.TeamWorkspaces.team_workspace_group_status(team_tenant_id, team_group_id) ==
               :yes

      assert Comma.TeamWorkspaces.connector_credential_authorized?(
               team_tenant_id,
               team_group_id,
               legacy_team_rec["meta"]
             ) == true

      assert Comma.TeamWorkspaces.connector_credential_authorized?(
               team_tenant_id,
               team_group_id,
               legacy_team_rec["meta"]
             ) == true

      assert :atomics.get(write_counter, 1) == 0
    after
      :telemetry.detach(handler_id)
    end

    # Mode A0 (P1-2 pre-upgrade): Simulate a pre-upgrade Team group whose marker was NOT yet
    # written in SalixStore.TenantConfigs (deleted here to emulate pre-upgrade DB), plus an
    # un-backfilled Personal Comma group. On standalone Salix WITHOUT a :comma_product peer,
    # BOTH MUST fail closed (`:unavailable`) rather than being mistakenly exempted as `:no`!
    :ok =
      SalixStore.TenantConfigs.delete(team_tenant_id, "team_workspace_group:" <> team_group_id)

    SystemsRuntime.put_env(:comma, :enabled_subsystems, [:salix])
    SystemsRuntime.put_env(:comma_core, :start_repo, true)
    SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, :r13_absent_repo)

    assert Comma.TeamWorkspaces.repo_expected?() == false

    assert Comma.TeamWorkspaces.team_workspace_group_status(team_tenant_id, team_group_id) ==
             :unavailable

    assert SalixEnv.ConnectorTokens.live_authority_gated?(legacy_team_rec) == true
    assert SalixEnv.ConnectorTokens.credential_live_authorized?(legacy_team_rec) == false

    assert Comma.TeamWorkspaces.team_workspace_group_status(p_tenant_id, p_group_id) ==
             :unavailable

    # Now run verifiable backfill (`backfill_group_ownership_markers/0`) + record BFT group
    # as confirmed "non_team", then re-enter standalone Salix mode!
    SystemsRuntime.delete_env(:comma_core, :team_workspaces_repo_process)

    assert {:ok, %{team: backfilled_team, non_team: backfilled_non_team}} =
             Comma.TeamWorkspaces.backfill_group_ownership_markers()

    assert backfilled_team >= 1
    assert backfilled_non_team >= 1

    assert :ok =
             Comma.TeamWorkspaces.record_group_ownership_marker(
               bft_tenant_id,
               bft_group_id,
               "non_team",
               bft_ws_id
             )

    # Mode A: Standalone Salix release (`COMMA_SUBSYSTEMS=salix`) after verifiable backfill.
    SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, :r13_absent_repo)
    assert Comma.TeamWorkspaces.repo_expected?() == false

    # P1-2: Legacy unversioned Team Connector (lacking BOTH workspace_id & workspace_binding_version)
    # MUST fail closed on standalone Salix via durable SalixStore Team group marker and MUST NEVER
    # be permanently exempted (`live_authority_gated? == true`).
    assert Comma.TeamWorkspaces.team_workspace_group_status(team_tenant_id, team_group_id) ==
             :unavailable

    assert SalixEnv.ConnectorTokens.live_authority_gated?(legacy_team_rec) == true
    assert SalixEnv.ConnectorTokens.credential_live_authorized?(legacy_team_rec) == false

    assert {:error, :unavailable} =
             Comma.TeamWorkspaces.prepare_connector_mint_meta(
               team_tenant_id,
               team_group_id,
               %{"owner_user_id" => member["id"]}
             )

    # Versioned Team credential also fails closed even on any unmarked group.
    assert Comma.TeamWorkspaces.connector_credential_authorized?(
             p_tenant_id,
             p_group_id,
             %{"workspace_binding_version" => 1}
           ) == false

    assert {:error, :unavailable} =
             Comma.TeamWorkspaces.prepare_connector_mint_meta(
               p_tenant_id,
               p_group_id,
               %{"workspace_binding_version" => 1}
             )

    # P1-3: Real Personal ("comma") and BFT ("bft") Station records WITH `workspace_id`
    # MUST continue to authorize and mint cleanly on standalone Salix!
    assert Comma.TeamWorkspaces.team_workspace_group_status(p_tenant_id, p_group_id) == :no
    assert SalixEnv.ConnectorTokens.live_authority_gated?(personal_desktop_rec) == false
    assert SalixEnv.ConnectorTokens.credential_live_authorized?(personal_desktop_rec) == true
    # Enrolled stations stay roster-gated (via SalixStore.Stations) AND authorize cleanly.
    assert SalixEnv.ConnectorTokens.live_authority_gated?(personal_station_rec) == true
    assert SalixEnv.ConnectorTokens.credential_live_authorized?(personal_station_rec) == true

    assert {:ok, p_meta} =
             Comma.TeamWorkspaces.prepare_connector_mint_meta(
               p_tenant_id,
               p_group_id,
               personal_station_rec["meta"]
             )

    assert p_meta["workspace_id"] == p_ws_id

    assert Comma.TeamWorkspaces.team_workspace_group_status(bft_tenant_id, bft_group_id) == :no
    assert SalixEnv.ConnectorTokens.live_authority_gated?(bft_station_rec) == true
    assert SalixEnv.ConnectorTokens.credential_live_authorized?(bft_station_rec) == true

    assert {:ok, bft_meta} =
             Comma.TeamWorkspaces.prepare_connector_mint_meta(
               bft_tenant_id,
               bft_group_id,
               bft_station_rec["meta"]
             )

    assert bft_meta["workspace_id"] == bft_ws_id

    # Mode B: Full Comma node (`:comma_product` enabled + `start_repo: true`) with
    # `Comma.Repo` transiently absent -> ALL groups (Team, Personal, BFT) fail closed!
    SystemsRuntime.put_env(:comma, :enabled_subsystems, Comma.known_subsystems())

    assert Comma.TeamWorkspaces.repo_expected?() == true

    for {t_id, g_id, rec} <- [
          {team_tenant_id, team_group_id, legacy_team_rec},
          {p_tenant_id, p_group_id, personal_station_rec},
          {bft_tenant_id, bft_group_id, bft_station_rec}
        ] do
      assert Comma.TeamWorkspaces.team_workspace_group_status(t_id, g_id) == :unavailable
      assert SalixEnv.ConnectorTokens.live_authority_gated?(rec) == true
      assert SalixEnv.ConnectorTokens.credential_live_authorized?(rec) == false

      assert {:error, :unavailable} =
               Comma.TeamWorkspaces.prepare_connector_mint_meta(t_id, g_id, rec["meta"])
    end
  end

  test "Round 15: P1-1 production cft tenant product fails closed on standalone Salix & P2-1 Comma.Release group_ownership_markers stage backfills all groups" do
    orig_subsystems = SystemsRuntime.get_env(:comma, :enabled_subsystems, nil)
    orig_start_repo = SystemsRuntime.get_env(:comma_core, :start_repo, nil)
    orig_repo_proc = SystemsRuntime.get_env(:comma_core, :team_workspaces_repo_process, nil)

    on_exit(fn ->
      if is_nil(orig_subsystems),
        do: SystemsRuntime.delete_env(:comma, :enabled_subsystems),
        else: SystemsRuntime.put_env(:comma, :enabled_subsystems, orig_subsystems)

      if is_nil(orig_start_repo),
        do: SystemsRuntime.delete_env(:comma_core, :start_repo),
        else: SystemsRuntime.put_env(:comma_core, :start_repo, orig_start_repo)

      if is_nil(orig_repo_proc),
        do: SystemsRuntime.delete_env(:comma_core, :team_workspaces_repo_process),
        else: SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, orig_repo_proc)
    end)

    # 1. P1-1: Real production-style CFT org tenant (`product: "cft"`) with unmarked
    #    pre-upgrade deactivated Team workspace -> standalone Salix MUST fail closed!
    cft_tenant_id = SalixStore.Ids.new_tenant_id()
    cft_group_id = SalixStore.Ids.new_group_id(cft_tenant_id)

    {:ok, _} =
      Salix.Control.Tenants.create_preallocated(
        %{"name" => "R15 CFT Org Tenant", "product" => "cft"},
        cft_tenant_id
      )

    {:ok, _} =
      Salix.Control.Groups.create_preallocated(
        %{"name" => "R15 CFT Team Group"},
        cft_tenant_id,
        cft_group_id
      )

    assert {:ok, %{"product" => "cft"}} = SalixStore.TenantDirectory.get(cft_tenant_id)

    _ = SalixStore.TenantConfigs.delete(cft_tenant_id, "team_workspace_group:" <> cft_group_id)

    cft_legacy_rec = %{
      "tenant_id" => cft_tenant_id,
      "group_id" => cft_group_id,
      "meta" => %{"kind" => "device_connector", "station_id" => "st-cft-legacy"}
    }

    SystemsRuntime.put_env(:comma, :enabled_subsystems, [:salix])
    SystemsRuntime.put_env(:comma_core, :start_repo, false)
    SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, :r15_absent_comma_repo)

    assert Comma.TeamWorkspaces.team_workspace_group_status(cft_tenant_id, cft_group_id) ==
             :unavailable

    assert SalixEnv.ConnectorTokens.live_authority_gated?(cft_legacy_rec) == true
    assert SalixEnv.ConnectorTokens.credential_live_authorized?(cft_legacy_rec) == false

    # 2. P2-1: Restore real Comma.Repo & verify Comma.Release `"group_ownership_markers"`
    #    upgrade stage backfills pre-upgrade Personal workspaces so standalone Salix allows them!
    SystemsRuntime.put_env(:comma, :enabled_subsystems, Comma.known_subsystems())

    if is_nil(orig_start_repo),
      do: SystemsRuntime.delete_env(:comma_core, :start_repo),
      else: SystemsRuntime.put_env(:comma_core, :start_repo, orig_start_repo)

    if is_nil(orig_repo_proc),
      do: SystemsRuntime.delete_env(:comma_core, :team_workspaces_repo_process),
      else: SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, orig_repo_proc)

    p_suffix = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    {p_user, _p_tok} = create_user_and_token!("r15_personal_standalone")
    p_tenant_id = SalixStore.Ids.new_tenant_id()
    p_group_id = SalixStore.Ids.new_group_id(p_tenant_id)
    p_ws_id = "wsp_r15_" <> p_suffix

    {:ok, _} =
      Salix.Control.Tenants.create_preallocated(
        %{"name" => "R15 Personal Tenant", "product" => "comma"},
        p_tenant_id
      )

    {:ok, _} =
      Salix.Control.Groups.create_preallocated(
        %{"name" => "R15 Personal Group"},
        p_tenant_id,
        p_group_id
      )

    Repo.insert!(%Workspace{
      id: p_ws_id,
      name: "R15 Personal WS",
      owner_user_id: p_user["id"],
      billing_owner_id: p_user["id"],
      kind: "standard",
      status: "active",
      salix_tenant_id: p_tenant_id,
      salix_group_id: p_group_id,
      group_generation: "gen_1",
      salix_router_agent_id: "agt_r15_personal"
    })

    _ = SalixStore.TenantConfigs.delete(p_tenant_id, "team_workspace_group:" <> p_group_id)

    SalixStore.Repo.query!(
      "DELETE FROM salix_cutover_markers WHERE name IN ($1, $2)",
      ["group_ownership_markers_comma_v1", "group_ownership_markers_bft_v1"]
    )

    cursor = Base.encode64(Jason.encode!(%{"stage" => "group_ownership_markers"}))

    {total_processed, final_stage} =
      Enum.reduce_while(1..20, {0, cursor}, fn _, {acc, cur} ->
        io =
          ExUnit.CaptureIO.capture_io(fn ->
            assert :ok = Comma.Release.transfer_agent_configuration_page(cur)
          end)

        assert ["COMMA_AGENT_TRANSFER_RESULT:" <> json] =
                 io
                 |> String.split("\n", trim: true)
                 |> Enum.filter(&String.starts_with?(&1, "COMMA_AGENT_TRANSFER_RESULT:"))

        result = Jason.decode!(json)
        next = result["next_cursor"] |> Base.decode64!() |> Jason.decode!()

        if next["stage"] == "group_ownership_markers" do
          {:cont, {acc + result["processed"], result["next_cursor"]}}
        else
          {:halt, {acc + result["processed"], next["stage"]}}
        end
      end)

    assert total_processed >= 1
    assert final_stage == "workspace_provisioning"

    SystemsRuntime.put_env(:comma, :enabled_subsystems, [:salix])
    SystemsRuntime.put_env(:comma_core, :start_repo, false)
    SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, :r15_absent_comma_repo)

    assert Comma.TeamWorkspaces.team_workspace_group_status(p_tenant_id, p_group_id) == :no
  end

  test "Round 16: P1-4 split-deployment release backfill (Salix-only fails closed until both owners complete + remote BFT peer dispatch) & P2-1 keyset pagination resumes after mid-pass timeout" do
    orig_subsystems = SystemsRuntime.get_env(:comma, :enabled_subsystems, nil)
    orig_repo_proc = SystemsRuntime.get_env(:comma_core, :team_workspaces_repo_process, nil)
    orig_bft_repo = SystemsRuntime.get_env(:comma_core, :cmft_control_bft_repo, nil)
    orig_page_size = SystemsRuntime.get_env(:comma, :group_ownership_markers_page_size, nil)
    orig_bft_peer_fn = SystemsRuntime.get_env(:comma, :group_ownership_markers_bft_peer_fn, nil)

    on_exit(fn ->
      if is_nil(orig_subsystems),
        do: SystemsRuntime.delete_env(:comma, :enabled_subsystems),
        else: SystemsRuntime.put_env(:comma, :enabled_subsystems, orig_subsystems)

      if is_nil(orig_repo_proc),
        do: SystemsRuntime.delete_env(:comma_core, :team_workspaces_repo_process),
        else: SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, orig_repo_proc)

      if is_nil(orig_bft_repo),
        do: SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo),
        else: SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, orig_bft_repo)

      if is_nil(orig_page_size),
        do: SystemsRuntime.delete_env(:comma, :group_ownership_markers_page_size),
        else: SystemsRuntime.put_env(:comma, :group_ownership_markers_page_size, orig_page_size)

      if is_nil(orig_bft_peer_fn),
        do: SystemsRuntime.delete_env(:comma, :group_ownership_markers_bft_peer_fn),
        else:
          SystemsRuntime.put_env(:comma, :group_ownership_markers_bft_peer_fn, orig_bft_peer_fn)
    end)

    # Seed 2 Comma workspaces and 2 BFT projects so page_size=1 forces multi-page pagination
    {u, _tok} = create_user_and_token!("r16_split_owner")
    now = SystemsClock.timestamp(:utc_datetime_usec)

    ws_pairs =
      for i <- 1..2 do
        tid = SalixStore.Ids.new_tenant_id()
        gid = SalixStore.Ids.new_group_id(tid)
        ws_id = "ws_r16_p21_#{i}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

        {:ok, _} =
          Salix.Control.Tenants.create_preallocated(
            %{"name" => "R16 P21 Tenant #{i}", "product" => "comma"},
            tid
          )

        {:ok, _} =
          Salix.Control.Groups.create_preallocated(
            %{"name" => "R16 P21 Group #{i}"},
            tid,
            gid
          )

        Repo.insert!(%Workspace{
          id: ws_id,
          name: "R16 P21 WS #{i}",
          owner_user_id: u["id"],
          billing_owner_id: u["id"],
          kind: "standard",
          status: "active",
          salix_tenant_id: tid,
          salix_group_id: gid,
          group_generation: "gen_1",
          salix_router_agent_id: "agt_r16_#{i}"
        })

        _ = SalixStore.TenantConfigs.delete(tid, "team_workspace_group:" <> gid)
        {tid, gid}
      end

    bft_tid = SalixStore.Ids.new_tenant_id()

    {:ok, _} =
      Salix.Control.Tenants.create_preallocated(
        %{"name" => "R16 BFT Split Tenant", "product" => "cft"},
        bft_tid
      )

    bft_org_id =
      :crypto.hash(:sha256, "r16-split-org-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    # BridgeForTeams.Repo commits for real here; a leftover active Project joins
    # every later suite's device projection scan in this database.
    on_exit(fn ->
      BridgeForTeams.Repo.delete_all(
        from(o in BridgeForTeams.Schema.Organization, where: o.id == ^bft_org_id)
      )
    end)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Organization{
      id: bft_org_id,
      name: "R16 Split Org",
      slug: "r16-split-org-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      billing_account_id: "ba_r16s_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      salix_tenant_id: bft_tid,
      status: "active"
    })

    bft_groups =
      for i <- 1..2 do
        gid = SalixStore.Ids.new_group_id(bft_tid)

        {:ok, _} =
          Salix.Control.Groups.create_preallocated(
            %{"name" => "R16 BFT Group #{i}"},
            bft_tid,
            gid
          )

        pid =
          :crypto.hash(
            :sha256,
            "r16-split-proj-#{i}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
          )
          |> binary_part(0, 16)
          |> Ecto.UUID.load!()

        BridgeForTeams.Repo.insert_all("projects", [
          %{
            id: Ecto.UUID.dump!(pid),
            org_id: Ecto.UUID.dump!(bft_org_id),
            name: "R16 Split Proj #{i}",
            slug: "r16-split-proj-#{i}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
            salix_group_id: gid,
            status: "active",
            created_at: now,
            updated_at: now
          }
        ])

        _ = SalixStore.TenantConfigs.delete(bft_tid, "team_workspace_group:" <> gid)
        gid
      end

    SalixStore.Repo.query!(
      "DELETE FROM salix_cutover_markers WHERE name IN ($1, $2)",
      ["group_ownership_markers_comma_v1", "group_ownership_markers_bft_v1"]
    )

    SystemsRuntime.put_env(:comma, :group_ownership_markers_page_size, 1)
    stage_cursor = Base.encode64(Jason.encode!(%{"stage" => "group_ownership_markers"}))

    # ── P1-4 Part A: Salix-only node (neither Comma.Repo nor BFT Repo local/reachable)
    #    MUST fail closed (NEVER advance with 0 processed)! ──
    SystemsRuntime.put_env(:comma, :enabled_subsystems, [:salix])
    SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, :r16_absent_comma_repo)
    SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, :r16_absent_bft_repo)

    assert_raise RuntimeError, ~r/comma_product_backfill_pending/, fn ->
      Comma.Release.transfer_agent_configuration_page(stage_cursor)
    end

    # ── P2-1 Part A: Run 1 page on Comma owner pod (page_size=1), simulate timeout,
    #    verify durable position saved in salix_cutover_markers, and resume from
    #    fresh empty stage cursor until Comma marker completes! ──
    SystemsRuntime.delete_env(:comma_core, :team_workspaces_repo_process)

    assert {:ok, %{processed: 1, done: false}} =
             Comma.Release.backfill_group_ownership_markers_local_page(:comma_product)

    mid_ev = SalixStore.CutoverMarkers.get("group_ownership_markers_comma_v1")
    assert mid_ev["phase"] == "running"
    assert is_binary(mid_ev["position"])
    first_pos = mid_ev["position"]

    # Restart with a fresh stage cursor (simulating Go runner restart after 5-min timeout!)
    io_resume =
      ExUnit.CaptureIO.capture_io(fn ->
        assert :ok = Comma.Release.transfer_agent_configuration_page(stage_cursor)
      end)

    assert ["COMMA_AGENT_TRANSFER_RESULT:" <> json_resume] =
             io_resume
             |> String.split("\n", trim: true)
             |> Enum.filter(&String.starts_with?(&1, "COMMA_AGENT_TRANSFER_RESULT:"))

    res_resume = Jason.decode!(json_resume)
    assert res_resume["processed"] == 1
    second_ev = SalixStore.CutoverMarkers.get("group_ownership_markers_comma_v1")
    assert second_ev["position"] != first_pos

    # Drain remaining Comma workspace pages locally while BFT is still absent
    Enum.reduce_while(1..20, :ok, fn _, :ok ->
      case Comma.Release.backfill_group_ownership_markers_local_page(:comma_product) do
        {:ok, %{done: true}} -> {:halt, :ok}
        {:ok, %{done: false}} -> {:cont, :ok}
      end
    end)

    assert SalixStore.CutoverMarkers.completed_cleanly?("group_ownership_markers_comma_v1")

    # ── P1-4 Part B: Comma marker done, BFT Repo still absent -> MUST fail closed
    #    with :bft_backfill_pending instead of silently advancing! ──
    assert_raise RuntimeError, ~r/bft_backfill_pending/, fn ->
      Comma.Release.transfer_agent_configuration_page(stage_cursor)
    end

    # ── P1-4 Part C: Split cluster dispatch (Comma node has NO local BFT Repo,
    #    but healthy BFT peer is reachable via :erpc!) completes BFT pages! ──
    SystemsRuntime.put_env(:comma, :group_ownership_markers_bft_peer_fn, fn -> Node.self() end)

    final_stage =
      Enum.reduce_while(1..30, stage_cursor, fn _, cur ->
        io =
          ExUnit.CaptureIO.capture_io(fn ->
            assert :ok = Comma.Release.transfer_agent_configuration_page(cur)
          end)

        assert ["COMMA_AGENT_TRANSFER_RESULT:" <> json] =
                 io
                 |> String.split("\n", trim: true)
                 |> Enum.filter(&String.starts_with?(&1, "COMMA_AGENT_TRANSFER_RESULT:"))

        next = Jason.decode!(json)["next_cursor"] |> Base.decode64!() |> Jason.decode!()

        if next["stage"] == "group_ownership_markers",
          do: {:cont, Jason.decode!(json)["next_cursor"]},
          else: {:halt, next["stage"]}
      end)

    assert final_stage == "workspace_provisioning"
    assert SalixStore.CutoverMarkers.completed_cleanly?("group_ownership_markers_bft_v1")

    # ── P1-4 Part D: Disconnected Salix-only node sees BOTH durable completion markers
    #    and advances cleanly even with both Repos absent and no peers! ──
    SystemsRuntime.delete_env(:comma, :group_ownership_markers_bft_peer_fn)
    SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, :r16_absent_comma_repo)
    SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, :r16_absent_bft_repo)

    io_done =
      ExUnit.CaptureIO.capture_io(fn ->
        assert :ok = Comma.Release.transfer_agent_configuration_page(stage_cursor)
      end)

    assert ["COMMA_AGENT_TRANSFER_RESULT:" <> json_done] =
             io_done
             |> String.split("\n", trim: true)
             |> Enum.filter(&String.starts_with?(&1, "COMMA_AGENT_TRANSFER_RESULT:"))

    assert Jason.decode!(json_done)["next_cursor"] |> Base.decode64!() |> Jason.decode!() == %{
             "stage" => "workspace_provisioning"
           }

    # Verify all seeded Comma workspaces and BFT projects now have durable markers!
    for {tid, gid} <- ws_pairs do
      assert {:ok, %{"value" => %{"kind" => "non_team"}}} =
               SalixStore.TenantConfigs.get(tid, "team_workspace_group:" <> gid)
    end

    for gid <- bft_groups do
      assert {:ok, %{"value" => %{"kind" => "non_team"}}} =
               SalixStore.TenantConfigs.get(bft_tid, "team_workspace_group:" <> gid)
    end
  end

  test "Round 17: P2-2 release summary & durable cutover marker surface pending_claim count/IDs & P1-5 local owner pod RPC reports owner flag accurately" do
    orig_repo_proc = SystemsRuntime.get_env(:comma_core, :team_workspaces_repo_process, nil)
    orig_bft_repo = SystemsRuntime.get_env(:comma_core, :cmft_control_bft_repo, nil)

    on_exit(fn ->
      if is_nil(orig_repo_proc),
        do: SystemsRuntime.delete_env(:comma_core, :team_workspaces_repo_process),
        else: SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, orig_repo_proc)

      if is_nil(orig_bft_repo),
        do: SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo),
        else: SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, orig_bft_repo)
    end)

    now = SystemsClock.timestamp(:utc_datetime_usec)
    bft_tid = SalixStore.Ids.new_tenant_id()
    bft_gid = SalixStore.Ids.new_group_id(bft_tid)

    {:ok, _} =
      Salix.Control.Tenants.create_preallocated(
        %{"name" => "R17 P2-2 Tenant", "product" => "cft"},
        bft_tid
      )

    {:ok, _} =
      Salix.Control.Groups.create_preallocated(
        %{"name" => "R17 P2-2 Group"},
        bft_tid,
        bft_gid
      )

    org_id =
      :crypto.hash(:sha256, "r17-p22-org-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    proj_id =
      :crypto.hash(:sha256, "r17-p22-proj-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    # BridgeForTeams.Repo commits for real here; a leftover active Project joins
    # every later suite's device projection scan in this database.
    on_exit(fn ->
      BridgeForTeams.Repo.delete_all(
        from(o in BridgeForTeams.Schema.Organization, where: o.id == ^org_id)
      )
    end)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Organization{
      id: org_id,
      name: "R17 P2-2 Org",
      slug: "r17-p22-org-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      billing_account_id: "ba_r17_p22_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      salix_tenant_id: bft_tid,
      status: "active"
    })

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(proj_id),
        org_id: Ecto.UUID.dump!(org_id),
        name: "R17 P2-2 Proj",
        slug: "r17-p22-proj-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        salix_group_id: bft_gid,
        status: "active",
        created_at: now,
        updated_at: now
      }
    ])

    st_id =
      :crypto.hash(:sha256, "r17-p22-station-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> Base.encode16(case: :lower)

    {:ok, _row, _} = SalixStore.Stations.admit(bft_tid, bft_gid, st_id, %{name: "R17 Legacy St"})

    sb_id =
      :crypto.hash(:sha256, "r17-p22-sb-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: bft_tid,
      salix_group_id: bft_gid,
      sandbox_name: "r17-p22-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "running",
      desired_state: "running",
      station_id: st_id,
      bound_station_enrolled_at_us: nil,
      created_at: now,
      updated_at: now
    })

    SalixStore.Repo.query!(
      "DELETE FROM salix_cutover_markers WHERE name IN ($1, $2)",
      ["group_ownership_markers_comma_v1", "group_ownership_markers_bft_v1"]
    )

    # Non-owner pod reports owner: false cleanly for Go release runner discovery
    SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, :r17_absent_bft_repo)

    non_owner_io =
      ExUnit.CaptureIO.capture_io(fn ->
        assert :ok =
                 Comma.Release.backfill_group_ownership_markers_local_page_rpc(:bridge_for_teams)
      end)

    assert ["COMMA_GROUP_MARKERS_LOCAL_RESULT:" <> non_owner_json] =
             non_owner_io
             |> String.split("\n", trim: true)
             |> Enum.filter(&String.starts_with?(&1, "COMMA_GROUP_MARKERS_LOCAL_RESULT:"))

    assert %{"owner" => false, "done" => false} = Jason.decode!(non_owner_json)

    # Restore real BFT repo and run transfer_agent_configuration_page through group_ownership_markers
    if is_nil(orig_bft_repo),
      do: SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo),
      else: SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, orig_bft_repo)

    stage_cursor = Base.encode64(Jason.encode!(%{"stage" => "group_ownership_markers"}))

    {seen_pending_claim, final_stage} =
      Enum.reduce_while(1..20, {0, stage_cursor}, fn _, {acc_pc, cur} ->
        io =
          ExUnit.CaptureIO.capture_io(fn ->
            assert :ok = Comma.Release.transfer_agent_configuration_page(cur)
          end)

        assert ["COMMA_AGENT_TRANSFER_RESULT:" <> json] =
                 io
                 |> String.split("\n", trim: true)
                 |> Enum.filter(&String.starts_with?(&1, "COMMA_AGENT_TRANSFER_RESULT:"))

        res = Jason.decode!(json)
        pc = Map.get(res, "pending_claim", 0)
        next = res["next_cursor"] |> Base.decode64!() |> Jason.decode!()

        if next["stage"] == "group_ownership_markers",
          do: {:cont, {max(acc_pc, pc), res["next_cursor"]}},
          else: {:halt, {max(acc_pc, pc), next["stage"]}}
      end)

    assert final_stage == "workspace_provisioning"
    assert seen_pending_claim >= 1

    bft_ev = SalixStore.CutoverMarkers.get("group_ownership_markers_bft_v1")
    assert bft_ev["phase"] == "complete"
    assert bft_ev["pending_claim"] >= 1
    assert sb_id in bft_ev["pending_claim_ids"]

    pending_rows = BridgeForTeams.Cmft.list_pending_legacy_station_bindings()
    assert Enum.any?(pending_rows, &(&1.sandbox_id == sb_id and &1.station_id == st_id))
  end

  test "Round 18: P1-3 CFT-only tenant_directory with existing Team Workspace fails closed until separate Comma owner pod backfills" do
    orig_repo_proc = SystemsRuntime.get_env(:comma_core, :team_workspaces_repo_process, nil)
    orig_peer_fn = SystemsRuntime.get_env(:comma, :group_ownership_markers_comma_peer_fn, nil)
    orig_subsystems = SystemsRuntime.get_env(:comma, :enabled_subsystems, nil)

    on_exit(fn ->
      if is_nil(orig_repo_proc),
        do: SystemsRuntime.delete_env(:comma_core, :team_workspaces_repo_process),
        else: SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, orig_repo_proc)

      if is_nil(orig_peer_fn),
        do: SystemsRuntime.delete_env(:comma, :group_ownership_markers_comma_peer_fn),
        else: SystemsRuntime.put_env(:comma, :group_ownership_markers_comma_peer_fn, orig_peer_fn)

      if is_nil(orig_subsystems),
        do: SystemsRuntime.delete_env(:comma, :enabled_subsystems),
        else: SystemsRuntime.put_env(:comma, :enabled_subsystems, orig_subsystems)
    end)

    {u, _tok} = create_user_and_token!("r18_p13_owner")
    cft_tid = SalixStore.Ids.new_tenant_id()

    {:ok, _} =
      Salix.Control.Tenants.create_preallocated(
        %{"name" => "R18 CFT-Only Org Tenant", "product" => "cft"},
        cft_tid
      )

    # Provision a real Team Workspace in Comma.Repo under this CFT org tenant:
    org_id = "org_r18_p13_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    bft_uid = "bft_r18_p13_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    team_ws = provision_active_team!(u, org_id, "R18 CFT-Only Team WS", bft_uid, cft_tid)
    team_gid = Repo.get!(Workspace, team_ws["id"]).salix_group_id

    # Leave ONLY this product='cft' org tenant in tenant_directory (zero 'comma' or NULL rows!):
    SalixStore.Repo.query!("DELETE FROM tenant_directory WHERE tenant_id <> $1", [cft_tid])

    SalixStore.Repo.query!("UPDATE tenant_directory SET product = 'cft' WHERE tenant_id = $1", [
      cft_tid
    ])

    assert %{rows: [["cft"]]} =
             SalixStore.Repo.query!("SELECT DISTINCT product FROM tenant_directory", [])

    SalixStore.Repo.query!(
      "DELETE FROM salix_cutover_markers WHERE name IN ($1, $2)",
      ["group_ownership_markers_comma_v1", "group_ownership_markers_bft_v1"]
    )

    _ = SalixStore.TenantConfigs.delete(cft_tid, "team_workspace_group:" <> team_gid)

    orig_deployed = SystemsRuntime.get_env(:comma, :deployed_subsystems, nil)

    on_exit(fn ->
      if is_nil(orig_deployed),
        do: SystemsRuntime.delete_env(:comma, :deployed_subsystems),
        else: SystemsRuntime.put_env(:comma, :deployed_subsystems, orig_deployed)
    end)

    # Simulate a disconnected split coordinator pod (`COMMA_SUBSYSTEMS=salix,bridge_for_teams`
    # with deployment manifest `COMMA_DEPLOYED_SUBSYSTEMS=comma_product,bridge_for_teams,salix`):
    SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, :r18_absent_comma_repo)
    SystemsRuntime.put_env(:comma, :group_ownership_markers_comma_peer_fn, fn -> nil end)
    SystemsRuntime.put_env(:comma, :enabled_subsystems, [:salix, :bridge_for_teams])

    SystemsRuntime.put_env(:comma, :deployed_subsystems, [
      :comma_product,
      :bridge_for_teams,
      :salix
    ])

    stage_cursor = Base.encode64(Jason.encode!(%{"stage" => "group_ownership_markers"}))

    # MUST fail closed with :comma_product_backfill_pending (NEVER mark complete with 0 rows!):
    assert_raise RuntimeError, ~r/comma_product_backfill_pending/, fn ->
      Comma.Release.transfer_agent_configuration_page(stage_cursor)
    end

    refute SalixStore.CutoverMarkers.completed_cleanly?("group_ownership_markers_comma_v1")

    # Separate Comma owner pod runs backfill_group_ownership_markers_local_page_rpc(:comma_product):
    if is_nil(orig_repo_proc),
      do: SystemsRuntime.delete_env(:comma_core, :team_workspaces_repo_process),
      else: SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, orig_repo_proc)

    owner_io =
      ExUnit.CaptureIO.capture_io(fn ->
        assert :ok = Comma.Release.backfill_group_ownership_markers_local_page_rpc(:comma_product)
      end)

    assert ["COMMA_GROUP_MARKERS_LOCAL_RESULT:" <> owner_json] =
             owner_io
             |> String.split("\n", trim: true)
             |> Enum.filter(&String.starts_with?(&1, "COMMA_GROUP_MARKERS_LOCAL_RESULT:"))

    assert %{"owner" => true, "done" => true} = Jason.decode!(owner_json)

    # Team Workspace group ownership marker is now durably written as "team"!
    assert {:ok, %{"value" => %{"kind" => "team"}}} =
             SalixStore.TenantConfigs.get(cft_tid, "team_workspace_group:" <> team_gid)

    # Coordinator (still without Comma.Repo) now sees comma marker complete and advances!
    SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, :r18_absent_comma_repo)

    io_done =
      ExUnit.CaptureIO.capture_io(fn ->
        assert :ok = Comma.Release.transfer_agent_configuration_page(stage_cursor)
      end)

    assert ["COMMA_AGENT_TRANSFER_RESULT:" <> _] =
             io_done
             |> String.split("\n", trim: true)
             |> Enum.filter(&String.starts_with?(&1, "COMMA_AGENT_TRANSFER_RESULT:"))
  end

  test "Round 19: P1-6 pure bridge_for_teams,salix deployment (no comma_product deployed) completes release handoff cleanly even with CFT tenants" do
    orig_repo_proc = SystemsRuntime.get_env(:comma_core, :team_workspaces_repo_process, nil)
    orig_peer_fn = SystemsRuntime.get_env(:comma, :group_ownership_markers_comma_peer_fn, nil)
    orig_subsystems = SystemsRuntime.get_env(:comma, :enabled_subsystems, nil)
    orig_deployed = SystemsRuntime.get_env(:comma, :deployed_subsystems, nil)

    on_exit(fn ->
      if is_nil(orig_repo_proc),
        do: SystemsRuntime.delete_env(:comma_core, :team_workspaces_repo_process),
        else: SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, orig_repo_proc)

      if is_nil(orig_peer_fn),
        do: SystemsRuntime.delete_env(:comma, :group_ownership_markers_comma_peer_fn),
        else: SystemsRuntime.put_env(:comma, :group_ownership_markers_comma_peer_fn, orig_peer_fn)

      if is_nil(orig_subsystems),
        do: SystemsRuntime.delete_env(:comma, :enabled_subsystems),
        else: SystemsRuntime.put_env(:comma, :enabled_subsystems, orig_subsystems)

      if is_nil(orig_deployed),
        do: SystemsRuntime.delete_env(:comma, :deployed_subsystems),
        else: SystemsRuntime.put_env(:comma, :deployed_subsystems, orig_deployed)
    end)

    cft_tid = SalixStore.Ids.new_tenant_id()

    {:ok, _} =
      Salix.Control.Tenants.create_preallocated(
        %{"name" => "R19 Pure BFT Tenant", "product" => "cft"},
        cft_tid
      )

    SalixStore.Repo.query!(
      "DELETE FROM salix_cutover_markers WHERE name IN ($1, $2)",
      ["group_ownership_markers_comma_v1", "group_ownership_markers_bft_v1"]
    )

    # Pure BFT+Salix deployment (NO comma_product deployed in cluster):
    SystemsRuntime.put_env(:comma_core, :team_workspaces_repo_process, :r19_absent_comma_repo)
    SystemsRuntime.put_env(:comma, :group_ownership_markers_comma_peer_fn, fn -> nil end)
    SystemsRuntime.put_env(:comma, :enabled_subsystems, [:bridge_for_teams, :salix])
    SystemsRuntime.delete_env(:comma, :deployed_subsystems)

    stage_cursor = Base.encode64(Jason.encode!(%{"stage" => "group_ownership_markers"}))

    final_stage =
      Enum.reduce_while(1..10, stage_cursor, fn _, cur ->
        io =
          ExUnit.CaptureIO.capture_io(fn ->
            assert :ok = Comma.Release.transfer_agent_configuration_page(cur)
          end)

        assert ["COMMA_AGENT_TRANSFER_RESULT:" <> json] =
                 io
                 |> String.split("\n", trim: true)
                 |> Enum.filter(&String.starts_with?(&1, "COMMA_AGENT_TRANSFER_RESULT:"))

        res = Jason.decode!(json)
        next = res["next_cursor"] |> Base.decode64!() |> Jason.decode!()

        if next["stage"] == "group_ownership_markers",
          do: {:cont, res["next_cursor"]},
          else: {:halt, next["stage"]}
      end)

    assert final_stage == "workspace_provisioning"
    refute SalixStore.CutoverMarkers.completed_cleanly?("group_ownership_markers_comma_v1")

    assert SalixStore.CutoverMarkers.get("group_ownership_markers_comma_v1")["phase"] ==
             "skipped_not_deployed"

    assert SalixStore.CutoverMarkers.completed_cleanly?("group_ownership_markers_bft_v1")
  end
end
