defmodule SalixIM.Ports.GroupTriageWorkers do
  @moduledoc """
  Makes the read-only Worker that investigates group triage batches of a
  Group in private (`SalixIM.TaskPlacement.create_group_triage_task_conversation/4`).
  """

  @doc """
  Creates the Worker `agent_id` of Group `group_id` (`purpose`
  `group_triage_worker`, hidden from product lists,
  `SalixAgent.GroupTriagePolicy`), or answers the one that exists.
  """
  @callback ensure_worker(
              tenant_id :: String.t(),
              group_id :: String.t(),
              agent_id :: String.t()
            ) :: {:ok, map()} | {:error, term()}

  def ensure_worker(tenant_id, group_id, agent_id),
    do: impl().ensure_worker(tenant_id, group_id, agent_id)

  defp impl,
    do: SystemsRuntime.get_env(:salix_im, :group_triage_workers_mod, __MODULE__.Unconfigured)

  defmodule Unconfigured do
    @moduledoc false
    @behaviour SalixIM.Ports.GroupTriageWorkers

    @impl true
    def ensure_worker(_tenant_id, _group_id, _agent_id),
      do: {:error, :group_triage_workers_not_configured}
  end
end
