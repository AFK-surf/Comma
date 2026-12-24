defmodule SalixAgent.RoundConfigCmftWorkspaceTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.RoundConfig

  defmodule ToggleDispatcher do
    def cmft_workspace_cached?(_group_id) do
      SystemsRuntime.get_env(:salix_agent, :test_cmft_workspace_cached, false)
    end
  end

  defmodule NonBoolDispatcher do
    def cmft_workspace_cached?(_group_id), do: {:error, :unavailable}
  end

  setup do
    previous_dispatcher = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)
    previous_toggle = SystemsRuntime.get_env(:salix_agent, :test_cmft_workspace_cached)
    SalixAgent.TestSupport.stop_all_agents()

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    %{"agent_id" => router_id} =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "role" => "router",
        "name" => "Router"
      })

    on_exit(fn ->
      restore(:salix_agent, :cmft_inbound_dispatcher, previous_dispatcher)
      restore(:salix_agent, :test_cmft_workspace_cached, previous_toggle)
    end)

    %{tenant_id: tenant_id, router_id: router_id}
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, val), do: SystemsRuntime.put_env(app, key, val)

  test "writes cmft_workspace boolean from cached dispatcher without dead mode field", %{
    router_id: router_id
  } do
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, ToggleDispatcher)
    SystemsRuntime.put_env(:salix_agent, :test_cmft_workspace_cached, true)

    assert {:ok, config} = RoundConfig.build_runtime_session_config(router_id, "router", %{})
    assert config.tool_disclosure["cmft_workspace"] == true
    refute Map.has_key?(config.tool_disclosure, "cmft_workspace_mode")
  end

  test "defaults to false when dispatcher is absent or returns non-boolean", %{
    router_id: router_id
  } do
    SystemsRuntime.delete_env(:salix_agent, :cmft_inbound_dispatcher)

    assert {:ok, default_cfg} =
             RoundConfig.build_runtime_session_config(router_id, "router", %{})

    assert default_cfg.tool_disclosure["cmft_workspace"] == false
    refute Map.has_key?(default_cfg.tool_disclosure, "cmft_workspace_mode")

    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, NonBoolDispatcher)

    assert {:ok, fail_open_cfg} =
             RoundConfig.build_runtime_session_config(router_id, "router", %{})

    assert fail_open_cfg.tool_disclosure["cmft_workspace"] == false
  end

  test "warm snapshot refresh keeps cached snapshot when unchanged and rebuilds when cmft_workspace flips",
       %{router_id: router_id} do
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, ToggleDispatcher)
    SystemsRuntime.put_env(:salix_agent, :test_cmft_workspace_cached, false)

    assert {:ok, initial} = RoundConfig.build_round_snapshot(router_id, %{})
    assert initial.session_config.tool_disclosure["cmft_workspace"] == false

    # Unchanged hint hits cache without rebuilding (guards against degraded-snapshot false positives).
    assert {:ok, kept} =
             RoundConfig.refresh_round_snapshot(
               router_id,
               Map.put(initial, :sentinel, :kept),
               %{}
             )

    assert kept[:sentinel] == :kept
    assert kept.session_config.tool_disclosure["cmft_workspace"] == false

    SystemsRuntime.put_env(:salix_agent, :test_cmft_workspace_cached, true)

    assert {:ok, rebuilt} =
             RoundConfig.refresh_round_snapshot(
               router_id,
               Map.put(initial, :sentinel, :replaced),
               %{}
             )

    refute Map.has_key?(rebuilt, :sentinel)
    assert rebuilt.session_config.tool_disclosure["cmft_workspace"] == true

    # Unchanged true hint hits cache without rebuilding.
    assert {:ok, kept_true} =
             RoundConfig.refresh_round_snapshot(
               router_id,
               Map.put(rebuilt, :sentinel, :kept_true),
               %{}
             )

    assert kept_true[:sentinel] == :kept_true

    SystemsRuntime.put_env(:salix_agent, :test_cmft_workspace_cached, false)

    assert {:ok, unbound} =
             RoundConfig.refresh_round_snapshot(
               router_id,
               Map.put(rebuilt, :sentinel, :replaced_again),
               %{}
             )

    refute Map.has_key?(unbound, :sentinel)
    assert unbound.session_config.tool_disclosure["cmft_workspace"] == false
  end

  test "isolate_group_flags clears cmft_workspace and warm refresh does not thrash-rebuild", %{
    tenant_id: tenant_id
  } do
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, ToggleDispatcher)
    SystemsRuntime.put_env(:salix_agent, :test_cmft_workspace_cached, true)

    collab_group_id = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(collab_group_id, %{"purpose" => "collaboration"})

    %{"agent_id" => worker_id} =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, collab_group_id, %{
        "role" => "worker",
        "name" => "Collab Worker"
      })

    assert {:ok, snapshot} = RoundConfig.build_round_snapshot(worker_id, %{})
    assert snapshot.session_config.tool_disclosure["cmft_workspace"] == false

    assert {:ok, refreshed} =
             RoundConfig.refresh_round_snapshot(
               worker_id,
               Map.put(snapshot, :sentinel, :isolated_kept),
               %{}
             )

    assert refreshed[:sentinel] == :isolated_kept
    assert refreshed.session_config.tool_disclosure["cmft_workspace"] == false
  end
end
