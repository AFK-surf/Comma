defmodule SalixIM.Ports.CrossSwarmAsks do
  @moduledoc """
  Outbound port to CFT for cross-Swarm asks
  (`BridgeForTeams.CrossSwarmAsks`), which owns every ask and decides.

    * `task_settled/1`: the target Swarm's Task of an ask settled
      (`SalixIM.CrossSwarmAskTask`). `request` carries `"ask_id"`,
      `"group_id"`, `"conversation_id"`, `"status"` and `"draft"` (the
      Worker's last result only). `:ok`, or `{:error, reason}` to retry.
    * `decide/1`: a press on an approval card (`SalixIM.CrossSwarmAskCards`).
      `request` carries `"tenant_id"`, `"group_id"` and `"connect_id"` of the
      connect that received the press, `"operator_open_id"`, `"message_id"`,
      `"ask_id"` and `"decision"`. `{:ok, %{"view", "cards"}}`,
      `{:refused, reason}` (`:not_yours`, `:not_lead`, `:expired`,
      `:too_long`) or `{:error, reason}`, so the press can come again.
  """

  @callback task_settled(request :: map()) :: :ok | {:error, term()}
  @doc """
  Creates the read-only Worker `agent_id` that answers asks in Group
  `group_id` (`purpose` `cross_swarm_ask_worker`, hidden from product lists,
  `SalixAgent.CrossSwarmAskPolicy`), or answers the one that exists.
  """
  @callback ensure_worker(
              tenant_id :: String.t(),
              group_id :: String.t(),
              agent_id :: String.t()
            ) :: {:ok, map()} | {:error, term()}
  @callback decide(request :: map()) :: {:ok, map()} | {:refused, atom()} | {:error, term()}

  def task_settled(request), do: impl().task_settled(request)
  def decide(request), do: impl().decide(request)

  def ensure_worker(tenant_id, group_id, agent_id),
    do: impl().ensure_worker(tenant_id, group_id, agent_id)

  defp impl,
    do: SystemsRuntime.get_env(:salix_im, :cross_swarm_asks_mod, __MODULE__.Unconfigured)

  defmodule Unconfigured do
    @moduledoc false
    @behaviour SalixIM.Ports.CrossSwarmAsks

    # Without CFT there is no ask to settle: the Task's status publication
    # must not wait for one.
    @impl true
    def task_settled(_request), do: :ok

    @impl true
    def decide(_request), do: {:error, :cross_swarm_asks_not_configured}

    @impl true
    def ensure_worker(_tenant_id, _group_id, _agent_id),
      do: {:error, :cross_swarm_asks_not_configured}
  end
end
