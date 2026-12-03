defmodule Salix.Bindings.InboundWhitelist do
  @moduledoc "Adds an approved person to a `\"standard\"` Group's inbound whitelist."

  @behaviour SalixIM.Ports.InboundWhitelist

  @impl true
  def add_member(group_id, key),
    do: Salix.Control.Groups.add_inbound_whitelist_member(group_id, key)
end
