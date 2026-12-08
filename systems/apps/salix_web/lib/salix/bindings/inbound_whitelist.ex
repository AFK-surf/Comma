defmodule Salix.Bindings.InboundWhitelist do
  @moduledoc """
  Adds an approved person to a `"standard"` Group's inbound whitelist, and
  hands a lead's card decision to CFT's audit (`BridgeForTeams.InboundAccessAudit`).
  """

  @behaviour SalixIM.Ports.InboundWhitelist

  # Named as a literal atom: Salix has no compile-time dependency on CFT.
  @audit :"Elixir.BridgeForTeams.InboundAccessAudit"

  @impl true
  def add_member(group_id, key),
    do: Salix.Control.Groups.add_inbound_whitelist_member(group_id, key)

  @impl true
  def record_decision(group_id, facts) do
    if SystemsRuntime.Proc.ensure_loaded?(@audit),
      do: @audit.card_decision(group_id, facts)

    :ok
  end
end
