defmodule SalixAgent.Egress.Destination do
  @moduledoc """
  Public-destination policy for tools that open connections from the
  platform's own network position (`web.http_request`, `ssh.*`).

  Delegates RFC 6890 / IPv6 embedded address and internal-name validation to
  `SalixStore.Net.PublicHostPolicy`.
  """

  alias SalixStore.Net.PublicHostPolicy

  @type error :: PublicHostPolicy.resolve_error()

  @doc "Resolve `host` to the addresses a connection may use, IPv4 first."
  @spec resolve(String.t(), keyword()) :: {:ok, [:inet.ip_address()]} | {:error, error()}
  def resolve(host, opts \\ []) when is_binary(host) do
    resolver = SystemsRuntime.get_env(:salix_agent, :resolver, :inet)
    PublicHostPolicy.resolve_addresses(host, Keyword.put_new(opts, :resolver, resolver))
  end

  @doc "Whether a name is an internal name (`localhost`, `*.internal`, ...)."
  @spec blocked_name?(String.t()) :: boolean()
  defdelegate blocked_name?(host), to: PublicHostPolicy

  @doc "Whether an `:inet` address tuple lies outside global unicast space."
  @spec blocked_address?(:inet.ip_address()) :: boolean()
  defdelegate blocked_address?(address), to: PublicHostPolicy
end
