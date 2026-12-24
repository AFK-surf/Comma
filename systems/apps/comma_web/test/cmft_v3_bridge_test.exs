defmodule CommaWeb.CmftV3BridgeTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  import Ecto.Query
  import Plug.Test
  import Plug.Conn

  alias BridgeForTeams.Cmft
  alias BridgeForTeams.Schema.{Agent, Organization, Project}
  alias Comma.Ports.CmftControl
  alias Comma.Ports.CmftControl.Cache
  alias Comma.Stations
  alias Comma.Stations.Signature
  alias CommaWeb.{Router, StationSocket}
  alias SalixAgent.AgentActor.SessionDelivery
  alias SalixIM.{ConversationServer, RouterConversationInput}

  @origin "https://api.comma.test"

  defmodule FakeL4ES do
    @behaviour BridgeForTeams.Cmft.L4ESClient

    @impl true
    def create_sandbox(group_id, name, opts) do
      if pid = SystemsRuntime.get_env(:comma_web, :cmft_test_l4es_pid) do
        send(pid, {:l4es_create, group_id, name, opts})
      end

      {:ok, %{"name" => name, "state" => "running"}}
    end

    @impl true
    def get_sandbox(_group_id, name), do: {:ok, %{"name" => name, "state" => "running"}}

    @impl true
    def stop_sandbox(_group_id, _name), do: :ok

    @impl true
    def delete_sandbox(_group_id, _name), do: :ok
  end

  defmodule StubL4ESSigner do
    def sign(claims), do: {:ok, "assertion-for-" <> claims.workspace_id}
  end

  defmodule FlakyReceiptStore do
    def start_fail_delivered_once do
      {:ok, pid} = Elixir.Agent.start_link(fn -> %{fail_delivered: true} end)
      SystemsRuntime.put_env(:comma_web, :cmft_flaky_receipt_pid, pid)
      pid
    end

    def get(key), do: SalixStore.CasRecord.get(key)
    def create(key, value), do: SalixStore.CasRecord.create(key, value)

    def update(key, fun, opts \\ []) do
      pid = SystemsRuntime.get_env(:comma_web, :cmft_flaky_receipt_pid)

      should_fail =
        is_pid(pid) and
          match?(%{"status" => "delivered"}, fun.(%{"status" => "pending"})) and
          Elixir.Agent.get_and_update(pid, fn state ->
            {state.fail_delivered, %{state | fail_delivered: false}}
          end)

      if should_fail do
        {:error, :cas_write_failed}
      else
        SalixStore.CasRecord.update(key, fun, opts)
      end
    end
  end

  defmodule FlakyConversationServer do
    def start_fail_once do
      {:ok, pid} = Elixir.Agent.start_link(fn -> %{fail_next: true, calls: 0} end)
      SystemsRuntime.put_env(:comma_web, :cmft_flaky_conv_pid, pid)
      pid
    end

    def call_count do
      pid = SystemsRuntime.get_env(:comma_web, :cmft_flaky_conv_pid)
      Elixir.Agent.get(pid, & &1.calls)
    end

    def append_group_conversation_agent_message(group_id, conversation_id, agent_id, attrs) do
      pid = SystemsRuntime.get_env(:comma_web, :cmft_flaky_conv_pid)

      should_fail =
        Elixir.Agent.get_and_update(pid, fn state ->
          {state.fail_next, %{state | fail_next: false, calls: state.calls + 1}}
        end)

      if should_fail do
        {:error, :conversation_write_failed}
      else
        SalixIM.ConversationServer.append_group_conversation_agent_message(
          group_id,
          conversation_id,
          agent_id,
          attrs
        )
      end
    end
  end

  defmodule MockExternalProvidersPlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw_body, conn} = read_body(conn)
      decoded = if raw_body == "", do: %{}, else: Jason.decode!(raw_body)

      if pid = SystemsRuntime.get_env(:comma_web, :cmft_mock_provider_test_pid) do
        SystemsRuntime.Proc.send(
          pid,
          {:external_provider_http, conn.method, conn.request_path, conn.query_string, decoded}
        )
      end

      response =
        cond do
          conn.request_path == "/app/getAppAccessToken" ->
            %{"access_token" => "qq-test-token", "expires_in" => 7200}

          String.starts_with?(conn.request_path, "/v2/") ->
            %{"id" => "qq_sent_1", "timestamp" => 1_700_000_000}

          String.starts_with?(conn.request_path, "/open-apis/im/v1/messages") ->
            %{
              "code" => 0,
              "data" => %{
                "message_id" => "om_sent_1",
                "chat_id" => decoded["chat_id"] || "oc_test",
                "thread_id" => "omt_sent_1"
              }
            }

          true ->
            %{"code" => 0, "data" => %{}}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(response))
    end
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)

    prev_l4es = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_l4es_client)
    prev_salix_l4es = SystemsRuntime.get_env(:salix_web, :l4es)
    prev_salix_signer = SystemsRuntime.get_env(:salix_web, :l4es_assertion_signer)
    prev_slack_req = SystemsRuntime.get_env(:salix_im, :slack_req_options)
    prev_ops = SystemsRuntime.get_env(:comma_web, :api_token)
    prev_stations = SystemsRuntime.get_env(:comma_core, :stations)
    prev_salix_stations = SystemsRuntime.get_env(:salix_store, :stations)
    prev_sub_key = SystemsRuntime.get_env(:salix_agent, :subscription_storage_key)
    prev_out = SystemsRuntime.get_env(:comma_web, :cmft_outbound_deliverer)
    prev_mcp_exec = SystemsRuntime.get_env(:comma_web, :station_mcp_executor)
    prev_mcp_tools = SystemsRuntime.get_env(:comma_web, :station_mcp_tools_fn)
    prev_dispatcher = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)

    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, FakeL4ES)
    SystemsRuntime.put_env(:comma_web, :api_token, "test-cmft-ops-token")
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, CommaWeb.ChannelBridge)

    SystemsRuntime.put_env(
      :salix_agent,
      :subscription_storage_key,
      SystemsRuntime.Proc.random_bytes(32)
    )

    SystemsRuntime.delete_env(:comma_web, :cmft_outbound_deliverer)
    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)
    SystemsRuntime.put_env(:salix_store, :stations, kek: SystemsRuntime.Proc.random_bytes(32))

    SystemsRuntime.put_env(:comma_core, :stations,
      origin: @origin,
      relay_urls: ["https://relay.comma.test"],
      gateway_keys: [String.duplicate("cd", 32)]
    )

    SystemsRuntime.put_env(:comma_web, :cmft_test_l4es_pid, self())
    cleanup_cmft_salix_store()
    Cache.reset_all()

    org = insert_org!("cft-v3")
    project = insert_project!(org, "swarm-alpha")
    router_agent = insert_router_agent!(org, project)

    on_exit(fn ->
      restore_env(:bridge_for_teams_core, :cmft_l4es_client, prev_l4es)
      restore_env(:salix_web, :l4es, prev_salix_l4es)
      restore_env(:salix_web, :l4es_assertion_signer, prev_salix_signer)
      restore_env(:salix_im, :slack_req_options, prev_slack_req)
      restore_env(:comma_web, :api_token, prev_ops)
      restore_env(:comma_core, :stations, prev_stations)
      restore_env(:salix_store, :stations, prev_salix_stations)
      restore_env(:salix_agent, :subscription_storage_key, prev_sub_key)
      restore_env(:comma_web, :cmft_outbound_deliverer, prev_out)
      restore_env(:comma_web, :station_mcp_executor, prev_mcp_exec)
      restore_env(:comma_web, :station_mcp_tools_fn, prev_mcp_tools)
      restore_env(:salix_agent, :cmft_inbound_dispatcher, prev_dispatcher)
      SystemsRuntime.delete_env(:comma_web, :cmft_test_l4es_pid)

      cleanup_cmft_salix_store()
      Cache.reset_all()
      BridgeForTeams.Repo.delete(org)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
    end)

    {:ok, org: org, project: project, router_agent: router_agent}
  end

  test "real L4ESClient -> SalixWeb.L4ES HTTP contract (no mock of L4ESClient)", %{
    project: project
  } do
    test_pid = SystemsRuntime.Proc.self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      decoded = if raw_body == "", do: nil, else: Jason.decode!(raw_body)

      SystemsRuntime.Proc.send(
        test_pid,
        {:real_l4es_http, conn.method, conn.request_path, conn.query_string, decoded}
      )

      cond do
        conn.method == "POST" and String.ends_with?(conn.request_path, "/sandboxes") ->
          Req.Test.json(Plug.Conn.put_status(conn, 201), %{
            "name" => decoded["name"],
            "state" => "running"
          })

        conn.method == "GET" ->
          Req.Test.json(conn, %{"name" => Path.basename(conn.request_path), "state" => "running"})

        conn.method == "POST" and String.ends_with?(conn.request_path, "/stop") ->
          Req.Test.json(conn, %{"ok" => true})

        conn.method == "DELETE" ->
          Plug.Conn.send_resp(conn, 204, "")

        true ->
          Req.Test.json(conn, %{"ok" => true})
      end
    end)

    Req.Test.set_req_test_to_shared()
    SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_l4es_client)

    SystemsRuntime.put_env(:salix_web, :l4es,
      url: "https://l4es.test",
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    SystemsRuntime.put_env(:salix_web, :l4es_assertion_signer, StubL4ESSigner)

    {:ok, sbx} =
      Cmft.create_sandbox(project.id, %{
        "enroller_user_id" => "admin-1",
        "cloud_origin" => @origin
      })

    ws_prefix = "/api/workspaces/comma:" <> project.salix_group_id <> "/sandboxes"
    sbx_path = ws_prefix <> "/" <> sbx["sandbox_name"]

    assert_received {:real_l4es_http, "POST", ^ws_prefix, _, create_body}
    assert create_body["name"] == sbx["sandbox_name"]
    assert create_body["env"]["STILLFAIL_MANAGED_PROFILES"] == "1"
    assert String.starts_with?(create_body["secrets"]["CMFT_ENROLL_TOKEN"], "cmft.")

    assert {:ok, _} = Cmft.sync_sandbox(sbx["id"])
    assert_received {:real_l4es_http, "GET", ^sbx_path, _, _}

    assert {:ok, _} = Cmft.stop_sandbox(sbx["id"])
    stop_path = sbx_path <> "/stop"
    assert_received {:real_l4es_http, "POST", ^stop_path, "force=1", _}

    assert {:ok, _} = Cmft.delete_sandbox(sbx["id"])
    assert_received {:real_l4es_http, "DELETE", ^sbx_path, "force=1", _}
  end

  test "Admin API manages CFT projects, sandboxes (no plaintext reissue-enroll-token), pools, accounts, OAuth 409, and mode gating",
       %{project: project} do
    conn = admin_req(:get, "/v1/comma/admin/cmft/projects?limit=10&offset=0")
    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert Enum.any?(body["projects"], &(&1["project_id"] == project.id))
    assert body["limit"] == 10
    assert body["offset"] == 0

    conn =
      admin_req(:put, "/v1/comma/admin/cmft/projects/#{project.id}/mode", %{
        "execution_mode" => "cmft"
      })

    assert conn.status == 422
    assert Jason.decode!(conn.resp_body)["error"] == "no_eligible_cmft_station"

    conn = admin_req(:post, "/v1/comma/admin/cmft/projects/#{project.id}/sandboxes", %{})
    assert conn.status == 201
    sbx = Jason.decode!(conn.resp_body)
    assert String.starts_with?(sbx["sandbox_name"], "cmft-")

    assert_received {:l4es_create, _gid, _name, l4es_opts}
    enroll_token = l4es_opts[:secrets]["CMFT_ENROLL_TOKEN"]

    # Plaintext reissue-enroll-token HTTP endpoint does not exist (404)
    reissue_conn =
      admin_req(:post, "/v1/comma/admin/cmft/sandboxes/#{sbx["id"]}/reissue-enroll-token", %{})

    assert reissue_conn.status == 404

    station = gen_station()
    enroll_sig = sign(station, Signature.enroll_message(@origin, enroll_token, station.id))

    assert {:ok, enrolled} =
             Stations.enroll(
               %{
                 "token" => enroll_token,
                 "station" => station.id,
                 "signature" => enroll_sig,
                 "version" => "0.2.0"
               },
               @origin
             )

    assert is_binary(enrolled["workspace"])

    conn =
      admin_req(:post, "/v1/comma/admin/cmft/pools", %{
        "name" => "Claude Team Pool",
        "provider" => "anthropic"
      })

    assert conn.status == 201
    pool = Jason.decode!(conn.resp_body)

    conn =
      admin_req(:post, "/v1/comma/admin/cmft/pools/#{pool["id"]}/accounts", %{
        "label" => "acct-1",
        "auth_kind" => "oauth_token",
        "credential" => "sk-ant-oat-1"
      })

    assert conn.status == 201
    acct = Jason.decode!(conn.resp_body)

    conn =
      admin_req(:put, "/v1/comma/admin/cmft/accounts/#{acct["id"]}/assign", %{
        "sandbox_id" => sbx["id"]
      })

    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["sandbox_id"] == sbx["id"]

    # Delivering managed_profiles_frame marks OAuth handed over -> reassigning returns HTTP 409
    st_row_oauth = SalixStore.Repo.get!(SalixStore.Stations.Station, station.id)
    st_us_oauth = DateTime.to_unix(st_row_oauth.enrolled_at, :microsecond)
    assert {:ok, _frame} = Cmft.managed_profiles_frame(station.id, st_us_oauth)
    conn2 = admin_req(:post, "/v1/comma/admin/cmft/projects/#{project.id}/sandboxes", %{})
    assert conn2.status == 201
    sbx2 = Jason.decode!(conn2.resp_body)
    assert_received {:l4es_create, _, _, _}

    conflict_conn =
      admin_req(:put, "/v1/comma/admin/cmft/accounts/#{acct["id"]}/assign", %{
        "sandbox_id" => sbx2["id"]
      })

    assert conflict_conn.status == 409
    assert Jason.decode!(conflict_conn.resp_body)["error"] == "oauth_handover_requires_reimport"

    conn =
      admin_req(:put, "/v1/comma/admin/cmft/projects/#{project.id}/mode", %{
        "execution_mode" => "cmft",
        "force" => true
      })

    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["execution_mode"] == "cmft"

    conn = admin_req(:post, "/v1/comma/admin/cmft/accounts/#{acct["id"]}/refresh", %{})
    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["requested"] == true
  end

  test "external Slack dual threads reach the one Router brain thread with their own reply targets, and legacy outbound replies go to the thread just delivered",
       %{
         org: org,
         project: project,
         router_agent: router_agent
       } do
    # 1. Provision & enroll CMFT station + account + cmft mode
    {:ok, sbx} = Cmft.create_sandbox(project.id, %{"cloud_origin" => @origin})
    assert_received {:l4es_create, _, _, l4es_opts}
    station = gen_station()
    enroll_token = l4es_opts[:secrets]["CMFT_ENROLL_TOKEN"]
    sig = sign(station, Signature.enroll_message(@origin, enroll_token, station.id))

    assert {:ok, _} =
             Stations.enroll(
               %{
                 "token" => enroll_token,
                 "station" => station.id,
                 "signature" => sig,
                 "version" => "0.2.0"
               },
               @origin
             )

    {:ok, pool} = Cmft.create_pool(%{"name" => "Slack Pool", "provider" => "anthropic"})

    {:ok, _acct} =
      Cmft.add_account(pool["id"], %{
        "label" => "slack-acct",
        "auth_kind" => "api_key",
        "credential" => "sk-ant-slack",
        "sandbox_id" => sbx["id"]
      })

    {:ok, _} = Cmft.set_execution_mode(project.id, "cmft", force: true)

    # 2. Seed a real Slack connect in the Group and stub Slack Web API HTTP via Req.Test
    connect_id = "sl_cmft_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _} =
      SalixStore.CasRecord.create(
        SalixStore.Keys.ctl_im_connect(project.salix_group_id, connect_id),
        %{
          "tenant_id" => org.salix_tenant_id,
          "group_id" => project.salix_group_id,
          "connect_id" => connect_id,
          "provider" => "slack",
          "workspace_id" => "T_CMFT",
          "workspace_name" => "CMFT Test",
          "bot_token" => "xoxb-cmft-test",
          "granted_bot_scopes" => ["chat:write"],
          "oauth_completed_at" => now_ms,
          "created_at" => now_ms,
          "updated_at" => now_ms
        }
      )

    test_pid = SystemsRuntime.Proc.self()

    Req.Test.stub(:cmft_slack_stub, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      form = URI.decode_query(raw_body)
      SystemsRuntime.Proc.send(test_pid, {:slack_http_post, conn.request_path, form})

      Req.Test.json(conn, %{
        "ok" => true,
        "channel" => form["channel"],
        "ts" => "1700009999.000100"
      })
    end)

    Req.Test.set_req_test_to_shared()
    SystemsRuntime.put_env(:salix_im, :slack_req_options, plug: {Req.Test, :cmft_slack_stub})

    {:push, _init_frames, sock_state} =
      StationSocket.init(%{station_id: station.id, version: "0.2.0", origin: @origin})

    # 3. Append TWO distinct Slack threads into the SAME fixed Router Conversation
    {:ok, router_record} = SalixAgent.AgentControl.get_record(router_agent.salix_agent_id)
    {:ok, router_session_id} = SalixStore.RuntimeIds.persisted_router_session_id(router_record)

    meta_t1 = %{
      "provider" => "slack",
      "connect_id" => connect_id,
      "channel_id" => "C_ENG",
      "thread_ts" => "1700000001.000100",
      "message_ts" => "1700000001.000100",
      "user_id" => "U_LIN"
    }

    meta_t2 = %{
      "provider" => "slack",
      "connect_id" => connect_id,
      "channel_id" => "C_ENG",
      "thread_ts" => "1700000002.000200",
      "message_ts" => "1700000002.000200",
      "user_id" => "U_ALEX"
    }

    trusted_1 = %{
      "provider" => "slack",
      "agent_group_id" => project.salix_group_id,
      "source_message_id" => "slack_src_1",
      "provider_context" => meta_t1
    }

    trusted_2 = %{
      "provider" => "slack",
      "agent_group_id" => project.salix_group_id,
      "source_message_id" => "slack_src_2",
      "provider_context" => meta_t2
    }

    {:ok, msg1} =
      RouterConversationInput.append_provider_input(
        project.salix_group_id,
        "slack_src_1",
        %{
          content: "question in thread 1",
          session_id: router_session_id,
          trusted_origin: trusted_1
        },
        meta_t1
      )

    # 4a. Real RouterConversationInput -> ConversationActor -> AgentReplyTask -> SessionDelivery -> ChannelBridge
    {sock_state, frame1} = accept_inbound_frame!(sock_state)

    brain_tk = "cmft:router:" <> project.id
    assert frame1["thread_key"] == brain_tk
    assert frame1["channel"] == "slack"
    assert frame1["outbound_mode"] == "mcp_only"
    assert frame1["metadata"]["reply_target"]["thread_ts"] == "1700000001.000100"

    # Legacy v1 channel_outbound replies to the thread the brain was just given
    out1 =
      Jason.encode!(%{
        "type" => "channel_outbound",
        "id" => "sl_out_1",
        "thread_key" => brain_tk,
        "text" => "answer for thread 1"
      })

    {:push, {:text, ack1_raw}, sock_state} =
      StationSocket.handle_in({out1, opcode: :text}, sock_state)

    assert %{"type" => "channel_outbound_ack", "id" => "sl_out_1", "ok" => true} =
             Jason.decode!(ack1_raw)

    assert_received {:slack_http_post, "/api/chat.postMessage", form1}
    assert form1["channel"] == "C_ENG"
    assert form1["thread_ts"] == "1700000001.000100"
    assert form1["text"] == "answer for thread 1"

    {:ok, msg2} =
      RouterConversationInput.append_provider_input(
        project.salix_group_id,
        "slack_src_2",
        %{
          content: "question in thread 2",
          session_id: router_session_id,
          trusted_origin: trusted_2
        },
        meta_t2
      )

    # Both provider inputs land in the SAME fixed Router Conversation!
    {:ok, router_conv} = RouterConversationInput.ensure(project.salix_group_id)
    assert is_binary(router_conv["conversation_id"])
    assert msg1["seq"] == 1
    # The legacy reply to thread 1 sits between the two inputs.
    assert msg2["seq"] > msg1["seq"] + 1

    # 4b. The second thread reaches the same continuous Router brain, with its own reply target
    {sock_state, frame2} = accept_inbound_frame!(sock_state)

    assert frame2["thread_key"] == brain_tk
    assert frame2["metadata"]["reply_target"]["thread_ts"] == "1700000002.000200"

    out2 =
      Jason.encode!(%{
        "type" => "channel_outbound",
        "id" => "sl_out_2",
        "thread_key" => brain_tk,
        "text" => "answer for thread 2"
      })

    {:push, {:text, ack2_raw}, _sock_state} =
      StationSocket.handle_in({out2, opcode: :text}, sock_state)

    assert %{"type" => "channel_outbound_ack", "id" => "sl_out_2", "ok" => true} =
             Jason.decode!(ack2_raw)

    assert_received {:slack_http_post, "/api/chat.postMessage", form2}
    assert form2["channel"] == "C_ENG"
    assert form2["thread_ts"] == "1700000002.000200"
    assert form2["text"] == "answer for thread 2"
  end

  test "CmftControl ETS cache updates immediately via PubSub and preserves zero blast radius on BFT failure",
       %{project: project} do
    personal_group_id = "grp1_personal_0000000001"

    # Prime ETS cache while project is still in cloud mode
    assert {:ok, :cloud} = CmftControl.resolve_cmft_project(project.salix_group_id)
    assert {:ok, :cloud} = CmftControl.resolve_cmft_project(personal_group_id)

    # Switching project to cmft broadcasts via PubSub and updates ETS immediately (no 5s wait)
    {:ok, _} = Cmft.set_execution_mode(project.id, "cmft", force: true)
    assert {:ok, {:cmft, ctx}} = CmftControl.resolve_cmft_project(project.salix_group_id)
    assert ctx.project_id == project.id
    assert Cache.last_known_member?(project.salix_group_id)
    refute Cache.last_known_member?(personal_group_id)

    # Simulate BFT RPC failure (0ms timeout after invalidating TTL entry)
    prev_timeout = SystemsRuntime.get_env(:comma_core, :cmft_control_rpc_timeout_ms)
    SystemsRuntime.put_env(:comma_core, :cmft_control_rpc_timeout_ms, 0)
    Cache.invalidate()

    on_exit(fn -> restore_env(:comma_core, :cmft_control_rpc_timeout_ms, prev_timeout) end)

    # Known cmft group fails closed, while personal workspace group continues on :cloud (zero blast radius!)
    assert {:error, :cft_unavailable} = CmftControl.resolve_cmft_project(project.salix_group_id)
    assert {:ok, :cloud} = CmftControl.resolve_cmft_project(personal_group_id)
  end

  test "moving a station to another Group immediately revokes its old CMFT sandbox binding and MCP access",
       %{org: org, project: project_a} do
    project_b = insert_project!(org, "swarm-dest")
    _router_b = insert_router_agent!(org, project_b)

    {:ok, _sbx_a} = Cmft.create_sandbox(project_a.id, %{"cloud_origin" => @origin})
    assert_received {:l4es_create, _, _, l4es_a}
    station = gen_station()
    tok_a = l4es_a[:secrets]["CMFT_ENROLL_TOKEN"]

    assert {:ok, _} =
             Stations.enroll(
               %{
                 "token" => tok_a,
                 "station" => station.id,
                 "signature" =>
                   sign(station, Signature.enroll_message(@origin, tok_a, station.id)),
                 "version" => "0.2.0"
               },
               @origin
             )

    {:ok, _} = Cmft.set_execution_mode(project_a.id, "cmft", force: true)
    st_row_mcp = SalixStore.Repo.get!(SalixStore.Stations.Station, station.id)
    st_us_mcp = DateTime.to_unix(st_row_mcp.enrolled_at, :microsecond)
    assert {:ok, _} = Cmft.station_mcp_context(station.id, st_us_mcp)

    # Now enroll the SAME station into Project B's sandbox (moves station to Project B's group)
    {:ok, _sbx_b} = Cmft.create_sandbox(project_b.id, %{"cloud_origin" => @origin})
    assert_received {:l4es_create, _, _, l4es_b}
    tok_b = l4es_b[:secrets]["CMFT_ENROLL_TOKEN"]

    assert {:ok, _} =
             Stations.enroll(
               %{
                 "token" => tok_b,
                 "station" => station.id,
                 "signature" =>
                   sign(station, Signature.enroll_message(@origin, tok_b, station.id)),
                 "version" => "0.2.0"
               },
               @origin
             )

    # Project A's sandbox no longer owns this station, and MCP on Project B (still cloud) returns 403
    {:ok, status_a} = Cmft.get_project_status(project_a.id)
    assert Enum.all?(status_a["sandboxes"], &is_nil(&1["station_id"]))
    denied = mcp_req(station, %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})
    assert denied.status == 403
  end

  test "real SessionDelivery + dual internal conversations in one Router brain + real SalixIM agent-authored outbound + StationMcp offers reply tools",
       %{
         org: org,
         project: project,
         router_agent: router_agent
       } do
    {:ok, sbx} = Cmft.create_sandbox(project.id, %{"cloud_origin" => @origin})
    assert_received {:l4es_create, _gid, _name, l4es_opts}
    enroll_token = l4es_opts[:secrets]["CMFT_ENROLL_TOKEN"]

    station = gen_station()
    enroll_sig = sign(station, Signature.enroll_message(@origin, enroll_token, station.id))

    assert {:ok, _} =
             Stations.enroll(
               %{
                 "token" => enroll_token,
                 "station" => station.id,
                 "signature" => enroll_sig,
                 "version" => "0.2.0"
               },
               @origin
             )

    {:ok, pool} = Cmft.create_pool(%{"name" => "V3 Pool", "provider" => "anthropic"})

    {:ok, acct} =
      Cmft.add_account(pool["id"], %{
        "label" => "v3-acct",
        "auth_kind" => "oauth_token",
        "credential" => "sk-ant-oat-v3",
        "sandbox_id" => sbx["id"]
      })

    {:ok, _} = Cmft.set_execution_mode(project.id, "cmft", force: true)

    {:push, init_frames, sock_state} =
      StationSocket.init(%{station_id: station.id, version: "0.2.0", origin: @origin})

    decoded_init = Enum.map(init_frames, fn {:text, raw} -> Jason.decode!(raw) end)
    types = Enum.map(decoded_init, & &1["type"])
    assert "state" in types
    assert "managed_profiles" in types
    assert "managed_mcp_servers" in types

    profiles_frame = Enum.find(decoded_init, &(&1["type"] == "managed_profiles"))
    assert length(profiles_frame["profiles"]) == 1
    assert hd(profiles_frame["profiles"])["runtime"] == "claude"
    assert hd(profiles_frame["profiles"])["name"] == "v3-acct"

    status_frame =
      Jason.encode!(%{
        "type" => "managed_profiles_status",
        "applied_revision" => profiles_frame["revision"],
        "profiles" => [
          %{
            "id" => acct["id"],
            "quota" => %{
              "state" => "ok",
              "plan" => "Max",
              "windows" => [
                %{"id" => "5h", "label" => "5h", "usedPercent" => 12.0, "windowMinutes" => 300}
              ],
              "updatedAt" => 1_796_150_000_000
            }
          }
        ]
      })

    assert {:ok, sock_state} = StationSocket.handle_in({status_frame, opcode: :text}, sock_state)
    %{"pools" => [pool_after]} = Cmft.list_pools()
    acct_after = hd(pool_after["accounts"])
    assert acct_after["quota"]["plan"] == "Max"
    assert hd(acct_after["quota"]["windows"])["usedPercent"] == 12.0

    {:ok, router_record} = SalixAgent.AgentControl.get_record(router_agent.salix_agent_id)
    {:ok, router_session_id} = SalixStore.RuntimeIds.persisted_router_session_id(router_record)

    router_participant = %{
      "actor_type" => "agent",
      "agent_id" => router_agent.salix_agent_id,
      "payload" => %{"session_id" => router_session_id},
      "role_label" => "router",
      "state" => "active"
    }

    {:ok, conv1} =
      ConversationServer.create_group_conversation(project.salix_group_id, %{
        "title" => "Thread 1",
        "kind" => "user_chat",
        "participants" => [router_participant]
      })

    {:ok, conv2} =
      ConversationServer.create_group_conversation(project.salix_group_id, %{
        "title" => "Thread 2",
        "kind" => "user_chat",
        "participants" => [router_participant]
      })

    conv1_id = conv1["conversation_id"]
    conv2_id = conv2["conversation_id"]
    assert conv1_id != conv2_id

    entry_conv1 = %{
      source_message_id: "src_conv1_1",
      activate_on_admission: true,
      conversation_source: %{
        "conversation_id" => conv1_id,
        "participant_id" => "part_1",
        "generation" => router_session_id,
        "seq" => 1
      },
      payload: %{
        session_id: router_session_id,
        kind: "user",
        text: "hello thread 1",
        sender: %{"id" => "usr_1", "name" => "Lin"},
        trusted_origin: %{"conversation_id" => conv1_id},
        trusted_attachment_refs: [
          %{
            "name" => "spec.pdf",
            "url" => "https://files.example.com/spec.pdf",
            "mime_type" => "application/pdf"
          }
        ]
      }
    }

    reject_task =
      Task.async(fn ->
        SessionDelivery.stage(router_agent.salix_agent_id, entry_conv1,
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)

    {ref_r, pid_r, frame_r} =
      SystemsRuntime.Proc.receive do
        {:comma_station_channel_inbound, r, p, f} -> {r, p, f}
      end

    brain_tk = "cmft:router:" <> project.id
    assert frame_r["thread_key"] == brain_tk

    {:push, {:text, _}, sock_state} =
      StationSocket.handle_info(
        {:comma_station_channel_inbound, ref_r, pid_r, frame_r},
        sock_state
      )

    nack_raw =
      Jason.encode!(%{
        "type" => "channel_inbound_ack",
        "id" => frame_r["id"],
        "ok" => false,
        "error" => "station_busy"
      })

    assert {:ok, sock_state} = StationSocket.handle_in({nack_raw, opcode: :text}, sock_state)
    assert {:error, {:cmft_inbound_rejected, "station_busy"}} = Task.await(reject_task, :infinity)

    task1 =
      Task.async(fn ->
        SessionDelivery.stage(router_agent.salix_agent_id, entry_conv1,
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)

    {ref1, pid1, frame1} =
      SystemsRuntime.Proc.receive do
        {:comma_station_channel_inbound, r, p, f} -> {r, p, f}
      end

    assert frame1["type"] == "channel_inbound"
    assert frame1["thread_key"] == brain_tk
    assert frame1["metadata"]["conversation_id"] == conv1_id
    assert frame1["text"] == "hello thread 1"
    assert frame1["sender"] == "Lin"

    {:push, {:text, _}, sock_state} =
      StationSocket.handle_info({:comma_station_channel_inbound, ref1, pid1, frame1}, sock_state)

    ack1 = Jason.encode!(%{"type" => "channel_inbound_ack", "id" => frame1["id"], "ok" => true})
    assert {:ok, sock_state} = StationSocket.handle_in({ack1, opcode: :text}, sock_state)
    assert {:ok, :committed, []} = Task.await(task1, :infinity)

    out_raw =
      Jason.encode!(%{
        "type" => "channel_outbound",
        "id" => "out_real_1",
        "thread_key" => brain_tk,
        "text" => "reply from CMFT station"
      })

    {:push, {:text, out_ack_raw}, sock_state} =
      StationSocket.handle_in({out_raw, opcode: :text}, sock_state)

    assert %{"type" => "channel_outbound_ack", "id" => "out_real_1", "ok" => true} =
             Jason.decode!(out_ack_raw)

    {:ok, msgs} =
      SalixIM.Conversations.list_group_conversation_messages(project.salix_group_id, conv1_id)

    assert [reply_msg] = msgs
    assert reply_msg["actor_type"] == "agent"
    assert reply_msg["agent_id"] == router_agent.salix_agent_id
    assert [%{"type" => "text", "text" => "reply from CMFT station"}] = reply_msg["content"]

    entry_conv2 = %{
      source_message_id: "src_conv2_1",
      activate_on_admission: true,
      conversation_source: %{
        "conversation_id" => conv2_id,
        "participant_id" => "part_2",
        "generation" => router_session_id,
        "seq" => 1
      },
      payload: %{
        session_id: router_session_id,
        kind: "user",
        text: "hello thread 2",
        sender: %{"id" => "usr_2", "name" => "Alex"}
      }
    }

    task2 =
      Task.async(fn ->
        SessionDelivery.stage(router_agent.salix_agent_id, entry_conv2,
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)

    {ref2, pid2, frame2} =
      SystemsRuntime.Proc.receive do
        {:comma_station_channel_inbound, r, p, f} -> {r, p, f}
      end

    assert frame2["thread_key"] == brain_tk
    assert frame2["metadata"]["conversation_id"] == conv2_id

    {:push, {:text, _}, sock_state} =
      StationSocket.handle_info({:comma_station_channel_inbound, ref2, pid2, frame2}, sock_state)

    ack2 = Jason.encode!(%{"type" => "channel_inbound_ack", "id" => frame2["id"], "ok" => true})
    assert {:ok, sock_state} = StationSocket.handle_in({ack2, opcode: :text}, sock_state)
    assert {:ok, :committed, []} = Task.await(task2, :infinity)

    other_project = insert_project!(org, "swarm-beta")

    :ok =
      Cmft.record_channel_thread(
        "cft:conv_other",
        other_project.id,
        other_project.salix_group_id,
        %{
          conversation_id: "conv_other"
        }
      )

    bad_out =
      Jason.encode!(%{
        "type" => "channel_outbound",
        "id" => "out_bad",
        "thread_key" => "cft:conv_other",
        "text" => "spoofed"
      })

    {:push, {:text, bad_ack_raw}, sock_state} =
      StationSocket.handle_in({bad_out, opcode: :text}, sock_state)

    assert %{"ok" => false, "error" => "cross_project_thread_forbidden"} =
             Jason.decode!(bad_ack_raw)

    test_pid = self()

    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [
        %{"name" => "im_api.slack.reply_message", "description" => "duplicate reply"},
        %{"name" => "im_api.feishu.reply_text", "description" => "duplicate feishu reply"},
        %{"name" => "im_api.feishu.send_text", "description" => "duplicate feishu send"},
        %{"name" => "im_api.lark.send_message", "description" => "duplicate lark send"},
        %{"name" => "im_api.qq.send_message", "description" => "duplicate qq send"},
        %{"name" => "im_api.telegram.send_message", "description" => "duplicate tg send"},
        %{"name" => "im_api.slack.add_reaction", "description" => "add reaction"},
        %{"name" => "task_request.targets", "description" => "targets"},
        %{"name" => "task_request.send", "description" => "send"},
        %{"name" => "task_request.list", "description" => "list"},
        %{"name" => "task_request.update", "description" => "update"}
      ]
    end)

    list_resp = mcp_req(station, %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"})
    assert list_resp.status == 200
    tool_names = Enum.map(Jason.decode!(list_resp.resp_body)["result"]["tools"], & &1["name"])
    # In mcp_only mode every reply and send tool is the way out.
    assert "im_api__slack__add_reaction" in tool_names
    assert "im_api__slack__reply_message" in tool_names
    assert "im_api__feishu__reply_text" in tool_names
    assert "im_api__feishu__send_text" in tool_names
    assert "im_api__lark__send_message" in tool_names
    assert "im_api__qq__send_message" in tool_names
    assert "im_api__telegram__send_message" in tool_names
    refute "task_request__targets" in tool_names
    refute "task_request__send" in tool_names
    refute "task_request__list" in tool_names
    refute "task_request__update" in tool_names

    SystemsRuntime.put_env(:comma_web, :station_mcp_executor, fn agent_id,
                                                                 _sid,
                                                                 tool,
                                                                 args,
                                                                 opts ->
      send(test_pid, {:mcp_exec, agent_id, tool, args, opts})
      {:ok, %{"status" => "ok"}}
    end)

    call_resp =
      mcp_req(station, %{
        "jsonrpc" => "2.0",
        "id" => 3,
        "method" => "tools/call",
        "params" => %{
          "name" => "im_api__slack__add_reaction",
          "arguments" => %{"emoji" => "thumbsup"},
          "_meta" => %{
            "thread_key" => "cft:" <> conv1_id,
            "metadata" => %{"source_message_id" => "src_conv1_1"}
          }
        }
      })

    assert call_resp.status == 200

    assert_received {:mcp_exec, _aid, "im_api.slack.add_reaction", %{"emoji" => "thumbsup"},
                     [source_message_ids: ["src_conv1_1"], requester_source_message_ids: []]}

    # Task requests act for the sender of the message a turn answers, which a
    # station call is not bound to yet: refused by either name, never run.
    for {name, id} <- [
          {"task_request__targets", 31},
          {"task_request.send", 32},
          {"task_request__list", 34},
          {"task_request.update", 35}
        ] do
      refused =
        mcp_req(station, %{
          "jsonrpc" => "2.0",
          "id" => id,
          "method" => "tools/call",
          "params" => %{
            "name" => name,
            "arguments" => %{"content" => "ship it", "workspace_id" => "ws_any"},
            "_meta" => %{"metadata" => %{"source_message_id" => "src_conv1_1"}}
          }
        })

      assert refused.status == 200

      assert %{
               "isError" => true,
               "content" => [%{"type" => "text", "text" => "cmft_source_binding_required"}]
             } = Jason.decode!(refused.resp_body)["result"]
    end

    meta_refused =
      mcp_req(station, %{
        "jsonrpc" => "2.0",
        "id" => 33,
        "method" => "tools/call",
        "params" => %{
          "name" => "cft_tool_call",
          "arguments" => %{"name" => "task_request.send", "arguments" => %{"content" => "ship"}},
          "_meta" => %{"metadata" => %{"source_message_id" => "src_conv1_1"}}
        }
      })

    assert meta_refused.status == 200

    assert %{
             "isError" => true,
             "content" => [%{"type" => "text", "text" => "cmft_source_binding_required"}]
           } = Jason.decode!(meta_refused.resp_body)["result"]

    refute_received {:mcp_exec, _aid, "task_request." <> _, _args, _opts}

    {:ok, _} = Cmft.set_execution_mode(project.id, "cloud")

    {:push, {:text, empty_mcp_raw}, _sock_state} =
      StationSocket.handle_info({:comma_station_cmft_mcp, station.id}, sock_state)

    assert %{"type" => "managed_mcp_servers", "servers" => %{}} = Jason.decode!(empty_mcp_raw)

    denied_resp = mcp_req(station, %{"jsonrpc" => "2.0", "id" => 4, "method" => "tools/list"})
    assert denied_resp.status == 403
    assert Jason.decode!(denied_resp.resp_body)["error"] == "cmft_mcp_not_enabled"

    assert {:ok, _} = Stations.active_station(station.id)
    assert {:ok, deleted_sbx} = Cmft.delete_sandbox(sbx["id"])
    assert deleted_sbx["state"] == "deleted"
    assert {:error, :station_removed} = Stations.active_station(station.id)
  end

  test "external Lark (reply endpoint + reply_to + reply_in_thread), Feishu (group + p2p), and QQ outbound replies validate against real SalixIM.Provider HTTP boundaries",
       %{org: org, project: project, router_agent: router_agent} do
    prev_feishu = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    prev_lark = SystemsRuntime.get_env(:salix_im, :lark_api_base_url)
    prev_qq = SystemsRuntime.get_env(:salix_im, :qq_api_base_url)
    prev_test_pid = SystemsRuntime.get_env(:comma_web, :cmft_mock_provider_test_pid)

    base_url = SalixIM.TestSupport.BanditServer.serve_shared_plug!(MockExternalProvidersPlug)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, base_url <> "/open-apis")
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, base_url <> "/open-apis")
    SystemsRuntime.put_env(:salix_im, :qq_api_base_url, base_url)
    SystemsRuntime.put_env(:comma_web, :cmft_mock_provider_test_pid, SystemsRuntime.Proc.self())
    SalixIM.Provider.Feishu.API.reset_token_cache()
    SalixIM.Provider.Lark.API.reset_token_cache()
    SalixIM.Provider.QQ.API.reset_token_cache()

    on_exit(fn ->
      restore_env(:salix_im, :feishu_api_base_url, prev_feishu)
      restore_env(:salix_im, :lark_api_base_url, prev_lark)
      restore_env(:salix_im, :qq_api_base_url, prev_qq)
      restore_env(:comma_web, :cmft_mock_provider_test_pid, prev_test_pid)
      SalixIM.Provider.QQ.API.reset_token_cache()
    end)

    {station, sock_state} = setup_cmft_station!(project, "providers-acct")
    {:ok, router_conv} = RouterConversationInput.ensure(project.salix_group_id)
    {:ok, router_record} = SalixAgent.AgentControl.get_record(router_agent.salix_agent_id)
    {:ok, router_session_id} = SalixStore.RuntimeIds.persisted_router_session_id(router_record)
    now_ms = SystemsClock.system_time(:millisecond)

    # Seed real Lark, Feishu, and QQ connects
    lark_cid = "lk_cmft_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    feishu_cid = "fs_cmft_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    qq_cid = "qq_cmft_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    {:ok, _} =
      SalixStore.CasRecord.create(
        SalixStore.Keys.ctl_im_connect(project.salix_group_id, lark_cid),
        %{
          "tenant_id" => org.salix_tenant_id,
          "group_id" => project.salix_group_id,
          "connect_id" => lark_cid,
          "provider" => "lark",
          "status" => "connected",
          "app_id" => "cli_lark_cmft",
          "app_secret" => "sec_lark",
          "tenant_access_token" => "t-lark-cmft",
          "created_at" => now_ms,
          "updated_at" => now_ms
        }
      )

    {:ok, _} =
      SalixStore.CasRecord.create(
        SalixStore.Keys.ctl_im_connect(project.salix_group_id, feishu_cid),
        %{
          "tenant_id" => org.salix_tenant_id,
          "group_id" => project.salix_group_id,
          "connect_id" => feishu_cid,
          "provider" => "feishu",
          "status" => "connected",
          "app_id" => "cli_feishu_cmft",
          "app_secret" => "sec_feishu",
          "tenant_access_token" => "t-feishu-cmft",
          "created_at" => now_ms,
          "updated_at" => now_ms
        }
      )

    {:ok, _} =
      SalixStore.CasRecord.create(
        SalixStore.Keys.ctl_im_connect(project.salix_group_id, qq_cid),
        %{
          "tenant_id" => org.salix_tenant_id,
          "group_id" => project.salix_group_id,
          "connect_id" => qq_cid,
          "provider" => "qq",
          "status" => "connected",
          "app_id" => "10203040",
          "app_secret" => "qq_sec_cmft",
          "created_at" => now_ms,
          "updated_at" => now_ms
        }
      )

    # 1. Lark group message -> reply hits /im/v1/messages/om_lark_grp_1/reply with reply_in_thread: true
    lark_grp_meta = %{
      "provider" => "lark",
      "connect_id" => lark_cid,
      "chat_id" => "oc_lark_grp",
      "chat_type" => "group",
      "message_id" => "om_lark_grp_1"
    }

    {:ok, _} =
      RouterConversationInput.append_provider_input(
        project.salix_group_id,
        "lark_src_grp_1",
        %{
          content: "hello from lark group",
          session_id: router_session_id,
          trusted_origin: %{
            "provider" => "lark",
            "agent_group_id" => project.salix_group_id,
            "source_message_id" => "lark_src_grp_1",
            "provider_context" => lark_grp_meta
          }
        },
        lark_grp_meta
      )

    {sock_state, lark_grp_frame} = accept_inbound_frame!(sock_state)

    {:push, {:text, lark_ack_raw}, sock_state} =
      StationSocket.handle_in(
        {Jason.encode!(%{
           "type" => "channel_outbound",
           "id" => "out_lark_grp_1",
           "thread_key" => lark_grp_frame["thread_key"],
           "text" => "**Lark group reply**"
         }), opcode: :text},
        sock_state
      )

    assert %{"ok" => true} = Jason.decode!(lark_ack_raw)

    assert_received {:external_provider_http, "POST",
                     "/open-apis/im/v1/messages/om_lark_grp_1/reply", "", lark_body}

    assert lark_body["reply_in_thread"] == true
    assert String.starts_with?(lark_body["uuid"], "bft_")

    # 2. Feishu group message -> reply hits /im/v1/messages/om_fs_grp_1/reply with reply_in_thread: true
    fs_grp_meta = %{
      "provider" => "feishu",
      "connect_id" => feishu_cid,
      "chat_id" => "oc_fs_grp",
      "chat_type" => "group",
      "message_id" => "om_fs_grp_1"
    }

    {:ok, _} =
      RouterConversationInput.append_provider_input(
        project.salix_group_id,
        "fs_src_grp_1",
        %{
          content: "hello from feishu group",
          session_id: router_session_id,
          trusted_origin: %{
            "provider" => "feishu",
            "agent_group_id" => project.salix_group_id,
            "source_message_id" => "fs_src_grp_1",
            "provider_context" => fs_grp_meta
          }
        },
        fs_grp_meta
      )

    {sock_state, fs_grp_frame} = accept_inbound_frame!(sock_state)

    {:push, {:text, fs_grp_ack_raw}, sock_state} =
      StationSocket.handle_in(
        {Jason.encode!(%{
           "type" => "channel_outbound",
           "id" => "out_fs_grp_1",
           "thread_key" => fs_grp_frame["thread_key"],
           "text" => "Feishu group reply"
         }), opcode: :text},
        sock_state
      )

    assert %{"ok" => true} = Jason.decode!(fs_grp_ack_raw)

    assert_received {:external_provider_http, "POST",
                     "/open-apis/im/v1/messages/om_fs_grp_1/reply", "", fs_grp_body}

    assert fs_grp_body["reply_in_thread"] == true
    assert String.starts_with?(fs_grp_body["uuid"], "bft_")

    # 3. Feishu p2p message -> reply hits /im/v1/messages/om_fs_p2p_1/reply with reply_in_thread: false
    fs_p2p_meta = %{
      "provider" => "feishu",
      "connect_id" => feishu_cid,
      "chat_id" => "oc_fs_p2p",
      "chat_type" => "p2p",
      "message_id" => "om_fs_p2p_1",
      "sender_open_id" => "ou_p2p_user"
    }

    {:ok, _} =
      RouterConversationInput.append_provider_input(
        project.salix_group_id,
        "fs_src_p2p_1",
        %{
          content: "hello from feishu p2p",
          session_id: router_session_id,
          trusted_origin: %{
            "provider" => "feishu",
            "agent_group_id" => project.salix_group_id,
            "source_message_id" => "fs_src_p2p_1",
            "provider_context" => fs_p2p_meta
          }
        },
        fs_p2p_meta
      )

    {sock_state, fs_p2p_frame} = accept_inbound_frame!(sock_state)

    {:push, {:text, fs_p2p_ack_raw}, sock_state} =
      StationSocket.handle_in(
        {Jason.encode!(%{
           "type" => "channel_outbound",
           "id" => "out_fs_p2p_1",
           "thread_key" => fs_p2p_frame["thread_key"],
           "text" => "Feishu p2p reply"
         }), opcode: :text},
        sock_state
      )

    assert %{"ok" => true} = Jason.decode!(fs_p2p_ack_raw)

    assert_received {:external_provider_http, "POST",
                     "/open-apis/im/v1/messages/om_fs_p2p_1/reply", "", fs_p2p_body}

    assert fs_p2p_body["reply_in_thread"] == false

    # 4. QQ message -> hits /v2/groups/grp_openid_1/messages with markdown format (no reply_to_message_id)
    qq_meta = %{
      "provider" => "qq",
      "connect_id" => qq_cid,
      "chat_id" => "group:grp_openid_1",
      "message_id" => "qq_in_1"
    }

    {:ok, _} =
      RouterConversationInput.append_provider_input(
        project.salix_group_id,
        "qq_src_1",
        %{
          content: "hello from qq",
          session_id: router_session_id,
          trusted_origin: %{
            "provider" => "qq",
            "agent_group_id" => project.salix_group_id,
            "source_message_id" => "qq_src_1",
            "provider_context" => qq_meta
          }
        },
        qq_meta
      )

    {sock_state, qq_frame} = accept_inbound_frame!(sock_state)

    {:push, {:text, qq_ack_raw}, _sock_state} =
      StationSocket.handle_in(
        {Jason.encode!(%{
           "type" => "channel_outbound",
           "id" => "out_qq_1",
           "thread_key" => qq_frame["thread_key"],
           "text" => "**QQ reply**"
         }), opcode: :text},
        sock_state
      )

    assert %{"ok" => true} = Jason.decode!(qq_ack_raw)
    assert_received {:external_provider_http, "POST", "/app/getAppAccessToken", "", _}

    assert_received {:external_provider_http, "POST", "/v2/groups/grp_openid_1/messages", "",
                     qq_body}

    assert qq_body["msg_type"] == 2
    assert qq_body["markdown"]["content"] == "**QQ reply**"
    refute Map.has_key?(qq_body, "reply_to_message_id")
    assert is_binary(station.id)
    assert is_binary(router_conv["conversation_id"])
  end

  test "channel_outbound two-phase CAS idempotency prevents duplicate Slack POSTs on replay and recovers failed local ConversationServer appends",
       %{org: org, project: project, router_agent: router_agent} do
    prev_conv_mod = SystemsRuntime.get_env(:comma_web, :cmft_conversation_server_mod)
    flaky_pid = FlakyConversationServer.start_fail_once()

    on_exit(fn ->
      restore_env(:comma_web, :cmft_conversation_server_mod, prev_conv_mod)
      SystemsRuntime.delete_env(:comma_web, :cmft_flaky_conv_pid)
      stop_if_alive(flaky_pid)
    end)

    {_station, sock_state} = setup_cmft_station!(project, "idem-acct")

    connect_id = "sl_idem_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _} =
      SalixStore.CasRecord.create(
        SalixStore.Keys.ctl_im_connect(project.salix_group_id, connect_id),
        %{
          "tenant_id" => org.salix_tenant_id,
          "group_id" => project.salix_group_id,
          "connect_id" => connect_id,
          "provider" => "slack",
          "workspace_id" => "T_IDEM",
          "workspace_name" => "CMFT Idem",
          "bot_token" => "xoxb-cmft-idem",
          "granted_bot_scopes" => ["chat:write"],
          "oauth_completed_at" => now_ms,
          "created_at" => now_ms,
          "updated_at" => now_ms
        }
      )

    test_pid = SystemsRuntime.Proc.self()

    Req.Test.stub(:cmft_slack_idem_stub, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      form = URI.decode_query(raw_body)
      SystemsRuntime.Proc.send(test_pid, {:slack_idem_post, conn.request_path, form})

      Req.Test.json(conn, %{
        "ok" => true,
        "channel" => form["channel"],
        "ts" => "1700010000.000100"
      })
    end)

    Req.Test.set_req_test_to_shared()
    SystemsRuntime.put_env(:salix_im, :slack_req_options, plug: {Req.Test, :cmft_slack_idem_stub})

    {:ok, router_record} = SalixAgent.AgentControl.get_record(router_agent.salix_agent_id)
    {:ok, router_session_id} = SalixStore.RuntimeIds.persisted_router_session_id(router_record)

    meta = %{
      "provider" => "slack",
      "connect_id" => connect_id,
      "channel_id" => "C_IDEM",
      "thread_ts" => "1700005000.000100",
      "message_ts" => "1700005000.000100",
      "user_id" => "U_LIN"
    }

    {:ok, _} =
      RouterConversationInput.append_provider_input(
        project.salix_group_id,
        "slack_idem_src_1",
        %{
          content: "idempotency check",
          session_id: router_session_id,
          trusted_origin: %{
            "provider" => "slack",
            "agent_group_id" => project.salix_group_id,
            "source_message_id" => "slack_idem_src_1",
            "provider_context" => meta
          }
        },
        meta
      )

    {sock_state, frame} = accept_inbound_frame!(sock_state)

    # (a) Duplicate channel_outbound with same id -> Slack POST triggers ONCE, both return ok: true
    out_a =
      Jason.encode!(%{
        "type" => "channel_outbound",
        "id" => "out_dup_1",
        "thread_key" => frame["thread_key"],
        "text" => "reply once"
      })

    {:push, {:text, ack_a1_raw}, sock_state} =
      StationSocket.handle_in({out_a, opcode: :text}, sock_state)

    assert %{"type" => "channel_outbound_ack", "id" => "out_dup_1", "ok" => true} =
             Jason.decode!(ack_a1_raw)

    assert_received {:slack_idem_post, "/api/chat.postMessage", form_a}
    decoded_meta = Jason.decode!(form_a["metadata"])
    assert decoded_meta["event_type"] == "salix_conversation_delivery"
    assert decoded_meta["event_payload"]["operation_ref"] == "cmft-out:out_dup_1"

    {:push, {:text, ack_a2_raw}, sock_state} =
      StationSocket.handle_in({out_a, opcode: :text}, sock_state)

    assert %{"type" => "channel_outbound_ack", "id" => "out_dup_1", "ok" => true} =
             Jason.decode!(ack_a2_raw)

    refute_received {:slack_idem_post, _, _}

    # (b) First delivery succeeds on Slack, fails on local ConversationServer -> retryable error;
    # replay skips Slack POST (still 1 total!) and completes local Conversation append.
    SystemsRuntime.put_env(:comma_web, :cmft_conversation_server_mod, FlakyConversationServer)

    out_b =
      Jason.encode!(%{
        "type" => "channel_outbound",
        "id" => "out_recover_1",
        "thread_key" => frame["thread_key"],
        "text" => "reply two-phase"
      })

    {:push, {:text, ack_b1_raw}, sock_state} =
      StationSocket.handle_in({out_b, opcode: :text}, sock_state)

    assert %{
             "type" => "channel_outbound_ack",
             "id" => "out_recover_1",
             "ok" => false,
             "retryable" => true
           } = Jason.decode!(ack_b1_raw)

    assert_received {:slack_idem_post, "/api/chat.postMessage", _form_b}

    receipt_key =
      "cmft:outbound:" <>
        project.salix_group_id <>
        ":" <> (:crypto.hash(:sha256, "out_recover_1") |> Base.encode16(case: :lower))

    assert {:ok, %{"status" => "delivered", "conversation_recorded" => false}} =
             SalixStore.CasRecord.get(receipt_key)

    # Replay same id: MUST NOT call Slack again; MUST record in Conversation and flip flag to true
    {:push, {:text, ack_b2_raw}, _sock_state} =
      StationSocket.handle_in({out_b, opcode: :text}, sock_state)

    assert %{"type" => "channel_outbound_ack", "id" => "out_recover_1", "ok" => true} =
             Jason.decode!(ack_b2_raw)

    refute_received {:slack_idem_post, _, _}
    assert FlakyConversationServer.call_count() == 2

    assert {:ok, %{"status" => "delivered", "conversation_recorded" => true}} =
             SalixStore.CasRecord.get(receipt_key)

    {:ok, router_conv} = RouterConversationInput.ensure(project.salix_group_id)

    {:ok, msgs} =
      SalixIM.Conversations.list_group_conversation_messages(
        project.salix_group_id,
        router_conv["conversation_id"]
      )

    agent_texts =
      msgs
      |> Enum.filter(&(&1["actor_type"] == "agent"))
      |> Enum.map(fn m -> get_in(m, ["content", Access.at(0), "text"]) end)

    assert Enum.count(agent_texts, &(&1 == "reply once")) == 1
    assert Enum.count(agent_texts, &(&1 == "reply two-phase")) == 1
  end

  test "Slack 429 retry_after, delivered-receipt write failure verify recovery, and 503 ambiguous recovery",
       %{org: org, project: project, router_agent: router_agent} do
    prev_receipt_store = SystemsRuntime.get_env(:comma_web, :cmft_outbound_receipt_store)

    prev_slack_retry_budget =
      SystemsRuntime.get_env(:salix_im, :slack_tool_rate_limit_retry_budget_ms)

    flaky_receipt_pid = FlakyReceiptStore.start_fail_delivered_once()

    SystemsRuntime.put_env(:salix_im, :slack_tool_rate_limit_retry_budget_ms, 0)

    {:ok, slack_state} =
      Elixir.Agent.start_link(fn ->
        %{
          mode: :ok,
          post_attempts: 0,
          accepted_posts: 0,
          verify_calls: 0,
          thread_messages: []
        }
      end)

    on_exit(fn ->
      restore_env(:comma_web, :cmft_outbound_receipt_store, prev_receipt_store)
      restore_env(:salix_im, :slack_tool_rate_limit_retry_budget_ms, prev_slack_retry_budget)
      SystemsRuntime.delete_env(:comma_web, :cmft_flaky_receipt_pid)
      stop_if_alive(flaky_receipt_pid)
      stop_if_alive(slack_state)
    end)

    {_station, sock_state} = setup_cmft_station!(project, "slack-r4-acct")

    connect_id = "sl_r4_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _} =
      SalixStore.CasRecord.create(
        SalixStore.Keys.ctl_im_connect(project.salix_group_id, connect_id),
        %{
          "tenant_id" => org.salix_tenant_id,
          "group_id" => project.salix_group_id,
          "connect_id" => connect_id,
          "provider" => "slack",
          "workspace_id" => "T_R4",
          "workspace_name" => "CMFT R4",
          "bot_token" => "xoxb-cmft-r4",
          "granted_bot_scopes" => ["chat:write", "channels:history"],
          "oauth_completed_at" => now_ms,
          "created_at" => now_ms,
          "updated_at" => now_ms
        }
      )

    Req.Test.stub(:cmft_slack_r4_stub, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      form = URI.decode_query(raw_body)

      case conn.request_path do
        "/api/chat.postMessage" ->
          metadata =
            case form["metadata"] do
              raw when is_binary(raw) and raw != "" -> Jason.decode!(raw)
              _ -> nil
            end

          {mode, attempt} =
            Elixir.Agent.get_and_update(slack_state, fn s ->
              next_attempt = s.post_attempts + 1
              {{s.mode, next_attempt}, %{s | post_attempts: next_attempt}}
            end)

          case mode do
            :rate_limit_once ->
              Elixir.Agent.update(slack_state, &%{&1 | mode: :ok})

              conn
              |> Plug.Conn.put_resp_header("retry-after", "1")
              |> Plug.Conn.put_status(429)
              |> Req.Test.json(%{"ok" => false, "error" => "ratelimited"})

            :error_503_not_landed ->
              Elixir.Agent.update(slack_state, &%{&1 | mode: :ok})

              conn
              |> Plug.Conn.put_status(503)
              |> Req.Test.json(%{"ok" => false, "error" => "service_unavailable"})

            :error_503_landed ->
              ts = "1700020000.000#{attempt}"

              msg = %{
                "ts" => ts,
                "thread_ts" => form["thread_ts"],
                "text" => form["text"],
                "metadata" => metadata
              }

              Elixir.Agent.update(slack_state, fn s ->
                %{
                  s
                  | mode: :ok,
                    accepted_posts: s.accepted_posts + 1,
                    thread_messages: s.thread_messages ++ [msg]
                }
              end)

              conn
              |> Plug.Conn.put_status(503)
              |> Req.Test.json(%{"ok" => false, "error" => "service_unavailable"})

            :ok ->
              ts = "1700020000.000#{attempt}"

              msg = %{
                "ts" => ts,
                "thread_ts" => form["thread_ts"],
                "text" => form["text"],
                "metadata" => metadata
              }

              Elixir.Agent.update(slack_state, fn s ->
                %{
                  s
                  | accepted_posts: s.accepted_posts + 1,
                    thread_messages: s.thread_messages ++ [msg]
                }
              end)

              Req.Test.json(conn, %{
                "ok" => true,
                "channel" => form["channel"],
                "ts" => ts
              })
          end

        "/api/conversations.replies" ->
          messages =
            Elixir.Agent.get_and_update(slack_state, fn s ->
              {s.thread_messages, %{s | verify_calls: s.verify_calls + 1}}
            end)

          Req.Test.json(conn, %{"ok" => true, "messages" => messages})
      end
    end)

    Req.Test.set_req_test_to_shared()

    SystemsRuntime.put_env(:salix_im, :slack_req_options,
      plug: {Req.Test, :cmft_slack_r4_stub},
      retry: false
    )

    {:ok, router_record} = SalixAgent.AgentControl.get_record(router_agent.salix_agent_id)
    {:ok, router_session_id} = SalixStore.RuntimeIds.persisted_router_session_id(router_record)

    meta = %{
      "provider" => "slack",
      "connect_id" => connect_id,
      "channel_id" => "C_R4",
      "thread_ts" => "1700009000.000100",
      "message_ts" => "1700009000.000100",
      "user_id" => "U_LIN"
    }

    {:ok, _} =
      RouterConversationInput.append_provider_input(
        project.salix_group_id,
        "slack_r4_src_1",
        %{
          content: "r4 slack reliability check",
          session_id: router_session_id,
          trusted_origin: %{
            "provider" => "slack",
            "agent_group_id" => project.salix_group_id,
            "source_message_id" => "slack_r4_src_1",
            "provider_context" => meta
          }
        },
        meta
      )

    {sock_state, frame} = accept_inbound_frame!(sock_state)

    # (a) Slack 429 Retry-After: 1 -> retryable: true, replay sends directly and succeeds once
    Elixir.Agent.update(slack_state, &%{&1 | mode: :rate_limit_once})

    out_429 =
      Jason.encode!(%{
        "type" => "channel_outbound",
        "id" => "out_r4_429",
        "thread_key" => frame["thread_key"],
        "text" => "reply after 429"
      })

    {:push, {:text, ack_429_1}, sock_state} =
      StationSocket.handle_in({out_429, opcode: :text}, sock_state)

    assert %{
             "type" => "channel_outbound_ack",
             "id" => "out_r4_429",
             "ok" => false,
             "retryable" => true
           } = Jason.decode!(ack_429_1)

    key_429 =
      "cmft:outbound:" <>
        project.salix_group_id <>
        ":" <> (:crypto.hash(:sha256, "out_r4_429") |> Base.encode16(case: :lower))

    assert {:ok, %{"status" => "retry_after"}} = SalixStore.CasRecord.get(key_429)

    {:push, {:text, ack_429_2}, sock_state} =
      StationSocket.handle_in({out_429, opcode: :text}, sock_state)

    assert %{"type" => "channel_outbound_ack", "id" => "out_r4_429", "ok" => true} =
             Jason.decode!(ack_429_2)

    s_after_429 = Elixir.Agent.get(slack_state, & &1)
    assert s_after_429.accepted_posts == 1
    assert s_after_429.verify_calls == 0

    # (b) Slack HTTP 200 + local "delivered" CAS write failure -> replay uses ConversationDelivery.verify/1
    # and skips duplicate chat.postMessage (total POST attempts for this id == 1)
    Elixir.Agent.update(
      slack_state,
      &%{&1 | post_attempts: 0, accepted_posts: 0, verify_calls: 0}
    )

    SystemsRuntime.put_env(:comma_web, :cmft_outbound_receipt_store, FlakyReceiptStore)

    out_verify =
      Jason.encode!(%{
        "type" => "channel_outbound",
        "id" => "out_r4_verify",
        "thread_key" => frame["thread_key"],
        "text" => "reply delivered then cas failed"
      })

    {:push, {:text, ack_v1}, sock_state} =
      StationSocket.handle_in({out_verify, opcode: :text}, sock_state)

    assert %{
             "type" => "channel_outbound_ack",
             "id" => "out_r4_verify",
             "ok" => false,
             "retryable" => true
           } = Jason.decode!(ack_v1)

    key_verify =
      "cmft:outbound:" <>
        project.salix_group_id <>
        ":" <> (:crypto.hash(:sha256, "out_r4_verify") |> Base.encode16(case: :lower))

    assert {:ok, %{"status" => "pending"}} = SalixStore.CasRecord.get(key_verify)
    assert Elixir.Agent.get(slack_state, & &1.post_attempts) == 1

    {:push, {:text, ack_v2}, sock_state} =
      StationSocket.handle_in({out_verify, opcode: :text}, sock_state)

    assert %{"type" => "channel_outbound_ack", "id" => "out_r4_verify", "ok" => true} =
             Jason.decode!(ack_v2)

    s_after_verify = Elixir.Agent.get(slack_state, & &1)
    assert s_after_verify.post_attempts == 1
    assert s_after_verify.accepted_posts == 1
    assert s_after_verify.verify_calls == 1

    assert {:ok, %{"status" => "delivered", "conversation_recorded" => true}} =
             SalixStore.CasRecord.get(key_verify)

    SystemsRuntime.delete_env(:comma_web, :cmft_outbound_receipt_store)

    # (c1) Slack 503 {:ambiguous, _} where message did NOT land -> retryable: true, verify :missing -> resends once
    Elixir.Agent.update(slack_state, fn s ->
      %{s | mode: :error_503_not_landed, post_attempts: 0, accepted_posts: 0, verify_calls: 0}
    end)

    out_503_miss =
      Jason.encode!(%{
        "type" => "channel_outbound",
        "id" => "out_r4_503_miss",
        "thread_key" => frame["thread_key"],
        "text" => "reply after 503 missing"
      })

    {:push, {:text, ack_503m_1}, sock_state} =
      StationSocket.handle_in({out_503_miss, opcode: :text}, sock_state)

    assert %{
             "type" => "channel_outbound_ack",
             "id" => "out_r4_503_miss",
             "ok" => false,
             "retryable" => true
           } = Jason.decode!(ack_503m_1)

    {:push, {:text, ack_503m_2}, sock_state} =
      StationSocket.handle_in({out_503_miss, opcode: :text}, sock_state)

    assert %{"type" => "channel_outbound_ack", "id" => "out_r4_503_miss", "ok" => true} =
             Jason.decode!(ack_503m_2)

    s_after_503m = Elixir.Agent.get(slack_state, & &1)
    assert s_after_503m.verify_calls == 1
    assert s_after_503m.post_attempts == 2
    assert s_after_503m.accepted_posts == 1

    # (c2) Slack 503 {:ambiguous, _} where message DID land -> retryable: true, verify :ok -> ZERO second POST
    Elixir.Agent.update(slack_state, fn s ->
      %{s | mode: :error_503_landed, post_attempts: 0, accepted_posts: 0, verify_calls: 0}
    end)

    out_503_hit =
      Jason.encode!(%{
        "type" => "channel_outbound",
        "id" => "out_r4_503_hit",
        "thread_key" => frame["thread_key"],
        "text" => "reply after 503 landed"
      })

    {:push, {:text, ack_503h_1}, sock_state} =
      StationSocket.handle_in({out_503_hit, opcode: :text}, sock_state)

    assert %{
             "type" => "channel_outbound_ack",
             "id" => "out_r4_503_hit",
             "ok" => false,
             "retryable" => true
           } = Jason.decode!(ack_503h_1)

    {:push, {:text, ack_503h_2}, _sock_state} =
      StationSocket.handle_in({out_503_hit, opcode: :text}, sock_state)

    assert %{"type" => "channel_outbound_ack", "id" => "out_r4_503_hit", "ok" => true} =
             Jason.decode!(ack_503h_2)

    s_after_503h = Elixir.Agent.get(slack_state, & &1)
    assert s_after_503h.verify_calls == 1
    assert s_after_503h.post_attempts == 1
    assert s_after_503h.accepted_posts == 1

    {:ok, router_conv} = RouterConversationInput.ensure(project.salix_group_id)

    {:ok, msgs} =
      SalixIM.Conversations.list_group_conversation_messages(
        project.salix_group_id,
        router_conv["conversation_id"]
      )

    agent_texts =
      msgs
      |> Enum.filter(&(&1["actor_type"] == "agent"))
      |> Enum.map(fn m -> get_in(m, ["content", Access.at(0), "text"]) end)

    assert Enum.count(agent_texts, &(&1 == "reply after 429")) == 1
    assert Enum.count(agent_texts, &(&1 == "reply delivered then cas failed")) == 1
    assert Enum.count(agent_texts, &(&1 == "reply after 503 missing")) == 1
    assert Enum.count(agent_texts, &(&1 == "reply after 503 landed")) == 1
  end

  test "CmftControl slow BFT query (10s sleep) returns :cloud for non-cmft Router within 500ms without invalidating cache" do
    prev_fetcher = SystemsRuntime.get_env(:comma_core, :cmft_active_groups_fetcher)
    prev_hot_timeout = SystemsRuntime.get_env(:comma_core, :cmft_hot_path_rpc_timeout_ms)
    test_pid = SystemsRuntime.Proc.self()

    SystemsRuntime.put_env(:comma_core, :cmft_hot_path_rpc_timeout_ms, 300)

    SystemsRuntime.put_env(:comma_core, :cmft_active_groups_fetcher, fn ->
      SystemsRuntime.Proc.send(test_pid, {:slow_bft_fetch_started, SystemsRuntime.Proc.self()})
      SystemsClock.sleep(10_000)
      {:ok, MapSet.new()}
    end)

    on_exit(fn ->
      restore_env(:comma_core, :cmft_active_groups_fetcher, prev_fetcher)
      restore_env(:comma_core, :cmft_hot_path_rpc_timeout_ms, prev_hot_timeout)
      Cache.reset_all()
    end)

    Cache.invalidate()

    t0 = SystemsClock.monotonic_time(:millisecond)
    assert {:ok, :cloud} = CmftControl.resolve_cmft_project("grp1_personal_slow_bft")
    elapsed_ms = SystemsClock.monotonic_time(:millisecond) - t0
    assert elapsed_ms <= 500

    assert_received {:slow_bft_fetch_started, _worker_pid}

    # During backoff window, subsequent non-cmft lookup returns immediately (<50ms) with zero new fetch
    t1 = SystemsClock.monotonic_time(:millisecond)
    assert {:ok, :cloud} = CmftControl.resolve_cmft_project("grp1_personal_slow_bft_2")
    assert SystemsClock.monotonic_time(:millisecond) - t1 <= 50
    refute_received {:slow_bft_fetch_started, _}
  end

  test "CmftControl stale refresh snapshot never overwrites an intervening apply_mode_change",
       %{project: project} do
    prev_fetcher = SystemsRuntime.get_env(:comma_core, :cmft_active_groups_fetcher)
    prev_hot_timeout = SystemsRuntime.get_env(:comma_core, :cmft_hot_path_rpc_timeout_ms)
    test_pid = SystemsRuntime.Proc.self()
    {:ok, counter} = Elixir.Agent.start_link(fn -> 0 end)

    SystemsRuntime.put_env(:comma_core, :cmft_hot_path_rpc_timeout_ms, 2_000)

    SystemsRuntime.put_env(:comma_core, :cmft_active_groups_fetcher, fn ->
      seq = Elixir.Agent.get_and_update(counter, fn n -> {n + 1, n + 1} end)

      SystemsRuntime.Proc.send(
        test_pid,
        {:controlled_fetch_started, seq, SystemsRuntime.Proc.self()}
      )

      SystemsRuntime.Proc.receive do
        {:release_fetch, snapshot} -> snapshot
      end
    end)

    on_exit(fn ->
      restore_env(:comma_core, :cmft_active_groups_fetcher, prev_fetcher)
      restore_env(:comma_core, :cmft_hot_path_rpc_timeout_ms, prev_hot_timeout)
      Cache.reset_all()
      stop_if_alive(counter)
    end)

    # Prime ETS with an already-expired cloud snapshot so :cmft_groups exists before refresh
    now = SystemsClock.monotonic_time(:millisecond)
    Cache.put_groups(now - 1, MapSet.new())

    # Start refresh #1 (captures started_gen before mode change)
    refresh_task =
      Task.async(fn -> CmftControl.resolve_cmft_project("grp1_personal_unrelated") end)

    worker1 =
      SystemsRuntime.Proc.receive do
        {:controlled_fetch_started, 1, pid} -> pid
      end

    # Switch project to cmft while refresh #1 is still in flight -> increments gen and updates ETS
    {:ok, _} = Cmft.set_execution_mode(project.id, "cmft", force: true)
    assert Cache.last_known_member?(project.salix_group_id)

    # Now release stale snapshot #1 (does NOT contain project.salix_group_id)
    SystemsRuntime.Proc.send(worker1, {:release_fetch, {:ok, MapSet.new()}})

    # Cache must discard stale snapshot #1 and immediately schedule refresh #2
    worker2 =
      SystemsRuntime.Proc.receive do
        {:controlled_fetch_started, 2, pid} -> pid
      end

    # Even BEFORE refresh #2 completes, stale snapshot #1 did NOT overwrite project back to cloud!
    assert Cache.last_known_member?(project.salix_group_id)

    assert [{:cmft_groups, _exp, ets_groups}] = :ets.lookup(:cmft_control_cache, :cmft_groups)
    assert MapSet.member?(ets_groups, project.salix_group_id)

    # Complete refresh #2 with authoritative snapshot containing project.salix_group_id
    SystemsRuntime.Proc.send(
      worker2,
      {:release_fetch, {:ok, MapSet.new([project.salix_group_id])}}
    )

    assert {:ok, :cloud} = Task.await(refresh_task, :infinity)
    assert Cache.last_known_member?(project.salix_group_id)
    assert {:ok, {:cmft, ctx2}} = CmftControl.resolve_cmft_project(project.salix_group_id)
    assert ctx2.project_id == project.id
  end

  defmodule StubRedeliveryClient do
    def redeliver_group_conversation_agent_message(group_id, conversation_id, attrs) do
      if pid = SystemsRuntime.get_env(:comma_web, :cmft_redelivery_test_pid) do
        send(pid, {:cmft_redeliver, group_id, conversation_id, attrs})
      end

      case SystemsRuntime.get_env(:comma_web, :cmft_redelivery_test_result, {:ok, %{}}) do
        :raise -> raise "simulated redelivery failure"
        other -> other
      end
    end
  end

  defp redelivery_context(project, router, label) do
    {station, socket} = setup_cmft_station!(project, label)
    {:ok, _} = Cmft.set_execution_mode(project.id, "cmft", force: true)
    Cache.reset_all()

    row = SalixStore.Repo.get!(SalixStore.Stations.Station, station.id)
    reporter = {:station, station.id, DateTime.to_unix(row.enrolled_at, :microsecond)}
    prev_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    prev_pid = SystemsRuntime.get_env(:comma_web, :cmft_redelivery_test_pid)
    prev_res = SystemsRuntime.get_env(:comma_web, :cmft_redelivery_test_result)

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, StubRedeliveryClient)
    SystemsRuntime.put_env(:comma_web, :cmft_redelivery_test_pid, self())

    SystemsRuntime.put_env(
      :comma_web,
      :cmft_redelivery_test_result,
      {:ok, %{"delivery_status" => "queued"}}
    )

    on_exit(fn ->
      restore_env(:bridge_for_teams_core, :salix_client, prev_client)
      restore_env(:comma_web, :cmft_redelivery_test_pid, prev_pid)
      restore_env(:comma_web, :cmft_redelivery_test_result, prev_res)
    end)

    {:ok, agent_rec} = SalixAgent.AgentControl.get_record(router.salix_agent_id)
    {:ok, session_id} = SalixStore.RuntimeIds.persisted_router_session_id(agent_rec)
    group_id = project.salix_group_id

    {station, socket, reporter, session_id, group_id}
  end

  defp next_redelivery do
    SystemsRuntime.Proc.receive do
      {:cmft_redeliver, group, conversation, attrs} -> {group, conversation, attrs}
    end
  end

  test "idle confirms inputs without a tool call and leaves unconfirmed inputs for the next idle",
       %{project: project, router_agent: router} do
    {_, _, reporter, session_id, group_id} = redelivery_context(project, router, "acct-idle")

    for source <- ["late", "confirmed"] do
      origin = %{
        "provider" => "slack",
        "agent_group_id" => group_id,
        "source_actor_type" => "provider_user",
        "source_message_id" => source,
        "provider_context" => %{"connect_id" => "sl_1", "channel_id" => "C1", "thread_ts" => "T1"}
      }

      entry = SalixAgent.InternalSession.source_entry(origin, source)

      assert :ok =
               SalixAgent.ExternalTurnSources.owe(
                 router.salix_agent_id,
                 session_id,
                 source,
                 entry,
                 %{
                   group_id: group_id,
                   conversation_id: "cnv1_router",
                   message_id: source,
                   participant_id: "ptp1_router"
                 }
               )
    end

    idle = %{
      "thread_key" => "cmft:router:" <> project.id,
      "status" => "idle",
      "project_id" => project.id
    }

    # Only the first 50 distinct nonblank IDs count. The 51st waits one turn.
    ids =
      [nil, " ", " first ", "first"] ++ Enum.map(2..49, &to_string/1) ++ [" confirmed ", "late"]

    assert :ok =
             CommaWeb.CmftRuntimeEvents.draft(
               reporter,
               Map.put(idle, "source_message_ids", ids)
             )

    assert {^group_id, "cnv1_router", %{"message_id" => "confirmed"}} = next_redelivery()
    assert :ok = CommaWeb.CmftRuntimeEvents.draft(reporter, idle)
    assert {^group_id, "cnv1_router", %{"message_id" => "late"}} = next_redelivery()
  end

  test "CmftRuntimeEvents.draft on idle redelivers unsettled inputs once, survives errors, and skips cft_req threads",
       %{project: project, router_agent: router} do
    {station, socket, reporter, session_id, group_id} =
      redelivery_context(project, router, "acct-unsettled")

    source_x = "im_provider:slack:sl_1:C1:T1:1700000100.000100"

    origin_x = %{
      "provider" => "slack",
      "agent_group_id" => group_id,
      "source_actor_type" => "provider_user",
      "source_message_id" => source_x,
      "provider_context" => %{"connect_id" => "sl_1", "channel_id" => "C1", "thread_ts" => "T1"}
    }

    entry = %{
      source_message_id: source_x,
      conversation_message_id: "msg1_orig_1",
      conversation_source: %{
        "conversation_id" => "cnv1_router",
        "participant_id" => "ptp1_router",
        "generation" => session_id,
        "start_seq" => 0,
        "seq" => 1
      },
      payload: %{
        session_id: session_id,
        role: "user",
        kind: "user",
        content: "check alert",
        trusted_origin: origin_x
      }
    }

    stage_task =
      Task.async(fn -> SessionDelivery.stage(router.salix_agent_id, entry, cmft_check: true) end)

    {_, frame} = accept_inbound_frame!(socket)
    assert frame["metadata"]["source_message_id"] == source_x
    assert {:ok, :committed, []} = Task.await(stage_task, :infinity)

    # StationMcp tools/call marks _meta.source_message_ids as seen.
    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx -> [] end)

    mcp_conn =
      mcp_req(station, %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{
          "name" => "cft_tool_search",
          "arguments" => %{"query" => "slack"},
          "_meta" => %{"source_message_ids" => [source_x]}
        }
      })

    assert mcp_conn.status == 200

    # Swarm request thread (cft_req:) never triggers Router unsettled redelivery.
    assert :ok =
             CommaWeb.CmftRuntimeEvents.draft(
               reporter,
               %{
                 "thread_key" => "cft_req:srq_123",
                 "status" => "idle",
                 "project_id" => project.id
               }
             )

    # A Router idle would already have cleared the active input, even if
    # the asynchronous redelivery has not reached our mailbox yet.
    assert source_x in SalixAgent.ExternalTurnSources.list(router.salix_agent_id, session_id)

    # Router idle draft triggers deterministic redelivery once.
    assert :ok =
             CommaWeb.CmftRuntimeEvents.draft(
               reporter,
               %{
                 "thread_key" => "cmft:router:" <> project.id,
                 "status" => "idle",
                 "project_id" => project.id
               }
             )

    expected_req_id = "external-turn-unsettled:" <> source_x

    assert {^group_id, "cnv1_router",
            %{
              "participant_id" => "ptp1_router",
              "message_id" => "msg1_orig_1",
              "request_id" => ^expected_req_id
            }} = next_redelivery()

    # Redelivery failure is swallowed; draft/2 still returns :ok.
    source_err = "im_provider:slack:sl_1:C1:T2:1700000101.000100"
    origin_err = Map.put(origin_x, "source_message_id", source_err)
    entry_err = SalixAgent.InternalSession.source_entry(origin_err, source_err)

    assert :ok =
             SalixAgent.ExternalTurnSources.owe(
               router.salix_agent_id,
               session_id,
               source_err,
               entry_err,
               %{
                 group_id: group_id,
                 conversation_id: "cnv1_router",
                 message_id: "msg1_orig_2",
                 participant_id: "ptp1_router"
               }
             )

    assert :ok =
             SalixAgent.ExternalTurnSources.seen(router.salix_agent_id, session_id, [source_err])

    SystemsRuntime.put_env(:comma_web, :cmft_redelivery_test_result, :raise)

    assert :ok =
             CommaWeb.CmftRuntimeEvents.draft(
               reporter,
               %{
                 "thread_key" => "cmft:router:" <> project.id,
                 "status" => "idle",
                 "project_id" => project.id
               }
             )

    assert {^group_id, "cnv1_router", %{"message_id" => "msg1_orig_2"}} = next_redelivery()
  end

  test "redelivered frame signs its own :redelivery: source_message_id and passes task provenance check",
       %{project: project, router_agent: router} do
    {_station, sock_state} = setup_cmft_station!(project, "acct-redelivery-prov")
    {:ok, _} = Cmft.set_execution_mode(project.id, "cmft", force: true)
    Cache.reset_all()

    {:ok, agent_rec} = SalixAgent.AgentControl.get_record(router.salix_agent_id)
    {:ok, session_id} = SalixStore.RuntimeIds.persisted_router_session_id(agent_rec)
    group_id = project.salix_group_id

    orig_source = "im_provider:slack:sl_1:C1:T1:1700000200.000100"
    redelivery_source = orig_source <> ":redelivery:abcdef1234"

    origin = %{
      "provider" => "slack",
      "agent_group_id" => group_id,
      "source_actor_type" => "provider_user",
      "source_message_id" => orig_source,
      "source_text" => "please investigate",
      "principal_ref" => %{
        "version" => 1,
        "kind" => "connected",
        "provider" => "slack",
        "subject_id" => "U_LIN",
        "group_id" => group_id,
        "connect_id" => "sl_1"
      },
      "provider_context" => %{"connect_id" => "sl_1", "channel_id" => "C1", "thread_ts" => "T1"}
    }

    entry = %{
      source_message_id: redelivery_source,
      conversation_message_id: "msg1_orig_prov",
      conversation_source: %{
        "conversation_id" => "cnv1_router",
        "participant_id" => "ptp1_router",
        "generation" => session_id,
        "start_seq" => 0,
        "seq" => 2
      },
      payload: %{
        session_id: session_id,
        kind: "user",
        role: "user",
        content: "please investigate",
        trusted_origin: origin
      }
    }

    stage_task =
      Task.async(fn ->
        SessionDelivery.stage(router.salix_agent_id, entry, cmft_check: true)
      end)

    {_sock_state, frame} = accept_inbound_frame!(sock_state)
    assert {:ok, :committed, []} = Task.await(stage_task, :infinity)

    token = get_in(frame, ["session_mcp", "cft", "headers", "x-cmft-session-token"])
    assert is_binary(token)
    assert {:ok, claims} = CommaWeb.CmftMcpToken.verify(token)
    assert claims.source_message_ids == [redelivery_source]

    assert claims.origin["source_message_id"] == orig_source

    assert :ok =
             SalixAgent.ExternalTurnSources.seen(
               router.salix_agent_id,
               session_id,
               claims.source_message_ids
             )

    # A confirmed redelivery must not be owed again.
    assert {:ok, %{"status" => "idle", "unsettled" => []}} =
             SalixAgent.AgentActor.external_activity(
               router.salix_agent_id,
               session_id,
               "idle",
               nil
             )

    # Named task.create using the redelivery source passes ToolCallProvenance validation.
    assert {:ok, origins, _} =
             SalixAgent.ExternalToolCall.resolve_origins(
               router.salix_agent_id,
               session_id,
               claims.source_message_ids,
               %{redelivery_source => claims.origin}
             )

    redelivery_origin = Map.fetch!(origins, redelivery_source)

    ctx = %{
      group_id: group_id,
      source_message_ids: [redelivery_source],
      trusted_origins: [redelivery_origin],
      requester_source_message_ids: [redelivery_source],
      acting: SalixAgent.ToolCallProvenance.activation_acting([redelivery_origin])
    }

    assert {:ok, bound_ctx} =
             SalixAgent.ToolCallProvenance.select(
               %{
                 name: "im_api.internal.task.create",
                 args: %{"source_message_id" => redelivery_source, "content" => "Investigate"}
               },
               ctx
             )

    assert SalixStore.ActingPerson.source_message_id(bound_ctx) == redelivery_source
  end

  # ── Helpers ────────────────────────────────────────────────────────────

  defp setup_cmft_station!(project, acct_label) do
    {:ok, sbx} = Cmft.create_sandbox(project.id, %{"cloud_origin" => @origin})
    assert_received {:l4es_create, _, _, l4es_opts}
    station = gen_station()
    enroll_token = l4es_opts[:secrets]["CMFT_ENROLL_TOKEN"]
    sig = sign(station, Signature.enroll_message(@origin, enroll_token, station.id))

    assert {:ok, _} =
             Stations.enroll(
               %{
                 "token" => enroll_token,
                 "station" => station.id,
                 "signature" => sig,
                 "version" => "0.2.0"
               },
               @origin
             )

    {:ok, pool} = Cmft.create_pool(%{"name" => "Pool #{acct_label}", "provider" => "anthropic"})

    {:ok, _acct} =
      Cmft.add_account(pool["id"], %{
        "label" => acct_label,
        "auth_kind" => "api_key",
        "credential" => "sk-ant-" <> acct_label,
        "sandbox_id" => sbx["id"]
      })

    {:ok, _} = Cmft.set_execution_mode(project.id, "cmft", force: true)

    {:push, _init_frames, sock_state} =
      StationSocket.init(%{station_id: station.id, version: "0.2.0", origin: @origin})

    {station, sock_state}
  end

  defp accept_inbound_frame!(sock_state) do
    {ref, pid, frame} =
      SystemsRuntime.Proc.receive do
        {:comma_station_channel_inbound, r, p, f} -> {r, p, f}
      end

    mon = SystemsRuntime.Proc.monitor(pid)

    {:push, {:text, _}, sock_state} =
      StationSocket.handle_info({:comma_station_channel_inbound, ref, pid, frame}, sock_state)

    {:ok, sock_state} =
      StationSocket.handle_in(
        {Jason.encode!(%{"type" => "channel_inbound_ack", "id" => frame["id"], "ok" => true}),
         opcode: :text},
        sock_state
      )

    # Wait for ChannelBridge's dispatch task to finish `record_target/3` after
    # receiving our ack before the test sends `channel_outbound` on this thread.
    SystemsRuntime.Proc.receive do
      {:DOWN, ^mon, :process, ^pid, _reason} -> :ok
    end

    {sock_state, frame}
  end

  defp cleanup_cmft_salix_store do
    tenant_id = SalixStore.Ids.cmft_pool_tenant_id()

    SalixStore.Repo.delete_all(
      from(a in "subscription_accounts", where: a.tenant_id == ^tenant_id)
    )

    SalixStore.Repo.delete_all(from(c in "tenant_configs", where: c.tenant_id == ^tenant_id))
  rescue
    _ -> :ok
  end

  defp admin_req(method, path, body \\ nil) do
    raw = if body, do: Jason.encode!(body), else: ""

    conn(method, path, raw)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer test-cmft-ops-token")
    |> Router.call(Router.init([]))
  end

  defp mcp_req(station, payload) do
    raw = Jason.encode!(payload)
    ts = Integer.to_string(SystemsClock.system_time(:second))
    msg = Signature.request_message("comma-station-mcp-v1", @origin, station.id, ts, raw)
    sig = sign(station, msg)

    conn(:post, "/v1/comma/stations/mcp", raw)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-comma-station-station", station.id)
    |> put_req_header("x-comma-station-ts", ts)
    |> put_req_header("x-comma-station-signature", sig)
    |> Router.call(Router.init([]))
  end

  defp gen_station do
    {pub, priv} = SystemsRuntime.Proc.generate_key(:eddsa, :ed25519)
    %{id: Base.encode16(pub, case: :lower), pub: pub, priv: priv}
  end

  defp sign(%{priv: priv}, msg) do
    SystemsRuntime.Proc.sign(:eddsa, :none, msg, [priv, :ed25519]) |> Base.encode16(case: :lower)
  end

  defp insert_org!(slug) do
    {:ok, %{"tenant_id" => tenant_id}} = Salix.Control.Tenants.create(%{"name" => "Org #{slug}"})

    %Organization{}
    |> Organization.changeset(%{
      name: "Org #{slug}",
      slug: "#{slug}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      status: "active",
      billing_account_id: SystemsRuntime.Proc.uuid(),
      salix_tenant_id: tenant_id
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp insert_project!(org, slug) do
    {:ok, %{"group_id" => group_id}} =
      Salix.Control.Groups.create(%{"name" => "Swarm #{slug}"}, org.salix_tenant_id)

    %Project{}
    |> Project.changeset(%{
      org_id: org.id,
      name: "Swarm #{slug}",
      slug: "#{slug}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      status: "active",
      salix_group_id: group_id
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp insert_router_agent!(org, project) do
    {:ok, %{"agent_id" => salix_agent_id}} =
      SalixAgent.AgentControl.create(
        %{"name" => "Router", "role" => "router", "group_id" => project.salix_group_id},
        org.salix_tenant_id
      )

    {:ok, _} =
      SalixStore.CasRecord.update(SalixStore.Keys.ctl_group(project.salix_group_id), fn group ->
        Map.put(group, "router_agent_id", salix_agent_id)
      end)

    %Agent{}
    |> Agent.changeset(%{
      project_id: project.id,
      salix_agent_id: salix_agent_id,
      name: "Router",
      role: "router"
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, val), do: SystemsRuntime.put_env(app, key, val)

  defp stop_if_alive(pid) when is_pid(pid) do
    GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end
end
