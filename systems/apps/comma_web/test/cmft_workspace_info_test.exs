defmodule CommaWeb.CmftWorkspaceInfoTest do
  use SystemsClock.Case, async: false

  alias Comma.Ports.CmftControl
  alias Comma.Ports.CmftControl.Cache
  alias CommaWeb.ChannelBridge

  defmodule ForbiddenBft do
    def active_cmft_group_ids do
      notify(:active_cmft_group_ids)
      {:ok, MapSet.new()}
    end

    def resolve_cmft_project(group_id) do
      notify({:resolve_cmft_project, group_id})
      {:ok, :cloud}
    end

    defp notify(msg) do
      if pid = SystemsRuntime.get_env(:comma_web, :cmft_ws_info_test_pid) do
        send(pid, {:unexpected_bft_call, msg})
      end
    end
  end

  @envs [
    {:comma_core, :cmft_control_target_mod},
    {:comma_core, :cmft_control_bft_repo},
    {:comma_web, :cmft_ws_info_test_pid}
  ]

  setup do
    saved = Map.new(@envs, fn {app, key} -> {{app, key}, SystemsRuntime.get_env(app, key)} end)

    SystemsRuntime.put_env(:comma_core, :cmft_control_target_mod, ForbiddenBft)
    SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, Comma.TaskSupervisor)
    SystemsRuntime.put_env(:comma_web, :cmft_ws_info_test_pid, self())
    Cache.reset_all()

    on_exit(fn ->
      Enum.each(saved, fn
        {{app, key}, nil} -> SystemsRuntime.delete_env(app, key)
        {{app, key}, value} -> SystemsRuntime.put_env(app, key, value)
      end)

      Cache.reset_all()
    end)

    :ok
  end

  test "reads bound workspace state from ETS only with zero BFT RPCs" do
    future = SystemsClock.monotonic_time(:millisecond) + 60_000
    Cache.put_groups(future, MapSet.new(["grp_wo", "grp_full", "grp_station", "grp_unseen"]))
    Cache.note_workspace_mode("grp_wo", "workers_only")
    Cache.note_workspace_mode("grp_full", "full")
    Cache.note_workspace_mode("grp_station", nil)

    assert ChannelBridge.cmft_workspace_cached?("grp_wo") == true
    assert ChannelBridge.cmft_workspace_cached?("grp_full") == true
    assert CmftControl.cmft_workspace_cached?("grp_wo") == true
    assert ChannelBridge.cmft_workspace_cached?("grp_station") == false
    assert ChannelBridge.cmft_workspace_cached?("grp_unseen") == false
    assert ChannelBridge.cmft_workspace_cached?("grp_plain_cloud") == false
    assert ChannelBridge.cmft_workspace_cached?(nil) == false
    assert ChannelBridge.cmft_workspace_cached?("") == false

    # Mode change back to cloud immediately clears the cached hint.
    Cache.apply_mode_change("grp_wo", "cloud")
    assert ChannelBridge.cmft_workspace_cached?("grp_wo") == false

    # Expired TTL falls back to last_known_cmft_groups without triggering RPC.
    past = SystemsClock.monotonic_time(:millisecond) - 1
    Cache.put_groups(past, MapSet.new(["grp_full"]))
    assert ChannelBridge.cmft_workspace_cached?("grp_full") == true

    # Clearing workspace_mode (unbind) flips the hint back to false.
    Cache.note_workspace_mode("grp_full", nil)
    assert ChannelBridge.cmft_workspace_cached?("grp_full") == false

    refute_received {:unexpected_bft_call, _}
  end
end
