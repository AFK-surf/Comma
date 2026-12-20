defmodule SystemsRuntime.Test.OpenDestination do
  @moduledoc """
  A permissive stand-in for `SalixAgent.Egress.Destination` in tests, where an
  endpoint is served from this machine (a local Bandit or ThousandIsland
  listener): every host resolves, nothing is blocked. The egress policy itself
  is tested where it lives, and a test that needs the real refusal sets the
  production module back:

      Application.put_env(:salix_agent, :egress_destination, SalixAgent.Egress.Destination)

      config :salix_agent, egress_destination: SystemsRuntime.Test.OpenDestination
  """

  @doc "As `SalixAgent.Egress.Destination.resolve/2`."
  def resolve(_host, _opts \\ []), do: {:ok, [{127, 0, 0, 1}]}

  @doc "As `SalixAgent.Egress.Destination.blocked_name?/1`."
  def blocked_name?(_host), do: false

  @doc "As `SalixAgent.Egress.Destination.blocked_address?/1`."
  def blocked_address?(_address), do: false
end
