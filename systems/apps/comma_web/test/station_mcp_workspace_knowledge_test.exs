defmodule CommaWeb.StationMcpWorkspaceKnowledgeTest do
  use SystemsClock.Case, async: false
  import Plug.Conn
  import Plug.Test

  alias BridgeForTeams.Cmft
  alias BridgeForTeams.Schema.{Agent, Organization, Project}
  alias Comma.Ports.CmftControl.Cache
  alias Comma.Stations
  alias Comma.Stations.Signature
  alias CommaWeb.{CmftMcpToken, Router}

  @origin "https://salix.example"

  defmodule FakeL4ES do
    @behaviour BridgeForTeams.Cmft.L4ESClient

    @impl true
    def create_sandbox(_group_id, name, opts) do
      if pid = SystemsRuntime.get_env(:comma_web, :station_mcp_wk_test_pid) do
        send(pid, {:l4es_create, opts})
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

  @envs [
    {:bridge_for_teams_core, :cmft_l4es_client},
    {:comma_core, :stations},
    {:salix_store, :stations},
    {:salix_agent, :subscription_storage_key},
    {:comma_web, :station_mcp_executor},
    {:comma_web, :station_mcp_tools_fn},
    {:comma_web, :station_mcp_wk_test_pid}
  ]

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    SalixStore.Repo.query!("TRUNCATE triage_context_entries")
    saved = Map.new(@envs, fn {app, key} -> {{app, key}, SystemsRuntime.get_env(app, key)} end)

    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, FakeL4ES)
    SystemsRuntime.delete_env(:comma_web, :station_mcp_executor)
    SystemsRuntime.delete_env(:comma_web, :station_mcp_tools_fn)
    SystemsRuntime.put_env(:comma_web, :station_mcp_wk_test_pid, self())

    SystemsRuntime.put_env(
      :salix_agent,
      :subscription_storage_key,
      SystemsRuntime.Proc.random_bytes(32)
    )

    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)
    SystemsRuntime.put_env(:salix_store, :stations, kek: SystemsRuntime.Proc.random_bytes(32))

    SystemsRuntime.put_env(:comma_core, :stations,
      origin: @origin,
      relay_urls: ["https://relay.salix.example"],
      gateway_keys: [String.duplicate("ef", 32)]
    )

    Cache.reset_all()
    SalixAgent.TestSupport.stop_all_agents()

    org = insert_org!("cft-wk")
    project = insert_project!(org, "swarm-wk")
    router = insert_router_agent!(org, project)
    agent_id = router.salix_agent_id
    session_id = router_session!(agent_id)
    station = setup_cmft_station!(project)

    allowed_key = SalixAgent.Principal.encode!({:provider_user, "imc1_wk", "u_writer"})

    {:ok, _} =
      SalixStore.CasRecord.update(SalixStore.Keys.ctl_group(project.salix_group_id), fn group ->
        Map.put(group, "memory_writers", %{"restricted" => true, "writers" => [allowed_key]})
      end)

    on_exit(fn ->
      Enum.each(saved, fn
        {{app, key}, nil} -> SystemsRuntime.delete_env(app, key)
        {{app, key}, value} -> SystemsRuntime.put_env(app, key, value)
      end)

      SalixAgent.TestSupport.stop_all_agents()
      Cache.reset_all()
      BridgeForTeams.Repo.delete(org)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
    end)

    %{
      org: org,
      project: project,
      router: router,
      agent_id: agent_id,
      session_id: session_id,
      station: station
    }
  end

  test "CMFT Router StationMcp exposes workspace knowledge tools and enforces memory_writers",
       ctx do
    unauth_origin = %{
      "provider" => "slack",
      "principal_ref" => %{"connect_id" => "imc1_wk", "subject_id" => "u_stranger"},
      "source_message_id" => "src_wk_1"
    }

    writer_origin = %{
      "provider" => "slack",
      "principal_ref" => %{"connect_id" => "imc1_wk", "subject_id" => "u_writer"},
      "source_message_id" => "src_wk_2"
    }

    unauth_token = sign_token!(ctx, unauth_origin, "src_wk_1")
    writer_token = sign_token!(ctx, writer_origin, "src_wk_2")

    # 1. tools/list exposes all workspace knowledge tools
    list_resp =
      mcp_req(ctx.station, writer_token, %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/list",
        "params" => %{}
      })

    assert list_resp.status == 200
    tool_names = Jason.decode!(list_resp.resp_body)["result"]["tools"] |> Enum.map(& &1["name"])
    assert "knowledge__search" in tool_names
    assert "knowledge__record" in tool_names
    assert "knowledge__defer" in tool_names
    assert "knowledge__resolve" in tool_names

    recent_us = (SystemsClock.system_time(:millisecond) - 60_000) * 1_000

    record_args = %{
      "kind" => "decision",
      "subject" => "Incident channel",
      "value" => "Use #inc-ops",
      "sources" => [
        %{"ref" => "https://acme.slack.com/archives/C01OPS/p#{recent_us}"}
      ]
    }

    # 2. Unauthorized origin refused by memory_writers
    denied_resp =
      mcp_req(ctx.station, unauth_token, %{
        "jsonrpc" => "2.0",
        "id" => 2,
        "method" => "tools/call",
        "params" => %{"name" => "knowledge__record", "arguments" => record_args}
      })

    assert denied_resp.status == 200
    denied_result = Jason.decode!(denied_resp.resp_body)["result"]
    assert denied_result["isError"] == true
    assert Enum.any?(denied_result["content"], &(&1["text"] =~ "Memory in this workspace"))

    # 3. Authorized writer succeeds
    ok_resp =
      mcp_req(ctx.station, writer_token, %{
        "jsonrpc" => "2.0",
        "id" => 3,
        "method" => "tools/call",
        "params" => %{"name" => "knowledge__record", "arguments" => record_args}
      })

    assert ok_resp.status == 200
    ok_result = Jason.decode!(ok_resp.resp_body)["result"]
    assert ok_result["isError"] == false, "unexpected error: #{inspect(ok_result)}"
    [%{"type" => "text", "text" => recorded_json}] = ok_result["content"]
    assert %{"disposition" => "created", "state" => "active"} = Jason.decode!(recorded_json)

    # 4. knowledge__search returns the recorded entry
    search_resp =
      mcp_req(ctx.station, writer_token, %{
        "jsonrpc" => "2.0",
        "id" => 4,
        "method" => "tools/call",
        "params" => %{
          "name" => "knowledge__search",
          "arguments" => %{"query" => "Incident channel"}
        }
      })

    assert search_resp.status == 200
    search_result = Jason.decode!(search_resp.resp_body)["result"]
    assert search_result["isError"] == false
    [%{"type" => "text", "text" => search_json}] = search_result["content"]
    decoded = Jason.decode!(search_json)
    assert decoded["untrusted_data"] == true
    assert entry = Enum.find(decoded["entries"], &(&1["value"] == "Use #inc-ops"))
    assert {:ok, %DateTime{}, 0} = DateTime.from_iso8601(entry["updated_at"])

    # 5. Unauthorized origin refused on knowledge__resolve; authorized writer resolves cleanly
    resolve_args = %{
      "entry_id" => entry["entry_id"],
      "reason" => "obsolete",
      "note" => "Moved to #ops-alerts"
    }

    denied_res =
      mcp_req(ctx.station, unauth_token, %{
        "jsonrpc" => "2.0",
        "id" => 5,
        "method" => "tools/call",
        "params" => %{"name" => "knowledge__resolve", "arguments" => resolve_args}
      })

    assert denied_res.status == 200
    assert Jason.decode!(denied_res.resp_body)["result"]["isError"] == true

    ok_res =
      mcp_req(ctx.station, writer_token, %{
        "jsonrpc" => "2.0",
        "id" => 6,
        "method" => "tools/call",
        "params" => %{"name" => "knowledge__resolve", "arguments" => resolve_args}
      })

    assert ok_res.status == 200
    ok_res_body = Jason.decode!(ok_res.resp_body)["result"]
    assert ok_res_body["isError"] == false
    [%{"type" => "text", "text" => resolved_json}] = ok_res_body["content"]
    assert %{"disposition" => "resolved", "state" => "resolved"} = Jason.decode!(resolved_json)

    # 6. Only the authorized writer can defer the same due follow-up.
    now = SystemsClock.system_time(:millisecond)

    follow_up = %{
      "kind" => "follow_up",
      "subject" => "Incident report",
      "value" => "Waiting for the report",
      "sources" => record_args["sources"],
      "next_check_at" => now - 60_000
    }

    created = call_tool(ctx.station, writer_token, 7, "knowledge__record", follow_up)
    assert %{"isError" => false, "content" => [%{"text" => json}]} = created
    assert %{"entry_id" => id, "disposition" => "created"} = Jason.decode!(json)
    args = %{"entry_id" => id, "next_check_at" => now + 3_600_000}

    denied = call_tool(ctx.station, unauth_token, 8, "knowledge__defer", args)
    assert denied["isError"] == true
    assert Enum.any?(denied["content"], &(&1["text"] =~ "Memory in this workspace"))

    deferred = call_tool(ctx.station, writer_token, 9, "knowledge__defer", args)
    assert %{"isError" => false, "content" => [%{"text" => json}]} = deferred
    assert %{"disposition" => "deferred", "superseded_entry_id" => ^id} = Jason.decode!(json)
  end

  test "CMFT Worker StationMcp exposes only knowledge__search and rejects all knowledge writes",
       ctx do
    writer_origin = %{
      "provider" => "slack",
      "principal_ref" => %{"connect_id" => "imc1_wk", "subject_id" => "u_writer"},
      "source_message_id" => "src_wk_router_1"
    }

    writer_token = sign_token!(ctx, writer_origin, "src_wk_router_1")

    recent_us = (SystemsClock.system_time(:millisecond) - 60_000) * 1_000

    record_args = %{
      "kind" => "decision",
      "subject" => "Support escalation owner",
      "value" => "Escalate billing issues to Morgan",
      "sources" => [
        %{"ref" => "https://acme.slack.com/archives/C01OPS/p#{recent_us}"}
      ]
    }

    ok_resp =
      mcp_req(ctx.station, writer_token, %{
        "jsonrpc" => "2.0",
        "id" => 10,
        "method" => "tools/call",
        "params" => %{"name" => "knowledge__record", "arguments" => record_args}
      })

    assert ok_resp.status == 200
    ok_result = Jason.decode!(ok_resp.resp_body)["result"]
    assert ok_result["isError"] == false
    [%{"type" => "text", "text" => recorded_json}] = ok_result["content"]
    entry_id = Jason.decode!(recorded_json)["entry_id"]

    {:ok, %{"agent_id" => worker_agent_id}} =
      SalixAgent.AgentControl.create(
        %{"name" => "Worker", "role" => "worker", "group_id" => ctx.project.salix_group_id},
        ctx.org.salix_tenant_id
      )

    worker_session_id = SalixStore.Ids.new_session_id()

    {:ok, worker_token, _exp} =
      CmftMcpToken.sign(%{
        tenant_id: ctx.org.salix_tenant_id,
        group_id: ctx.project.salix_group_id,
        project_id: ctx.project.id,
        agent_id: worker_agent_id,
        cft_session_id: worker_session_id,
        role: "worker",
        station_id: ctx.station.id,
        origin: %{
          "provider" => "internal",
          "conversation_kind" => "agent_task",
          "conversation_id" => "cnv1_worker_task",
          "source_message_id" => "src_wk_worker_1"
        },
        source_message_ids: ["src_wk_worker_1"]
      })

    list_resp =
      mcp_req(ctx.station, worker_token, %{
        "jsonrpc" => "2.0",
        "id" => 11,
        "method" => "tools/list",
        "params" => %{}
      })

    assert list_resp.status == 200
    worker_tools = Jason.decode!(list_resp.resp_body)["result"]["tools"] |> Enum.map(& &1["name"])
    assert "knowledge__search" in worker_tools
    refute "knowledge__record" in worker_tools
    refute "knowledge__defer" in worker_tools
    refute "knowledge__resolve" in worker_tools

    search_resp =
      mcp_req(ctx.station, worker_token, %{
        "jsonrpc" => "2.0",
        "id" => 12,
        "method" => "tools/call",
        "params" => %{
          "name" => "knowledge__search",
          "arguments" => %{"query" => "Support escalation"}
        }
      })

    assert search_resp.status == 200
    search_result = Jason.decode!(search_resp.resp_body)["result"]
    assert search_result["isError"] == false
    [%{"type" => "text", "text" => search_json}] = search_result["content"]
    decoded = Jason.decode!(search_json)
    assert Enum.any?(decoded["entries"], &(&1["entry_id"] == entry_id))

    for {req_id, tool_name, args} <- [
          {13, "knowledge__record", record_args},
          {14, "knowledge__resolve", %{"entry_id" => entry_id}},
          {15, "knowledge__defer",
           %{
             "entry_id" => entry_id,
             "next_check_at" => SystemsClock.system_time(:millisecond) + 3_600_000
           }}
        ] do
      resp =
        mcp_req(ctx.station, worker_token, %{
          "jsonrpc" => "2.0",
          "id" => req_id,
          "method" => "tools/call",
          "params" => %{"name" => tool_name, "arguments" => args}
        })

      assert resp.status == 200
      assert %{"error" => %{"code" => -32_602}} = Jason.decode!(resp.resp_body)
    end
  end

  defp call_tool(station, token, id, name, args) do
    resp =
      mcp_req(station, token, %{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => "tools/call",
        "params" => %{"name" => name, "arguments" => args}
      })

    assert resp.status == 200
    Jason.decode!(resp.resp_body)["result"]
  end

  defp sign_token!(ctx, origin, source_id) do
    {:ok, token, _exp} =
      CmftMcpToken.sign(%{
        tenant_id: ctx.org.salix_tenant_id,
        group_id: ctx.project.salix_group_id,
        project_id: ctx.project.id,
        agent_id: ctx.agent_id,
        cft_session_id: ctx.session_id,
        role: "router",
        station_id: ctx.station.id,
        origin: origin,
        source_message_ids: [source_id]
      })

    token
  end

  defp mcp_req(station, token, body_map) do
    raw = Jason.encode!(body_map)
    ts = Integer.to_string(SystemsClock.system_time(:second))
    msg = Signature.request_message("comma-station-mcp-v1", @origin, station.id, ts, raw)

    conn(:post, "/v1/comma/stations/mcp", raw)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-comma-station-station", station.id)
    |> put_req_header("x-comma-station-ts", ts)
    |> put_req_header("x-comma-station-signature", sign(station, msg))
    |> put_req_header("x-cmft-session-token", token)
    |> Router.call(Router.init([]))
  end

  defp setup_cmft_station!(project) do
    {:ok, sbx} = Cmft.create_sandbox(project.id, %{"cloud_origin" => @origin})
    assert_received {:l4es_create, l4es_opts}
    enroll_token = l4es_opts[:secrets]["CMFT_ENROLL_TOKEN"]
    station = gen_station()
    sig = sign(station, Signature.enroll_message(@origin, enroll_token, station.id))

    assert {:ok, _} =
             Stations.enroll(
               %{
                 "token" => enroll_token,
                 "station" => station.id,
                 "signature" => sig,
                 "version" => "0.3.0"
               },
               @origin
             )

    {:ok, pool} =
      Cmft.create_pool(%{
        "name" => "Pool wk #{SystemsRuntime.Proc.unique_integer([:positive])}",
        "provider" => "anthropic"
      })

    {:ok, _} =
      Cmft.add_account(pool["id"], %{
        "label" => "wk",
        "auth_kind" => "api_key",
        "credential" => "sk-ant-wk",
        "sandbox_id" => sbx["id"]
      })

    {:ok, _} = Cmft.set_execution_mode(project.id, "cmft", force: true)
    station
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
      role: "router",
      status: "active"
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp router_session!(router_id) do
    {:ok, record} = SalixAgent.AgentControl.get_record(router_id)
    {:ok, session} = SalixStore.RuntimeIds.persisted_router_session_id(record)
    session
  end

  defp gen_station do
    {pub, priv} = SystemsRuntime.Proc.generate_key(:eddsa, :ed25519)
    %{id: Base.encode16(pub, case: :lower), pub: pub, priv: priv}
  end

  defp sign(%{priv: priv}, msg) do
    SystemsRuntime.Proc.sign(:eddsa, :none, msg, [priv, :ed25519]) |> Base.encode16(case: :lower)
  end
end
