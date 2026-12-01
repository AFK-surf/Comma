defmodule SalixStore.StationRuntime do
  @moduledoc """
  Runtime support for Salix-managed Task stations. Subscription sources name
  their runtime. API keys use the protocol each type of station profile
  accepts, including the profile lent through the platform model proxy.
  """

  @runtimes ~w(codex claude)
  @account_keys %{"anthropic" => "claude"}
  @platform_keys %{"responses" => "codex"}

  def supported, do: @runtimes
  defguard is_supported(runtime) when runtime in @runtimes

  def account_key_protocols, do: Map.keys(@account_keys)
  def account_key_runtime(protocol), do: @account_keys[protocol]

  def account_key_protocol(runtime) do
    Enum.find_value(@account_keys, fn {protocol, supported} ->
      if runtime == supported, do: protocol
    end)
  end

  def platform_runtime(protocol), do: @platform_keys[protocol]
end
