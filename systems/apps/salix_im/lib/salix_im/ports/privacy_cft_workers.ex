defmodule SalixIM.Ports.PrivacyCftWorkers do
  @moduledoc """
  Outbound port for the Worker of one chat of a `privacy` Group
  (`SalixIM.PrivacyCftRouter`). The configured binding creates the Worker
  Agent (`purpose` `privacy_cft_worker`, hidden from product lists) and
  archives it.
  """

  @doc """
  Creates the Worker `agent_id` in Group `group_id`, or answers the one that
  exists. `attrs` carries `"name"` and `"system_prompt"`.
  """
  @callback ensure_worker(
              tenant_id :: String.t(),
              group_id :: String.t(),
              agent_id :: String.t(),
              attrs :: map()
            ) :: {:ok, map()} | {:error, term()}

  @doc "Archives the Worker. A Worker already archived, or gone, is `:ok`."
  @callback archive_worker(agent_id :: String.t()) :: :ok | {:error, term()}

  def ensure_worker(tenant_id, group_id, agent_id, attrs),
    do: impl().ensure_worker(tenant_id, group_id, agent_id, attrs)

  def archive_worker(agent_id), do: impl().archive_worker(agent_id)

  defp impl,
    do: SystemsRuntime.get_env(:salix_im, :privacy_cft_workers_mod, __MODULE__.Unconfigured)

  defmodule Unconfigured do
    @moduledoc false
    @behaviour SalixIM.Ports.PrivacyCftWorkers

    @impl true
    def ensure_worker(_tenant_id, _group_id, _agent_id, _attrs),
      do: {:error, :privacy_cft_workers_not_configured}

    @impl true
    def archive_worker(_agent_id), do: {:error, :privacy_cft_workers_not_configured}
  end
end
