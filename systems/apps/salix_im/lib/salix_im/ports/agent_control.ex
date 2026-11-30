defmodule SalixIM.Ports.AgentControl do
  @moduledoc """
  Outbound port used by SalixIM when an inbound IM control command has to read
  or steer an agent runtime directly, instead of going through the agent loop.

  `SalixIM.Ports.AgentDelivery` stages work *for* the agent to do. This port is
  the opposite direction: the caller is asking the runtime about itself
  (`session_status/2`) or asking it to perform a runtime-owned maintenance
  operation (`handover_session/3`, `set_handover_cold_cache/3`, or the
  dashboard-shared `switch_router_session/3`). None appends
  anything to the session transcript as user input.
  """

  @callback switch_router_session(
              agent_id :: String.t(),
              tenant_id :: String.t(),
              expected_session_id :: String.t()
            ) ::
              {:ok, map()} | {:error, term()}

  @spec switch_router_session(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def switch_router_session(agent_id, tenant_id, expected_session_id),
    do: impl().switch_router_session(agent_id, tenant_id, expected_session_id)

  @callback session_status(agent_id :: String.t(), session_id :: String.t()) ::
              {:ok, map()} | {:error, term()}

  @callback handover_session(
              agent_id :: String.t(),
              session_id :: String.t(),
              mode :: String.t()
            ) :: {:ok, map()} | {:error, term()}

  @callback set_handover_cold_cache(
              agent_id :: String.t(),
              session_id :: String.t(),
              choice :: boolean() | nil
            ) :: {:ok, map()} | {:error, term()}

  @spec session_status(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def session_status(agent_id, session_id), do: impl().session_status(agent_id, session_id)

  @doc "Start a new context generation of the Session (`mode` `\"afresh\"` or `\"clear\"`)."
  @spec handover_session(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def handover_session(agent_id, session_id, mode),
    do: impl().handover_session(agent_id, session_id, mode)

  @spec set_handover_cold_cache(String.t(), String.t(), boolean() | nil) ::
          {:ok, map()} | {:error, term()}
  def set_handover_cold_cache(agent_id, session_id, choice),
    do: impl().set_handover_cold_cache(agent_id, session_id, choice)

  defp impl, do: SystemsRuntime.get_env(:salix_im, :agent_control_mod, __MODULE__.Unconfigured)

  defmodule Unconfigured do
    @moduledoc false
    @behaviour SalixIM.Ports.AgentControl

    @impl true
    def switch_router_session(_agent_id, _tenant_id, _expected_session_id),
      do: {:error, :agent_control_not_configured}

    @impl true
    def session_status(_agent_id, _session_id), do: {:error, :agent_control_not_configured}

    @impl true
    def handover_session(_agent_id, _session_id, _mode),
      do: {:error, :agent_control_not_configured}

    @impl true
    def set_handover_cold_cache(_agent_id, _session_id, _choice),
      do: {:error, :agent_control_not_configured}
  end
end
