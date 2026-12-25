defmodule CommaWeb.StationMcpImageTest do
  use SystemsClock.Case, async: false
  import Plug.Conn
  import Plug.Test

  alias BridgeForTeams.Cmft
  alias BridgeForTeams.Schema.{Agent, Organization, Project}
  alias Comma.Ports.CmftControl.Cache
  alias Comma.Stations
  alias Comma.Stations.Signature
  alias CommaWeb.{CmftMcpToken, Router}
  alias SalixAgent.{AgentWorkspace, ExternalToolCall, ImageRefs}

  @origin "https://salix.example"

  # Valid 1x1 PNG (68 bytes).
  @png_bytes Base.decode64!(
               "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII="
             )

  defmodule FakeL4ES do
    @behaviour BridgeForTeams.Cmft.L4ESClient

    @impl true
    def create_sandbox(_group_id, name, opts) do
      if pid = SystemsRuntime.get_env(:comma_web, :station_mcp_img_test_pid) do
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

  defmodule BoomVisionMediaResolver do
    @behaviour SalixAgent.MediaResolver

    @impl true
    def resolve(_agent_id) do
      {:ok,
       %{
         "supports_images" => false,
         "vision_describer_config" => %{
           "endpoint" => "http://127.0.0.1:1/must-not-be-called",
           "model" => "fake-vision-model",
           "credential_scope" => "test"
         }
       }}
    end
  end

  defmodule StubSlackFetchIM do
    @behaviour SalixAgent.Tools.ImRouter

    @impl true
    def list_connects(_agent_id),
      do: {:ok, [%{"connect_id" => "sl_img_1", "provider" => "slack"}]}

    @impl true
    def list_connects(agent_id, _context), do: list_connects(agent_id)

    @impl true
    def provider_manual("slack") do
      {:ok,
       %{
         "provider" => "slack",
         "apis" => [
           %{
             "name" => "slack.fetch_file",
             "safety" => "media",
             "description" => "Stage a Slack file into VFS.",
             "parameters" => %{
               "connect_id" => "Slack connect ID.",
               "file_id" => "Slack file ID."
             },
             "required_params" => ["file_id"]
           }
         ]
       }}
    end

    def provider_manual(_provider), do: {:error, :unsupported}

    @impl true
    def provider_manual(provider, _agent_id), do: provider_manual(provider)

    @impl true
    def call_api(_agent_id, "slack", "slack.fetch_file", _args) do
      {:ok,
       %{
         "vfs_path" => "/slack/files/shot.png",
         "name" => "shot.png",
         "mimetype" => "image/png",
         "size" => 68
       }}
    end
  end

  @envs [
    {:bridge_for_teams_core, :cmft_l4es_client},
    {:comma_core, :stations},
    {:salix_store, :stations},
    {:salix_agent, :subscription_storage_key},
    {:salix_agent, :media_resolver},
    {:salix_agent, :im_provider_mod},
    {:comma_web, :station_mcp_executor},
    {:comma_web, :station_mcp_tools_fn},
    {:comma_web, :station_mcp_img_test_pid}
  ]

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    saved = Map.new(@envs, fn {app, key} -> {{app, key}, SystemsRuntime.get_env(app, key)} end)

    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, FakeL4ES)
    SystemsRuntime.put_env(:salix_agent, :media_resolver, BoomVisionMediaResolver)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, StubSlackFetchIM)
    SystemsRuntime.delete_env(:comma_web, :station_mcp_executor)
    SystemsRuntime.delete_env(:comma_web, :station_mcp_tools_fn)
    SystemsRuntime.put_env(:comma_web, :station_mcp_img_test_pid, self())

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
      gateway_keys: [String.duplicate("cd", 32)]
    )

    Cache.reset_all()
    SalixAgent.TestSupport.stop_all_agents()

    org = insert_org!("cft-img")
    project = insert_project!(org, "swarm-img")
    router = insert_router_agent!(org, project)
    agent_id = router.salix_agent_id
    session_id = router_session!(agent_id)
    station = setup_cmft_station!(project)

    {:ok, token, _exp} =
      CmftMcpToken.sign(%{
        tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        project_id: project.id,
        agent_id: agent_id,
        cft_session_id: session_id,
        role: "router",
        station_id: station.id,
        source_message_ids: ["src_img_1"]
      })

    {:ok, ev} = AgentWorkspace.prepare_write(agent_id, "/slack/files/shot.png", @png_bytes)
    assert {:ok, _} = AgentWorkspace.seed_operation(agent_id, "img-seed", %{}, [ev])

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
      agent_id: agent_id,
      session_id: session_id,
      station: station,
      token: token
    }
  end

  test "fs__read_file via StationMcp returns native MCP image and never invokes vision describer",
       %{station: station, token: token} do
    expected_b64 = Base.encode64(@png_bytes)

    for {id, args} <- [
          {10, %{"path" => "/slack/files/shot.png"}},
          {11, %{"path" => "/slack/files/shot.png", "vision_query" => "Spell the email"}}
        ] do
      resp =
        mcp_req(station, token, %{
          "jsonrpc" => "2.0",
          "id" => id,
          "method" => "tools/call",
          "params" => %{"name" => "fs__read_file", "arguments" => args}
        })

      assert resp.status == 200
      result = Jason.decode!(resp.resp_body)["result"]
      assert result["isError"] == false

      assert [
               %{"type" => "image", "data" => ^expected_b64, "mimeType" => "image/png"},
               %{"type" => "text", "text" => text}
             ] = result["content"]

      assert text =~ "/slack/files/shot.png"
    end
  end

  test "a misnamed arguments key is named in the error, and absent arguments still reach the tool",
       %{station: station, token: token} do
    call = fn id, params ->
      resp =
        mcp_req(station, token, %{
          "jsonrpc" => "2.0",
          "id" => id,
          "method" => "tools/call",
          "params" => params
        })

      assert resp.status == 200
      Jason.decode!(resp.resp_body)
    end

    path_args = %{"path" => "/slack/files/shot.png"}

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => outer}]}} =
             call.(30, %{"name" => "fs__read_file", "Arguments" => path_args})

    assert outer =~ ~s("arguments") and outer =~ ~s("Arguments")

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => inner}]}} =
             call.(31, %{
               "name" => "cft_tool_call",
               "arguments" => %{"name" => "fs.read_file", "args" => path_args}
             })

    assert inner =~ ~s("arguments") and inner =~ ~s("args")

    # No arguments at all is the tool's own missing-parameter error, as before.
    assert %{"result" => %{"isError" => true, "content" => [%{"text" => missing}]}} =
             call.(32, %{"name" => "fs__read_file"})

    refute missing =~ ~s("arguments")
  end

  test "im_api.slack.fetch_file runs through real ExternalToolCall and returns native MCP image blocks",
       %{station: station, token: token} do
    expected_b64 = Base.encode64(@png_bytes)

    resp =
      mcp_req(station, token, %{
        "jsonrpc" => "2.0",
        "id" => 20,
        "method" => "tools/call",
        "params" => %{
          "name" => "cft_tool_call",
          "arguments" => %{
            "name" => "im_api.slack.fetch_file",
            "arguments" => %{"connect_id" => "sl_img_1", "file_id" => "F_IMG_1"}
          }
        }
      })

    assert resp.status == 200
    result = Jason.decode!(resp.resp_body)["result"]
    assert result["isError"] == false, "unexpected error: #{inspect(result)}"

    assert [
             %{"type" => "text", "text" => meta_text},
             %{"type" => "image", "data" => ^expected_b64, "mimeType" => "image/png"}
           ] = result["content"]

    assert Jason.decode!(meta_text)["vfs_path"] == "/slack/files/shot.png"
  end

  test "fs__read_file on JSON containing untrusted image-shaped objects returns raw text untouched",
       %{station: station, token: token, agent_id: agent_id} do
    bad_raw = Jason.encode!([%{"type" => "image", "data" => "AAAA", "mimeType" => "image/png"}])

    anthropic_shape =
      Jason.encode!([
        %{
          "type" => "image",
          "source" => %{"type" => "base64", "media_type" => "image/png", "data" => "AAAA"}
        }
      ])

    {:ok, ev1} = AgentWorkspace.prepare_write(agent_id, "/slack/files/raw_image.json", bad_raw)

    {:ok, ev2} =
      AgentWorkspace.prepare_write(agent_id, "/slack/files/anthropic_image.json", anthropic_shape)

    assert {:ok, _} = AgentWorkspace.seed_operation(agent_id, "json-seed", %{}, [ev1, ev2])

    for {id, path, expected} <- [
          {30, "/slack/files/raw_image.json", bad_raw},
          {31, "/slack/files/anthropic_image.json", anthropic_shape}
        ] do
      resp =
        mcp_req(station, token, %{
          "jsonrpc" => "2.0",
          "id" => id,
          "method" => "tools/call",
          "params" => %{"name" => "fs__read_file", "arguments" => %{"path" => path}}
        })

      assert resp.status == 200
      result = Jason.decode!(resp.resp_body)["result"]
      assert result["isError"] == false
      assert [%{"type" => "text", "text" => ^expected}] = result["content"]
    end
  end

  test "ExternalToolCall keeps file_ref compact in content and populates mcp_content only when requested",
       %{agent_id: agent_id, session_id: session_id} do
    expected_b64 = Base.encode64(@png_bytes)
    origin = %{"provider" => "slack", "source_message_id" => "src_img_1"}

    {:ok, plain} =
      ExternalToolCall.execute(
        agent_id,
        session_id,
        "fs.read_file",
        %{"path" => "/slack/files/shot.png", "vision_query" => "read it"},
        role: "router",
        origin: origin,
        source_message_ids: ["src_img_1"],
        requester_source_message_ids: ["src_img_1"]
      )

    refute Map.has_key?(plain, :mcp_content)
    refute plain.content =~ expected_b64
    assert plain.content =~ "\"file_ref\""

    {:ok, with_mcp} =
      ExternalToolCall.execute(
        agent_id,
        session_id,
        "fs.read_file",
        %{"path" => "/slack/files/shot.png"},
        role: "router",
        origin: origin,
        source_message_ids: ["src_img_1"],
        requester_source_message_ids: ["src_img_1"],
        materialize_mcp_images: true
      )

    refute with_mcp.content =~ expected_b64

    assert [
             %{"type" => "image", "data" => ^expected_b64, "mimeType" => "image/png"},
             %{"type" => "text", "text" => _}
           ] = with_mcp.mcp_content
  end

  test "a standard CFT Swarm's Router lists and reads team-proactive through StationMcp; other Groups cannot",
       %{station: station, token: token, agent_id: agent_id} do
    {:ok, %{"group_id" => group_id}} = SalixAgent.AgentControl.get_record(agent_id)
    path = "/.runtime/skills/team-proactive/SKILL.md"

    shapes = [
      {%{"billing_owner" => %{"surface" => "bridge"}}, true},
      {%{"billing_owner" => %{"surface" => "bridge"}, "purpose" => "collaboration"}, false},
      {%{"billing_owner" => nil, "purpose" => nil}, false}
    ]

    for {{attrs, visible?}, id} <- Enum.with_index(shapes, 40) do
      {:ok, _} =
        SalixStore.CasRecord.update(SalixStore.Keys.ctl_group(group_id), fn group ->
          Enum.reduce(attrs, group, fn
            {key, nil}, acc -> Map.delete(acc, key)
            {key, value}, acc -> Map.put(acc, key, value)
          end)
        end)

      bundle = CommaWeb.CmftContextBundle.build(agent_id, "router", %{}, :station)
      assert bundle["system_instructions"] =~ "- team-proactive: " == visible?

      resp =
        mcp_req(station, token, %{
          "jsonrpc" => "2.0",
          "id" => id,
          "method" => "tools/call",
          "params" => %{
            "name" => "cft_tool_call",
            "arguments" => %{"name" => "fs.read_file", "arguments" => %{"path" => path}}
          }
        })

      assert resp.status == 200
      result = Jason.decode!(resp.resp_body)["result"]
      assert result["isError"] == not visible?, inspect(result)

      if visible? do
        assert [%{"type" => "text", "text" => text}] = result["content"]
        assert text =~ "name: team-proactive"
      end
    end
  end

  test "ImageRefs.resolve_mcp_content enforces verified kernel source gate and degrades missing images",
       %{agent_id: agent_id} do
    vfs_image =
      Jason.encode!([
        %{
          "type" => "image",
          "file_ref" => %{"environment_id" => "vfs", "path" => "/slack/files/shot.png"},
          "mime_type" => "image/png"
        }
      ])

    # Untrusted tool name cannot materialize VFS images.
    assert :no_images ==
             ImageRefs.resolve_mcp_content("web.read_pages", vfs_image, %{agent_id: agent_id})

    # Raw base64 / bare path blocks are rejected even for a trusted tool name.
    assert :no_images ==
             ImageRefs.resolve_mcp_content(
               "fs.read_file",
               Jason.encode!([%{"type" => "image", "data" => "AAAA", "mimeType" => "image/png"}]),
               %{agent_id: agent_id}
             )

    assert :no_images ==
             ImageRefs.resolve_mcp_content(
               "fs.read_file",
               Jason.encode!([%{"type" => "image", "path" => "/slack/files/shot.png"}]),
               %{agent_id: agent_id}
             )

    # Missing file on a trusted tool degrades cleanly without recommending vision describer.
    missing =
      Jason.encode!([
        %{
          "type" => "image",
          "file_ref" => %{"environment_id" => "vfs", "path" => "/slack/files/missing.png"},
          "mime_type" => "image/png"
        }
      ])

    assert {:ok, [%{"type" => "text", "text" => fallback}]} =
             ImageRefs.resolve_mcp_content("fs.read_file", missing, %{agent_id: agent_id})

    assert fallback =~ "reason=not_found"
    refute fallback =~ "vision_query"
    refute fallback =~ "vision describer"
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
        "name" => "Pool img #{SystemsRuntime.Proc.unique_integer([:positive])}",
        "provider" => "anthropic"
      })

    {:ok, _acct} =
      Cmft.add_account(pool["id"], %{
        "label" => "img",
        "auth_kind" => "api_key",
        "credential" => "sk-ant-img",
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
