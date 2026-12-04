defmodule SalixAgent.CmftPrewarmTest do
  # A delivery builds its cloud round configuration ahead only for an agent
  # that runs its Session in the cloud: in a `workers_only` Swarm the Router
  # does, its Workers do not.
  use SystemsClock.Case, async: false

  # A `workers_only` Swarm as a node's cache knows it: the group is in CMFT
  # mode and its Workers run on the machine. The stage takes every delivery
  # itself, so no Session actor adopts a prewarm.
  defmodule Swarm do
    def runs_on_cmft_cached?(_group_id, role), do: role != "router"

    def maybe_dispatch_staged_delivery(_agent_id, _entry, _opts),
      do: {:handled, {:ok, :committed, []}}
  end

  setup do
    previous = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, Swarm)
    SalixAgent.TestSupport.stop_all_agents()

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = SalixStore.Ids.new_group_id(tenant)
    SalixAgent.TestSupport.create_control_group!(group)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "role" => "router",
        "name" => "Router"
      })

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "role" => "worker",
        "name" => "Worker"
      })

    on_exit(fn ->
      SalixAgent.RoundConfigPrewarm.discard(router["agent_id"])
      SalixAgent.RoundConfigPrewarm.discard(worker["agent_id"])

      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :cmft_inbound_dispatcher)
    end)

    %{router: router, worker: worker}
  end

  defp prewarmed?(agent_id),
    do: SystemsRuntime.ETS.lookup(SalixAgent.RoundConfigPrewarm, agent_id) != []

  test "a workers_only Router is prewarmed and a Worker on the machine is not", %{
    router: router,
    worker: worker
  } do
    assert {:ok, _} =
             SalixAgent.deliver(
               router["agent_id"],
               %{session_id: router["router_session_id"], kind: "user", content: "hi"},
               source_message_id: "src_router_prewarm"
             )

    assert {:ok, _} =
             SalixAgent.deliver(
               worker["agent_id"],
               %{session_id: SalixStore.Ids.new_session_id(), kind: "user", content: "hi"},
               source_message_id: "src_worker_prewarm"
             )

    assert prewarmed?(router["agent_id"])
    refute prewarmed?(worker["agent_id"])
  end
end
