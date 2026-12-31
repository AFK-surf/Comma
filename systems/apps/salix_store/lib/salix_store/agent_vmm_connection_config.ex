defmodule SalixStore.AgentVMMConnectionConfig do
  @moduledoc """
  Legacy `:7443` gateway connection configuration issuance is retired.

  Pinned `agent-vmm-host` binaries reject non-v1 gateway configs; hosts must
  upgrade and connect over `station_vmm` (`/v1/connect`) instead of claiming a
  legacy gateway bundle.
  """

  @doc "Always returns `{:error, :legacy_gateway_retired}`."
  def issue(_registration), do: {:error, :legacy_gateway_retired}
end
