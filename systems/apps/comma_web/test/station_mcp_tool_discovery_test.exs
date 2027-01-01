defmodule CommaWeb.StationMcpToolDiscoveryTest do
  use SystemsClock.Case, async: false
  import Plug.Conn
  import Plug.Test

  alias BridgeForTeams.Cmft
  alias BridgeForTeams.Schema.{Agent, Organization, Project}
  alias Comma.Ports.CmftControl.Cache
  alias Comma.Stations
  alias Comma.Stations.Signature
  alias CommaWeb.{CmftMcpToken, Router}
  alias SalixAgent.ToolDisclosure

  @origin "https://salix.example"

  defmodule FakeL4ES do
    @behaviour BridgeForTeams.Cmft.L4ESClient

    @impl true
    def create_sandbox(_group_id, name, opts) do
      if pid = SystemsRuntime.get_env(:comma_web, :station_mcp_disc_test_pid) do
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
    {:comma_web, :station_mcp_disc_test_pid}
  ]

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    saved = Map.new(@envs, fn {app, key} -> {{app, key}, SystemsRuntime.get_env(app, key)} end)

    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, FakeL4ES)
    SystemsRuntime.put_env(:comma_web, :station_mcp_disc_test_pid, self())

    SystemsRuntime.put_env(
      :salix_agent,
      :subscription_storage_key,
      SystemsRuntime.Proc.random_bytes(32)
    )

    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)
    SystemsRuntime.put_env(:salix_store, :stations, kek: SystemsRuntime.Proc.random_bytes(32))

    SystemsRuntime.put_env(:comma_core, :stations,
      origin: @origin,
      relay_urls: ["https://relay.comma.test"],
      gateway_keys: [String.duplicate("cd", 32)]
    )

    Cache.reset_all()

    org = insert_org!("mcp-disc")
    project = insert_project!(org, "swarm-disc")
    router = insert_router_agent!(org, project)
    station = setup_cmft_station!(project)
    token = issue_token!(org, project, router, station)

    on_exit(fn ->
      Enum.each(saved, fn
        {{app, key}, nil} -> SystemsRuntime.delete_env(app, key)
        {{app, key}, value} -> SystemsRuntime.put_env(app, key, value)
      end)

      Cache.reset_all()
      BridgeForTeams.Repo.delete(org)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
    end)

    {:ok, org: org, project: project, router: router, station: station, token: token}
  end

  test "45-slot budget prioritizes core base tools and visible IM read tools without crowding out base tools or bypassing hidden/revoked authorization",
       %{org: org, project: project, router: router, station: station, token: token} do
    internal_im = ~w(
      im_api.internal.send_message
      im_api.internal.read_conversation
      im_api.internal.update_conversation
      im_api.internal.search_conversations
      im_api.internal.task.create
      im_api.internal.task.update
      im_api.internal.task.list
    )

    slack_im = ~w(
      im_api.slack.reply_message
      im_api.slack.add_reaction
      im_api.slack.search
      im_api.slack.get_channel_history
      im_api.slack.get_thread_replies
      im_api.slack.list_channels
      im_api.slack.get_user_info
      im_api.slack.message_search
    )

    feishu_im = ~w(
      im_api.feishu.reply_text
      im_api.feishu.send_text
      im_api.feishu.search_messages
      im_api.feishu.get_chat_history
      im_api.feishu.get_thread_replies
      im_api.feishu.list_chats
      im_api.feishu.get_user
    )

    lark_im = ~w(
      im_api.lark.send_message
      im_api.lark.search_messages
      im_api.lark.get_chat_history
      im_api.lark.get_thread_replies
      im_api.lark.list_chats
      im_api.lark.get_user
    )

    hidden_im = ~w(
      im_api.slack.post_message
      im_api.slack.delete_message
      im_api.feishu.delete_message
      im_api.lark.delete_message
    )

    base_ctx =
      SalixAgent.TestSupport.with_plugin_projection(%{
        runtime_kind: :external,
        tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        agent_id: router.salix_agent_id
      })

    mk_im = fn names ->
      Enum.map(names, fn
        "im_api.slack.search" = name ->
          %{
            "name" => name,
            "summary" => "Summary for #{name}.",
            "manual" => "Manual for #{name}.",
            "input_schema" => %{
              "type" => "object",
              "properties" => %{
                "query" => %{"type" => "string", "description" => "Search query"}
              },
              "required" => ["query"]
            }
          }

        name ->
          %{
            "name" => name,
            "summary" => "Summary for #{name}.",
            "manual" => "Manual for #{name}.",
            "input_schema" => %{"type" => "object", "properties" => %{}}
          }
      end)
    end

    # 1. Slack-only CFT Swarm
    slack_disc =
      ToolDisclosure.materialize_prepared(
        "router",
        :external,
        base_ctx,
        mk_im.(internal_im ++ slack_im ++ hidden_im),
        []
      )

    slack_catalog =
      slack_disc["tools"]
      |> Enum.filter(&(&1["callable"] == true))

    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx -> slack_catalog end)
    slack_list = mcp_result!(station, token, "tools/list", %{})
    slack_names = Enum.map(slack_list["tools"], & &1["name"])
    slack_core = Enum.reject(slack_names, &String.starts_with?(&1, "cft_"))

    slack_visible =
      slack_catalog
      |> Enum.filter(&(&1["prompt_visibility"] in [nil, "manual", "summary"]))
      |> Enum.map(&String.replace(&1["name"], ".", "__"))

    slack_evicted = Enum.reject(slack_visible, &(&1 in slack_core))

    assert length(slack_core) <= 45
    assert length(slack_names) <= 50

    slack_by_name = Map.new(slack_list["tools"], &{&1["name"], &1})

    for expected <- ~w(
          mcp__list
          memory__search
          im_api__internal__update_conversation
          im_api__slack__search
          im_api__slack__get_channel_history
          im_api__slack__get_thread_replies
          im_api__slack__list_channels
          im_api__slack__get_user_info
          im_api__slack__message_search
          im_api__slack__reply_message
        ) do
      assert expected in slack_names, "Slack-only missing #{expected}"
      assert %{"type" => "object"} = slack_by_name[expected]["inputSchema"]
    end

    assert %{
             "type" => "object",
             "properties" => %{"query" => %{"type" => "string"}},
             "required" => ["query"]
           } = slack_by_name["im_api__slack__search"]["inputSchema"]

    refute "memory__search" in slack_evicted

    # Hidden IM tools never leak into tools/list.
    for hidden <- ~w(im_api__slack__post_message im_api__slack__delete_message) do
      refute hidden in slack_names, "hidden tool #{hidden} leaked into tools/list"
    end

    # 2. Slack + Feishu + Lark full-load CFT Swarm
    full_disc =
      ToolDisclosure.materialize_prepared(
        "router",
        :external,
        base_ctx,
        mk_im.(internal_im ++ slack_im ++ feishu_im ++ lark_im ++ hidden_im),
        []
      )

    full_catalog =
      full_disc["tools"]
      |> Enum.filter(&(&1["callable"] == true))

    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx -> full_catalog end)
    full_list = mcp_result!(station, token, "tools/list", %{})
    full_names = Enum.map(full_list["tools"], & &1["name"])
    full_core = Enum.reject(full_names, &String.starts_with?(&1, "cft_"))

    full_visible =
      full_catalog
      |> Enum.filter(&(&1["prompt_visibility"] in [nil, "manual", "summary"]))
      |> Enum.map(&String.replace(&1["name"], ".", "__"))

    full_evicted = Enum.reject(full_visible, &(&1 in full_core))

    assert length(full_core) <= 45
    assert length(full_names) <= 50

    full_by_name = Map.new(full_list["tools"], &{&1["name"], &1})

    assert %{
             "type" => "object",
             "properties" => %{"query" => %{"type" => "string"}},
             "required" => ["query"]
           } = full_by_name["im_api__slack__search"]["inputSchema"]

    # Core general base tools are never crowded out even with 3 IM platforms connected.
    for base_tool <- ~w(
          mcp__list
          memory__search
          im_api__internal__update_conversation
          im_api__internal__send_message
          fs__read_file
          fs__write_file
          web__search
          knowledge__search
          knowledge__record
          im__provider_apis_list
          im__connects_list
          ui__create
        ) do
      assert base_tool in full_names, "Full-load crowded out core tool #{base_tool}"
    end

    refute "memory__search" in full_evicted

    # Visible IM read tools for all 3 platforms are promoted into Tier 2.
    for read_tool <- ~w(
          im_api__slack__search
          im_api__slack__get_channel_history
          im_api__feishu__search_messages
          im_api__feishu__get_chat_history
          im_api__lark__search_messages
          im_api__lark__get_chat_history
        ) do
      assert read_tool in full_names, "Full-load missing visible IM read tool #{read_tool}"
    end

    # Hidden IM tools still never bypass prompt_visibility.
    for hidden <- ~w(
          im_api__slack__post_message
          im_api__feishu__delete_message
          im_api__lark__delete_message
        ) do
      refute hidden in full_names
    end

    # 3. Revoked authorization: removing a tool from allowed_catalog refuses both direct and cft_tool_call.
    revoked_catalog = Enum.reject(slack_catalog, &(&1["name"] == "im_api.slack.search"))
    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx -> revoked_catalog end)

    direct_denied =
      mcp_req(station, token, %{
        "jsonrpc" => "2.0",
        "id" => 91,
        "method" => "tools/call",
        "params" => %{"name" => "im_api__slack__search", "arguments" => %{"query" => "q4"}}
      })

    assert Jason.decode!(direct_denied.resp_body)["error"]["code"] == -32_602

    meta_denied =
      mcp_result!(station, token, "tools/call", %{
        "name" => "cft_tool_call",
        "arguments" => %{"name" => "im_api.slack.search", "arguments" => %{"query" => "q4"}}
      })

    assert meta_denied["isError"] == true
  end

  test "cft_tool_search matches trailing text in multiline summaries while returning only first_line",
       %{station: station, token: token} do
    long_line = String.duplicate("x", 350)

    tools = [
      %{
        "name" => "im_api.slack.search",
        "summary" =>
          "Search Slack messages across channels.\nSecond line mentions uniquetrailkeyword.",
        "prompt_visibility" => "summary",
        "input_schema" => %{"type" => "object", "properties" => %{}}
      },
      %{
        "name" => "im_api.slack.long_summary",
        "summary" => long_line <> "\nMore details with longsummaryneedle.",
        "prompt_visibility" => "hidden",
        "input_schema" => %{"type" => "object", "properties" => %{}}
      }
    ]

    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx -> tools end)

    # Trailing word on line 2 is still searchable, while returned summary is first line only.
    res1 = call_json!(station, token, "cft_tool_search", %{"query" => "uniquetrailkeyword"})

    assert %{
             "total" => 1,
             "tools" => [
               %{
                 "name" => "im_api.slack.search",
                 "summary" => "Search Slack messages across channels."
               }
             ]
           } = res1

    # Long first line is bounded to 300 chars by first_line/1 while trailing word remains searchable.
    res2 = call_json!(station, token, "cft_tool_search", %{"query" => "longsummaryneedle"})

    assert %{
             "total" => 1,
             "tools" => [%{"name" => "im_api.slack.long_summary", "summary" => returned_summary}]
           } = res2

    assert String.length(returned_summary) == 300
    refute String.contains?(returned_summary, "\n")
  end

  test "quick_cua catalog with 50+ summary im_api.* tools does not crowd out env.computer_use",
       %{station: station, token: token} do
    non_im_quick_cua = [
      %{
        "name" => "env.computer_use",
        "summary" => "Control desktop app via computer use.",
        "prompt_visibility" => "summary",
        "input_schema" => %{"type" => "object", "properties" => %{}}
      },
      %{
        "name" => "env.exec",
        "summary" => "Execute shell command.",
        "prompt_visibility" => "summary",
        "input_schema" => %{"type" => "object", "properties" => %{}}
      },
      %{
        "name" => "tool_call.get_result",
        "summary" => "Fetch async tool result.",
        "prompt_visibility" => "summary",
        "input_schema" => %{"type" => "object", "properties" => %{}}
      }
    ]

    many_summary_im =
      for i <- 1..55 do
        %{
          "name" => "im_api.slack.extra_op_#{i}",
          "summary" => "Extra summary IM op #{i}.",
          "prompt_visibility" => "summary",
          "input_schema" => %{"type" => "object", "properties" => %{}}
        }
      end

    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      non_im_quick_cua ++ many_summary_im
    end)

    list = mcp_result!(station, token, "tools/list", %{})
    names = Enum.map(list["tools"], & &1["name"])
    core_names = Enum.reject(names, &String.starts_with?(&1, "cft_"))

    assert length(core_names) == 45
    assert "env__computer_use" in core_names
    assert "env__exec" in core_names
    assert "tool_call__get_result" in core_names
  end

  test "CMFT Swarm Router and Worker hide proactive.* across MCP discovery/call and receive role-scoped internal.task.create schemas",
       %{org: org, project: project, station: station, token: router_token} do
    {:ok, _} =
      SalixStore.CasRecord.update(SalixStore.Keys.ctl_group(project.salix_group_id), fn group ->
        Map.put(group, "billing_owner", %{"surface" => "bridge"})
      end)

    {:ok, %{"agent_id" => worker_agent_id}} =
      SalixAgent.AgentControl.create(
        %{"name" => "Worker", "role" => "worker", "group_id" => project.salix_group_id},
        org.salix_tenant_id
      )

    worker_session = SalixStore.Ids.new_session_id()

    {:ok, worker_token, _exp} =
      CmftMcpToken.sign(%{
        tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        project_id: project.id,
        agent_id: worker_agent_id,
        cft_session_id: worker_session,
        role: "worker",
        station_id: station.id,
        source_message_ids: ["src_disc_worker_1"]
      })

    SystemsRuntime.delete_env(:comma_web, :station_mcp_tools_fn)

    for {role_label, tok} <- [{"router", router_token}, {"worker", worker_token}] do
      list = mcp_result!(station, tok, "tools/list", %{})
      names = Enum.map(list["tools"], & &1["name"])

      refute Enum.any?(names, &String.starts_with?(&1, "proactive__")),
             "#{role_label} tools/list leaked proactive tool"

      cat_search = call_json!(station, tok, "cft_tool_search", %{"category" => "proactive"})
      assert cat_search["total"] == 0
      assert cat_search["tools"] == []

      query_search = call_json!(station, tok, "cft_tool_search", %{"query" => "proactive"})
      assert query_search["total"] == 0
      assert query_search["tools"] == []

      help_res = call_json!(station, tok, "cft_tool_help", %{"name" => "proactive.state"})
      assert help_res["tools"] == []
      assert help_res["unavailable"] == ["proactive.state"]

      meta_denied =
        mcp_result!(station, tok, "tools/call", %{
          "name" => "cft_tool_call",
          "arguments" => %{"name" => "proactive.state", "arguments" => %{}}
        })

      assert meta_denied["isError"] == true

      direct_denied =
        mcp_req(station, tok, %{
          "jsonrpc" => "2.0",
          "id" => SystemsRuntime.Proc.unique_integer([:positive]),
          "method" => "tools/call",
          "params" => %{"name" => "proactive__state", "arguments" => %{}}
        })

      assert Jason.decode!(direct_denied.resp_body)["error"]["code"] == -32_602
    end

    # Router gets Router-scoped internal.task.create (no dedup_key/report_to) and no keepalive.
    router_help =
      call_json!(station, router_token, "cft_tool_help", %{
        "names" => ["im_api.internal.task.create", "im_api.internal.task.keepalive"]
      })

    assert router_help["unavailable"] == ["im_api.internal.task.keepalive"]
    assert [router_create] = router_help["tools"]
    assert router_create["inputSchema"]["required"] == ["connect_id", "content", "runs_on"]
    router_props = router_create["inputSchema"]["properties"]
    refute Map.has_key?(router_props, "dedup_key")
    refute Map.has_key?(router_props, "report_to")
    assert Map.has_key?(router_props, "label_ids")
    assert Map.has_key?(get_in(router_props, ["runs_on", "properties"]), "device_id")

    router_apps_help =
      call_json!(station, router_token, "cft_tool_help", %{
        "name" => "im_api.internal.apps.create"
      })

    assert router_apps_help["unavailable"] == []
    assert [%{"name" => "im_api.internal.apps.create"}] = router_apps_help["tools"]

    # Worker gets Worker-scoped internal.task.create (whitelisted params + sandbox/salix runs_on) and keepalive,
    # and never discovers internal.apps.create.
    worker_internal_search =
      call_json!(station, worker_token, "cft_tool_search", %{"query" => "internal"})

    worker_internal_names = Enum.map(worker_internal_search["tools"], & &1["name"])
    refute "im_api.internal.apps.create" in worker_internal_names

    worker_apps_help =
      call_json!(station, worker_token, "cft_tool_help", %{
        "name" => "im_api.internal.apps.create"
      })

    assert worker_apps_help["tools"] == []
    assert worker_apps_help["unavailable"] == ["im_api.internal.apps.create"]

    worker_help =
      call_json!(station, worker_token, "cft_tool_help", %{
        "names" => ["im_api.internal.task.create", "im_api.internal.task.keepalive"]
      })

    assert worker_help["unavailable"] == []
    worker_by_name = Map.new(worker_help["tools"], &{&1["name"], &1})
    assert Map.has_key?(worker_by_name, "im_api.internal.task.keepalive")

    worker_props = worker_by_name["im_api.internal.task.create"]["inputSchema"]["properties"]

    assert Enum.sort(Map.keys(worker_props)) ==
             Enum.sort(~w(connect_id content title runs_on repo model files dedup_key report_to))

    assert get_in(worker_props, ["runs_on", "properties"]) == %{
             "kind" => %{"type" => "string", "enum" => ["sandbox", "salix"]}
           }
  end

  defp mcp_req(station, token, payload) do
    raw = Jason.encode!(payload)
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

  defp mcp_result!(station, token, method, params) do
    resp =
      mcp_req(station, token, %{
        "jsonrpc" => "2.0",
        "id" => SystemsRuntime.Proc.unique_integer([:positive]),
        "method" => method,
        "params" => params
      })

    assert resp.status == 200
    body = Jason.decode!(resp.resp_body)
    assert Map.has_key?(body, "result"), "unexpected MCP response: #{inspect(body)}"
    body["result"]
  end

  defp call_json!(station, token, tool_name, arguments) do
    result =
      mcp_result!(station, token, "tools/call", %{"name" => tool_name, "arguments" => arguments})

    refute result["isError"]
    [%{"text" => text}] = result["content"]
    Jason.decode!(text)
  end

  defp issue_token!(org, project, router, station) do
    router_session = router_session!(router.salix_agent_id)

    {:ok, token, _exp} =
      CmftMcpToken.sign(%{
        tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        project_id: project.id,
        agent_id: router.salix_agent_id,
        cft_session_id: router_session,
        role: "router",
        station_id: station.id,
        source_message_ids: ["src_disc_1"]
      })

    token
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
        "name" => "Pool disc #{SystemsRuntime.Proc.unique_integer([:positive])}",
        "provider" => "anthropic"
      })

    {:ok, _acct} =
      Cmft.add_account(pool["id"], %{
        "label" => "disc",
        "auth_kind" => "api_key",
        "credential" => "sk-ant-disc",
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
