defmodule SalixIM.Ports.CxoDreaming do
  @moduledoc """
  Outbound port for the offline Dreaming Tasks of a `"cxo"` Group
  (`SalixIM.TaskPlacement.create_cxo_dreaming_task_conversation/4`).

    * `ensure_worker/3`: creates the Dreaming Worker `agent_id` of Group
      `group_id` (`purpose` `cxo_dreaming_worker`, hidden from product lists,
      `SalixAgent.CxoDreamingPolicy`), or answers the one that exists.
  """

  @callback ensure_worker(
              tenant_id :: String.t(),
              group_id :: String.t(),
              agent_id :: String.t()
            ) :: {:ok, map()} | {:error, term()}

  def ensure_worker(tenant_id, group_id, agent_id),
    do: impl().ensure_worker(tenant_id, group_id, agent_id)

  defp impl, do: SystemsRuntime.get_env(:salix_im, :cxo_dreaming_mod, __MODULE__.Unconfigured)

  defmodule Unconfigured do
    @moduledoc false
    @behaviour SalixIM.Ports.CxoDreaming

    @impl true
    def ensure_worker(_tenant_id, _group_id, _agent_id),
      do: {:error, :cxo_dreaming_not_configured}
  end
end
