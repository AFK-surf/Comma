defmodule SalixMCP.URLPolicy do
  @moduledoc """
  Public HTTP/HTTPS URL validation and DNS pinning for MCP servers, link
  previews, and custom OAuth endpoints.

  Delegates RFC 6890 / IPv6 embedded address, internal-name validation, and
  pinned target construction to `SalixStore.Net.PublicHostPolicy`.
  """

  alias SalixStore.Net.PublicHostPolicy

  def validate_public_http_url(url) do
    case public_http_target(url) do
      {:ok, _target} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def public_http_target(url) do
    uri = URI.parse(to_string(url || ""))

    with :ok <- validate_http_uri(uri),
         {:ok, address} <- address_for_uri(uri) do
      {:ok, PublicHostPolicy.pinned_target(uri, address)}
    end
  end

  defp validate_http_uri(uri) do
    allow_private? = allowlisted_private_target?(uri) or allow_private_http_targets?()

    cond do
      uri.scheme not in ["http", "https"] ->
        {:error, {:bad_request, "MCP URL must use http or https"}}

      not is_binary(uri.host) or uri.host == "" ->
        {:error, {:bad_request, "MCP URL must include a host"}}

      is_binary(uri.userinfo) and uri.userinfo != "" ->
        {:error, {:bad_request, "MCP URL must not include userinfo"}}

      not allow_private? and PublicHostPolicy.blocked_name?(uri.host) ->
        {:error, {:bad_request, "MCP URL host is not allowed from server placement"}}

      true ->
        :ok
    end
  end

  defp address_for_uri(uri) do
    allow_private? = allowlisted_private_target?(uri) or allow_private_http_targets?()

    case PublicHostPolicy.resolve_addresses(uri.host,
           allow_private: allow_private?,
           resolver: resolver()
         ) do
      {:ok, [address | _]} ->
        {:ok, address}

      {:error, {:blocked_name, _}} ->
        {:error, {:bad_request, "MCP URL host is not allowed from server placement"}}

      {:error, {:blocked_address, _, _}} ->
        {:error, {:bad_request, "MCP URL host is not allowed from server placement"}}

      {:error, {:unresolved, _}} ->
        {:error, {:bad_request, "MCP URL host could not be resolved"}}
    end
  end

  defp allowlisted_private_target?(%URI{scheme: "http", host: host} = uri)
       when host in ["127.0.0.1", "localhost"] do
    url = URI.to_string(uri)

    :salix_mcp
    |> SystemsRuntime.get_env(:private_http_target_allowlist, [])
    |> List.wrap()
    |> Enum.any?(&(&1 == url))
  end

  defp allowlisted_private_target?(_uri), do: false

  # `:inet`, or a test's stand-in (SystemsRuntime.Test.NoDNS).
  defp resolver, do: SystemsRuntime.get_env(:salix_mcp, :resolver, :inet)

  defp allow_private_http_targets? do
    SystemsRuntime.get_env(:salix_mcp, :allow_private_http_targets, false) == true
  end
end
