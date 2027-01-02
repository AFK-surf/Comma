defmodule CommaWeb.CmftSessionContextTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.AgentActor.SessionDelivery
  alias SalixAgent.InternalSessionStore

  # The CMFT inbound dispatcher of the test: the station acks at once.
  defmodule Dispatcher do
    def maybe_dispatch_staged_delivery(_agent_id, _entry, _opts),
      do: {:cmft_forward, fn -> {:ok, %{"ok" => true}} end}
  end

  @session "ses1_0000000000000091011"

  setup do
    previous_dispatcher = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)
    previous_line = SystemsRuntime.get_env(:salix_store, :seal_line_bytes)
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, Dispatcher)
    SystemsRuntime.put_env(:salix_store, :seal_line_bytes, 2_048)

    on_exit(fn ->
      restore(:salix_agent, :cmft_inbound_dispatcher, previous_dispatcher)
      restore(:salix_store, :seal_line_bytes, previous_line)
    end)

    SalixAgent.TestSupport.stop_all_agents()
    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id)
    %{agent_id: agent_id}
  end

  test "a bound workspace Router uses CFT placement while a station Router can delegate to Monoid",
       %{agent_id: agent_id} do
    previous = SystemsRuntime.get_env(:comma_web, :cmft_session_config_fn)

    SystemsRuntime.put_env(:comma_web, :cmft_session_config_fn, fn _, _, _ ->
      {:ok, %{tool_disclosure: %{"tools" => [], "cloud_vm_retired" => true}}}
    end)

    on_exit(fn -> restore(:comma_web, :cmft_session_config_fn, previous) end)

    workspace = CommaWeb.CmftContextBundle.build(agent_id, "router", %{}, :workspace)
    station = CommaWeb.CmftContextBundle.build(agent_id, "router", %{}, :station)

    assert station["system_instructions"] != workspace["system_instructions"]
    assert station["context_rev"] != workspace["context_rev"]
    assert workspace["system_instructions"] =~ "im_api.internal.station_task.list"
  end

  test "a standard CFT Swarm's Router and Worker get the team skill in their CMFT index; another Group's do not" do
    for {attrs, listed?} <- [{%{"billing_owner" => %{"surface" => "bridge"}}, true}, {%{}, false}],
        role <- ["router", "worker"] do
      tenant_id = SalixAgent.TestSupport.new_tenant_id()
      group_id = SalixStore.Ids.new_group_id(tenant_id)
      SalixAgent.TestSupport.create_control_group!(group_id, attrs)

      %{"agent_id" => agent_id} =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{role: role})

      bundle = CommaWeb.CmftContextBundle.build(agent_id, role, %{}, :station)
      assert bundle["system_instructions"] =~ "- team-proactive: " == listed?
    end
  end

  test "CMFT Router bundle embeds RouterGuidanceContext.cmft_section/2 deterministically while Worker omits it",
       %{agent_id: agent_id} do
    previous = SystemsRuntime.get_env(:comma_web, :cmft_session_config_fn)

    SystemsRuntime.put_env(:comma_web, :cmft_session_config_fn, fn _, _, _ ->
      {:ok, %{tool_disclosure: %{"tools" => []}}}
    end)

    on_exit(fn -> restore(:comma_web, :cmft_session_config_fn, previous) end)

    section = SalixAgent.RouterGuidanceContext.cmft_section("router", %{})
    assert is_binary(section) and byte_size(section) > 0
    assert SalixAgent.RouterGuidanceContext.cmft_section("worker", %{}) == nil

    router_bundle = CommaWeb.CmftContextBundle.build(agent_id, "router", %{}, :station)
    router_bundle_repeat = CommaWeb.CmftContextBundle.build(agent_id, "router", %{}, :station)
    worker_bundle = CommaWeb.CmftContextBundle.build(agent_id, "worker", %{}, :station)

    assert router_bundle["context_rev"] == router_bundle_repeat["context_rev"]
    assert router_bundle["context_rev"] != worker_bundle["context_rev"]

    without_section =
      String.replace(router_bundle["system_instructions"], "\n\n" <> section, "")

    assert byte_size(router_bundle["system_instructions"]) - byte_size(without_section) ==
             byte_size(section) + 2

    assert :crypto.hash(:sha256, router_bundle["system_instructions"]) !=
             :crypto.hash(:sha256, without_section)

    assert String.replace(worker_bundle["system_instructions"], section, "") ==
             worker_bundle["system_instructions"]
  end

  test "CmftContextBundle forwards workspace_grants from tool_disclosure to filter capability-gated skills",
       %{agent_id: agent_id} do
    previous = SystemsRuntime.get_env(:comma_web, :cmft_session_config_fn)
    on_exit(fn -> restore(:comma_web, :cmft_session_config_fn, previous) end)

    skills = [
      %{
        "skill_id" => "general-skill",
        "name" => "general-skill",
        "description" => "always visible"
      },
      %{
        "skill_id" => "swarm-skill",
        "name" => "swarm-skill",
        "description" => "requires cft_swarms",
        "workspace_capability" => :cft_swarms
      },
      %{
        "skill_id" => "admin-skill",
        "name" => "admin-skill",
        "description" => "requires team_admin",
        "workspace_capability" => :team_admin
      }
    ]

    build_with_disclosure = fn disclosure ->
      SystemsRuntime.put_env(:comma_web, :cmft_session_config_fn, fn _, _, _ ->
        {:ok,
         %{
           tool_disclosure: Map.put(disclosure, "tools", []),
           miniskill_projection: %{skills: skills}
         }}
      end)

      CommaWeb.CmftContextBundle.build(agent_id, "worker", %{}, :workspace)
    end

    active_team =
      build_with_disclosure.(%{
        "workspace_kind" => "team",
        "org_id" => "org_1",
        "workspace_status" => "active"
      })

    assert active_team["system_instructions"] =~ "- general-skill:"
    assert active_team["system_instructions"] =~ "- swarm-skill:"
    assert active_team["system_instructions"] =~ "- admin-skill:"

    suspended_team =
      build_with_disclosure.(%{
        "workspace_kind" => "team",
        "org_id" => "org_1",
        "workspace_status" => "suspended"
      })

    assert suspended_team["system_instructions"] =~ "- general-skill:"
    assert suspended_team["system_instructions"] =~ "- swarm-skill:"
    refute suspended_team["system_instructions"] =~ "- admin-skill:"

    standard = build_with_disclosure.(%{"workspace_kind" => "standard"})
    assert standard["system_instructions"] =~ "- general-skill:"
    refute standard["system_instructions"] =~ "- swarm-skill:"
    refute standard["system_instructions"] =~ "- admin-skill:"
  end

  test "cmft_contract/3 differentiates workspace vs station targets and workspace modes" do
    station_worker = CommaWeb.CmftContextBundle.cmft_contract("worker", %{}, :station)
    station_router = CommaWeb.CmftContextBundle.cmft_contract("router", %{}, :station)

    ws_worker_only =
      CommaWeb.CmftContextBundle.cmft_contract(
        "worker",
        %{cmft_workspace_mode: "workers_only"},
        :workspace
      )

    ws_worker_full =
      CommaWeb.CmftContextBundle.cmft_contract(
        "worker",
        %{cmft_workspace_mode: "full"},
        :workspace
      )

    ws_router_only =
      CommaWeb.CmftContextBundle.cmft_contract(
        "router",
        %{cmft_workspace_mode: "workers_only"},
        :workspace
      )

    ws_router_full =
      CommaWeb.CmftContextBundle.cmft_contract(
        "router",
        %{cmft_workspace_mode: "full"},
        :workspace
      )

    assert byte_size(ws_worker_only) > byte_size(station_worker)
    assert byte_size(ws_worker_full) > byte_size(station_worker)
    assert byte_size(ws_worker_only) > byte_size(ws_worker_full)
    assert byte_size(ws_router_only) > byte_size(station_router)
    assert byte_size(ws_router_full) > byte_size(station_router)
    assert byte_size(ws_router_only) > byte_size(ws_router_full)
    assert ws_worker_only != station_worker
    assert ws_worker_full != station_worker
    assert ws_worker_only != ws_worker_full
    assert ws_worker_full != ws_router_full
    assert ws_router_only != station_router
    assert ws_router_only != ws_router_full
    assert ws_router_full != station_router
  end

  test "bound workspace Worker omits cloud_vm_retired section while station Worker includes it",
       %{agent_id: agent_id} do
    previous = SystemsRuntime.get_env(:comma_web, :cmft_session_config_fn)
    on_exit(fn -> restore(:comma_web, :cmft_session_config_fn, previous) end)

    build_worker = fn target_kind, retired? ->
      SystemsRuntime.put_env(:comma_web, :cmft_session_config_fn, fn _, _, _ ->
        {:ok, %{tool_disclosure: %{"tools" => [], "cloud_vm_retired" => retired?}}}
      end)

      CommaWeb.CmftContextBundle.build(agent_id, "worker", %{}, target_kind)
    end

    workspace_retired = build_worker.(:workspace, true)
    workspace_not_retired = build_worker.(:workspace, false)
    station_retired = build_worker.(:station, true)
    station_not_retired = build_worker.(:station, false)

    assert workspace_retired["context_rev"] == workspace_not_retired["context_rev"]

    assert workspace_retired["system_instructions"] ==
             workspace_not_retired["system_instructions"]

    assert station_retired["context_rev"] != station_not_retired["context_rev"]

    assert byte_size(station_retired["system_instructions"]) >
             byte_size(station_not_retired["system_instructions"])

    assert workspace_retired["context_rev"] != station_retired["context_rev"]
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp stage(agent_id, n) do
    source = "src_#{n}"

    SessionDelivery.stage(
      agent_id,
      %{
        source_message_id: source,
        payload: %{
          session_id: @session,
          kind: "user",
          role: "user",
          content: "input #{n} " <> String.duplicate("x", 200),
          trusted_origin: %{"provider" => "internal", "source_message_id" => source}
        }
      },
      cmft_check: true
    )
  end

  # An input staged on the Session's owner, as CMFT inputs were before they
  # stopped writing the Session: a Router that ran on CMFT for weeks before
  # holds many archived segments.
  defp stage_on_session(agent_id, n) do
    source = "src_#{n}"

    entry = %{
      source_message_id: source,
      activate_on_admission: false,
      payload: %{
        session_id: @session,
        kind: "user",
        role: "user",
        no_wake: true,
        cmft_handled: true,
        content: "input #{n} " <> String.duplicate("x", 200),
        trusted_origin: %{"provider" => "internal", "source_message_id" => source}
      }
    }

    with {:ok, :committed} <-
           SalixAgent.InternalSessionFleet.stage_delivery(agent_id, @session, entry),
         {:ok, _} <- SalixAgent.TestSupport.SessionFixture.absorb_queued(agent_id, @session),
         do: {:ok, :committed}
  end

  defp records(agent_id) do
    %{rows: [[count]]} =
      SalixStore.Repo.query!(
        "SELECT count(*) FROM salix_session_records WHERE agent_id = $1 AND session_id = $2",
        [agent_id, @session]
      )

    count
  end

  defp archive_all(agent_id) do
    case InternalSessionStore.archive_pending(agent_id, @session) do
      {:ok, :archived} -> archive_all(agent_id)
      {:ok, :nothing_to_archive} -> :ok
    end
  end

  # Archive segment reads, and queries of the Session's row, records or
  # archive directory, the block makes.
  defp reads(fun) do
    queries = :counters.new(1, [])
    handler = {__MODULE__, SystemsRuntime.Proc.make_ref()}

    :telemetry.attach(
      handler,
      [:salix_store, :repo, :query],
      fn _event, _measurements, metadata, counter ->
        if (metadata.query || "") =~ ~r/\bsalix_session(s|_records|_archives)\b/,
          do: :counters.add(counter, 1, 1)
      end,
      queries
    )

    SalixStore.S3.Fake.reset_read_log()

    try do
      result = fun.()
      {result, segment_gets(), :counters.get(queries, 1)}
    after
      :telemetry.detach(handler)
    end
  end

  defp segment_gets do
    Enum.count(SalixStore.S3.Fake.read_log(), fn
      {:get, key} -> String.contains?(key, "/segments/")
      _other -> false
    end)
  end

  test "an inbound bundle and an MCP call read neither the CMFT Session nor its archive",
       %{agent_id: agent_id} do
    for n <- 1..60 do
      assert {:ok, :committed} = stage_on_session(agent_id, n)
      if rem(n, 10) == 0, do: archive_all(agent_id)
    end

    {:ok, session} = InternalSessionStore.read(agent_id, @session)
    assert length(InternalSessionStore.normalized_catalog(session)) >= 10

    # A CMFT input now writes none of the Session's records.
    kept = records(agent_id)
    assert {:ok, :committed, []} = stage(agent_id, 61)
    assert records(agent_id) == kept

    {bundle, gets, queries} =
      reads(fn ->
        CommaWeb.CmftContextBundle.session_context(agent_id, %{
          session_id: @session,
          source_message_id: "src_62",
          trusted_origin: %{"provider" => "internal"}
        })
      end)

    assert {gets, queries} == {0, 0}
    assert bundle.session_id == @session
    # The bundle is the dispatched input's: its source id and trusted origin.
    assert bundle.source_message_ids == ["src_62"]
    assert [%{"provider" => "internal", "source_message_id" => "src_62"}] = bundle.trusted_origins

    {{:ok, mcp}, gets, queries} =
      reads(fn ->
        CommaWeb.StationMcp.session_context(%{agent_id: agent_id, session_id: @session}, [
          "src_61"
        ])
      end)

    assert {gets, queries} == {0, 0}
    assert mcp.source_message_ids == ["src_61"]
    assert [%{"source_message_id" => "src_61"}] = mcp.trusted_origins
  end

  test "CmftContextBundle.runtime_model/3 allows agy while keeping unset :workspace runtime nil" do
    assert {"agy", "gemini-4-neon", "medium"} =
             CommaWeb.CmftContextBundle.runtime_model(
               %{},
               %{
                 cmft_config: %{
                   "runtime" => "agy",
                   "model" => "gemini-4-neon",
                   "effort" => "medium"
                 }
               },
               :workspace
             )

    assert {"agy", nil, nil} =
             CommaWeb.CmftContextBundle.runtime_model(
               %{},
               %{cmft_config: %{"runtime" => "agy"}},
               :station
             )

    assert {nil, nil, nil} = CommaWeb.CmftContextBundle.runtime_model(%{}, %{}, :workspace)
    assert {"claude", nil, nil} = CommaWeb.CmftContextBundle.runtime_model(%{}, %{}, :station)
  end
end
