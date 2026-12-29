defmodule SalixIM.Ports.GroupSchedules do
  @moduledoc """
  Read-only access to a Group's Schedules and Background Loops for
  `SalixIM.ControlCommand`.

  `salix_im` does not depend on `salix_cluster` or `salix_agent`, so the
  composition root (`Salix.App`) binds this port under
  `config :salix_im, :group_schedules_mod`.
  """

  @callback list_schedules(agent_ids :: [String.t()], group_id :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @callback list_loops(agent_ids :: [String.t()], group_id :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @spec list_schedules([String.t()], String.t()) :: {:ok, [map()]} | {:error, term()}
  def list_schedules(agent_ids, group_id) when is_list(agent_ids) and is_binary(group_id),
    do: impl().list_schedules(agent_ids, group_id)

  @spec list_loops([String.t()], String.t()) :: {:ok, [map()]} | {:error, term()}
  def list_loops(agent_ids, group_id) when is_list(agent_ids) and is_binary(group_id),
    do: impl().list_loops(agent_ids, group_id)

  defp impl, do: SystemsRuntime.get_env(:salix_im, :group_schedules_mod, __MODULE__.Unconfigured)

  defmodule Unconfigured do
    @moduledoc false
    @behaviour SalixIM.Ports.GroupSchedules

    @impl true
    def list_schedules(_agent_ids, _group_id), do: {:error, :schedules_unavailable}

    @impl true
    def list_loops(_agent_ids, _group_id), do: {:error, :loops_unavailable}
  end
end
