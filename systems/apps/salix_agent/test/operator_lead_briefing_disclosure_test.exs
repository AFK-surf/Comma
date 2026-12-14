defmodule SalixAgent.OperatorLeadBriefingDisclosureTest do
  @moduledoc """
  `swarm.slack_lead_briefing` is offered only to the Router of an AI colleague's
  Group (a `"standard"` CFT Swarm marked `operator`); the Router of any other
  CFT Swarm keeps its other `swarm.` tools without it, and warm round refreshes
  follow the `operator` mark live.
  """

  use SystemsClock.Case, async: false

  alias SalixAgent.RoundConfig
  alias SalixStore.Ids

  setup do
    previous_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      if previous_store,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, previous_store),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)
    end)

    :ok
  end

  defp router_tools(group_attrs) do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    SalixAgent.TestSupport.create_control_group!(
      group_id,
      Map.merge(%{"billing_owner" => %{"surface" => "bridge"}}, group_attrs)
    )

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "router"
      })

    {:ok, config} = RoundConfig.build_runtime_session_config(router["agent_id"], "router", %{})
    Enum.map(config.tool_disclosure["tools"], & &1["name"])
  end

  test "an AI colleague's Router is offered swarm.slack_lead_briefing" do
    names = router_tools(%{"operator" => true})
    assert "swarm.slack_lead_briefing" in names
    assert "swarm.ask_department" in names
  end

  test "another CFT Swarm's Router is not" do
    names = router_tools(%{})
    refute "swarm.slack_lead_briefing" in names
    assert "swarm.ask_department" in names
  end

  test "a warm round follows the operator mark set and taken off after the Group exists" do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    bridge = %{"billing_owner" => %{"surface" => "bridge"}}
    SalixAgent.TestSupport.create_control_group!(group_id, bridge)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "router"
      })["agent_id"]

    {:ok, cold} = RoundConfig.build_round_snapshot(router, %{})
    refute "swarm.slack_lead_briefing" in snapshot_tools(cold)

    SalixAgent.TestSupport.create_control_group!(group_id, %{"operator" => true})
    {:ok, marked} = RoundConfig.refresh_round_snapshot(router, cold, %{})
    assert "swarm.slack_lead_briefing" in snapshot_tools(marked)

    SalixAgent.TestSupport.create_control_group!(group_id, %{"operator" => false})
    {:ok, unmarked} = RoundConfig.refresh_round_snapshot(router, marked, %{})
    refute "swarm.slack_lead_briefing" in snapshot_tools(unmarked)
  end

  defp snapshot_tools(snapshot),
    do: Enum.map(snapshot.session_config.tool_disclosure["tools"], & &1["name"])
end
