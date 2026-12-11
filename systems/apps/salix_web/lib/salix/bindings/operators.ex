defmodule Salix.Bindings.Operators do
  @moduledoc """
  Hands AI colleague events to CFT, which owns the profile
  (`BridgeForTeams.Operators`): the lead's probation decision from the
  Router's `swarm.decide_probation` (`SalixAgent.Tools.OperatorProbation`,
  `:salix_agent, :operator_probation_mod`), and a Slack connect whose OAuth
  install completed, which may start the colleague's Day 1
  (`BridgeForTeams.Operators.Reachability`).
  """

  require Logger

  # Named as literal atoms: Salix has no compile-time dependency on CFT.
  @probation_chat :"Elixir.BridgeForTeams.Operators.ProbationChat"
  @reachability :"Elixir.BridgeForTeams.Operators.Reachability"

  def decide_probation(request) do
    if SystemsRuntime.Proc.ensure_loaded?(@probation_chat),
      do: apply(@probation_chat, :decide, [request]),
      else: {:error, :bft_subsystem_unavailable}
  end

  @doc "A Slack connect of Group `group_id` finished its install. Never raises."
  def connect_ready(tenant_id, group_id, provider) do
    if SystemsRuntime.Proc.ensure_loaded?(@reachability) do
      case apply(@reachability, :connect_ready, [tenant_id, group_id, provider]) do
        :ok -> :ok
        other -> Logger.warning("operator_connect_ready_failed #{inspect(other)}")
      end
    end

    :ok
  rescue
    exception ->
      Logger.warning("operator_connect_ready_failed #{inspect(exception.__struct__)}")
      :ok
  end
end
