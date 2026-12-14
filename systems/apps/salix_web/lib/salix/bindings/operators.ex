defmodule Salix.Bindings.Operators do
  @moduledoc """
  Hands AI colleague events to CFT, which owns the profile
  (`BridgeForTeams.Operators`): a Slack connect whose OAuth install
  completed, which may start the colleague's Day 1
  (`BridgeForTeams.Operators.Reachability`).
  """

  require Logger

  # Named as literal atoms: Salix has no compile-time dependency on CFT.
  @digest_briefing :"Elixir.BridgeForTeams.Operators.DigestBriefing"
  @reachability :"Elixir.BridgeForTeams.Operators.Reachability"

  def seal_digest_schedule(schedule_id, payload, scheduled_for_ms) do
    if SystemsRuntime.Proc.ensure_loaded?(@digest_briefing),
      do: apply(@digest_briefing, :seal_schedule, [schedule_id, payload, scheduled_for_ms]),
      else: :none
  end

  def set_briefing_enabled(request) do
    if SystemsRuntime.Proc.ensure_loaded?(@digest_briefing),
      do: apply(@digest_briefing, :set_enabled, [request]),
      else: {:error, :bft_subsystem_unavailable}
  end

  def send_lead_briefing(request) do
    if SystemsRuntime.Proc.ensure_loaded?(@digest_briefing),
      do: apply(@digest_briefing, :send_briefing, [request]),
      else: {:error, :bft_subsystem_unavailable}
  end

  def lead_slack_user?(tenant_id, group_id, connect_id, user_id) do
    if SystemsRuntime.Proc.ensure_loaded?(@digest_briefing),
      do: apply(@digest_briefing, :lead_slack_user?, [tenant_id, group_id, connect_id, user_id]),
      else: false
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
