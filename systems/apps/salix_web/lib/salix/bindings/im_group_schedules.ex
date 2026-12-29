defmodule Salix.Bindings.IMGroupSchedules do
  @moduledoc false

  @behaviour SalixIM.Ports.GroupSchedules

  @impl true
  def list_schedules(agent_ids, group_id),
    do: SalixCluster.Schedules.list_for_owners(agent_ids, group_id)

  @impl true
  def list_loops(agent_ids, group_id),
    do: SalixAgent.Loops.list_for_owners(agent_ids, group_id, live_only: true)
end
