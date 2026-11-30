defmodule CommaWeb.TeamWorkspacesWebTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  import Plug.Test
  import Plug.Conn

  alias Comma.Data.{TaskRequest, Workspace}
  alias Comma.{Repo, TeamWorkspaces, Workspaces}
  alias CommaWeb.{CftBridgeTools, Router, TaskRequestReceipts, TaskRequestTools}

  defmodule FakeCftBridge do
    @behaviour Comma.Ports.CftBridge

    def set_handler(fun), do: Process.put({__MODULE__, :handler}, fun)
    defp call(op, args), do: Process.get({__MODULE__, :handler}).(op, args)

    @impl true
    def claim_pending_bindings(uid, email), do: call(:claim_pending_bindings, {uid, email})
    @impl true
    def list_pending_invitations(uid), do: call(:list_pending_invitations, uid)
    @impl true
    def accept_member_binding(params), do: call(:accept_member_binding, params)
    @impl true
    def decline_member_binding(params), do: call(:decline_member_binding, params)
    @impl true
    def notify_member_account_deleted(params), do: call(:notify_member_account_deleted, params)
    @impl true
    def resolve_member_binding(params), do: call(:resolve_member_binding, params)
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
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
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

  defp provision_active_team!(user, org_id, org_name, bft_uid) do
    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: org_name,
        org_salix_tenant_id: "tnt_#{org_id}",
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
    colleague_ws = provision_active_team!(colleague, org_id, "Bill Corp", "bft_colleague")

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

    ctx = %{
      group_id: "grp_cft_vamo",
      tenant_id: "tnt_#{org_id}",
      trusted_origin: origin
    }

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
               trusted_origin: origin
             })

    # Personal workspace is forbidden
    assert {:error, :forbidden} =
             CftBridgeTools.swarms(%{
               group_id: personal_ws["default_group_id"],
               trusted_origin: origin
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
                 trusted_origin: unsealed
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
    ws_b = provision_active_team!(bob, org_id, "Rcpt Corp", "bft_rcpt_b")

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
      trusted_origin: %{
        "provider" => "slack",
        "source_message_id" => "msg_off",
        "agent_group_id" => "grp_cft_offline",
        "principal_ref" => %{"connect_id" => "conn_1", "subject_id" => "U_ALICE"},
        "provider_context" => %{"channel_id" => "C1", "thread_ts" => "1.1"}
      }
    }

    assert {:error, :bft_subsystem_unavailable} = TaskRequestTools.targets(ctx)

    # 3b. Paired :not_cft_org vs :not_member contract + Feishu sender_open_id derivation
    feishu_ctx = %{
      tenant_id: "ten_feishu_1",
      group_id: "grp_feishu_1",
      trusted_origin: %{
        "provider" => "feishu",
        "source_message_id" => "msg_fs",
        "agent_group_id" => "grp_feishu_1",
        "principal_ref" => %{"connect_id" => "conn_fs", "subject_id" => "ou_123"},
        "provider_context" => %{"chat_id" => "oc_1", "sender_open_id" => "ou_123"}
      }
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

    # :not_cft_org falls back to personal domain (link_required since conn_fs/ou_123 isn't linked)
    assert {:link_required, _url} = TaskRequestTools.targets(feishu_ctx)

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
      trusted_origin: %{
        "provider" => "feishu",
        "provider_subject_type" => "bogus_type",
        "source_message_id" => "msg_bogus",
        "agent_group_id" => "grp_feishu_2",
        "principal_ref" => %{"connect_id" => "conn_fs", "subject_id" => "ou_999"},
        "provider_context" => %{"chat_id" => "oc_1", "sender_open_id" => "ou_999"}
      }
    }

    FakeCftBridge.set_handler(fn :resolve_member_binding, params ->
      assert params.provider_subject_type == "bogus_type"
      {:error, :invalid_subject_type}
    end)

    assert {:error, :invalid_subject_type} = TaskRequestTools.targets(invalid_type_ctx)

    blank_type_ctx = put_in(invalid_type_ctx, [:trusted_origin, "provider_subject_type"], "   ")

    FakeCftBridge.set_handler(fn :resolve_member_binding, params ->
      assert params.provider_subject_type == ""
      {:error, :invalid_subject_type}
    end)

    assert {:error, :invalid_subject_type} = TaskRequestTools.targets(blank_type_ctx)

    non_string_type_ctx =
      put_in(invalid_type_ctx, [:trusted_origin, "provider_subject_type"], 123)

    FakeCftBridge.set_handler(fn :resolve_member_binding, params ->
      assert params.provider_subject_type == 123
      {:error, :invalid_subject_type}
    end)

    assert {:error, :invalid_subject_type} = TaskRequestTools.targets(non_string_type_ctx)

    mismatch_ctx = %{
      tenant_id: "ten_feishu_3",
      group_id: "grp_feishu_3",
      trusted_origin: %{
        "provider" => "feishu",
        "source_message_id" => "msg_mm",
        "agent_group_id" => "grp_feishu_3",
        "principal_ref" => %{"connect_id" => "conn_fs", "subject_id" => "other_id"},
        "provider_context" => %{"chat_id" => "oc_1", "sender_open_id" => "ou_different"}
      }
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
end
