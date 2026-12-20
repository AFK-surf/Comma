defmodule BridgeForTeams.Auth.OIDC.URLPolicy do
  @moduledoc """
  URL syntax and outbound DNS/IP pinning policy for generic OIDC connections.

  Delegates RFC 6890 / IPv6 embedded address, internal-name validation, and
  pinned target construction to `SalixStore.Net.PublicHostPolicy`.
  """

  alias SalixStore.Net.PublicHostPolicy

  @doc """
  Validate an OIDC issuer URL syntactically (no external DNS lookup).
  Requires absolute `https://` URL with non-empty public host and no userinfo,
  query, or fragment.
  """
  @spec validate_issuer_syntax(term()) :: :ok | {:error, atom()}
  def validate_issuer_syntax(url) when is_binary(url) do
    validate_https_syntax(url, allow_query?: false)
  end

  def validate_issuer_syntax(_url), do: {:error, :invalid_url}

  @doc """
  Validate an OIDC endpoint URL (`authorization_endpoint`, `token_endpoint`,
  `jwks_uri`) syntactically. Same rules as `validate_issuer_syntax/1`, except
  a query string is permitted.
  """
  @spec validate_endpoint_syntax(term()) :: :ok | {:error, atom()}
  def validate_endpoint_syntax(url) when is_binary(url) do
    validate_https_syntax(url, allow_query?: true)
  end

  def validate_endpoint_syntax(_url), do: {:error, :invalid_url}

  @doc """
  Validate an outbound HTTPS OIDC endpoint URL, resolve its DNS addresses,
  reject any private/reserved address, and return a pinned IP target with the
  original `Host` header and TLS SNI hostname.
  """
  @spec resolve_public_https(term()) ::
          {:ok, PublicHostPolicy.pinned_target()} | {:error, atom()}
  def resolve_public_https(url) when is_binary(url) do
    with :ok <- validate_endpoint_syntax(url),
         uri = URI.parse(url),
         {:ok, [address | _]} <- resolve_public_addresses(uri.host) do
      {:ok, PublicHostPolicy.pinned_target(uri, address)}
    end
  end

  def resolve_public_https(_url), do: {:error, :invalid_url}

  defp validate_https_syntax(url, opts) do
    allow_query? = Keyword.get(opts, :allow_query?, false)
    trimmed = String.trim(url)

    if trimmed == "" or trimmed != url do
      {:error, :invalid_url}
    else
      uri = URI.parse(url)

      cond do
        uri.scheme != "https" ->
          {:error, :https_required}

        not is_binary(uri.host) or uri.host == "" ->
          {:error, :missing_host}

        is_binary(uri.userinfo) and uri.userinfo != "" ->
          {:error, :userinfo_not_allowed}

        not allow_query? and not is_nil(uri.query) ->
          {:error, :query_not_allowed}

        not is_nil(uri.fragment) ->
          {:error, :fragment_not_allowed}

        PublicHostPolicy.blocked_name?(uri.host) ->
          {:error, :disallowed_host}

        disallowed_ip_literal?(uri.host) ->
          {:error, :disallowed_host}

        true ->
          :ok
      end
    end
  end

  defp disallowed_ip_literal?(host) do
    case PublicHostPolicy.parse_ip_literal(host) do
      {:ok, address} -> PublicHostPolicy.blocked_address?(address)
      :error -> false
    end
  end

  defp resolve_public_addresses(host) do
    case PublicHostPolicy.resolve_addresses(host, resolver: resolver()) do
      {:ok, addresses} -> {:ok, addresses}
      {:error, {:blocked_name, _}} -> {:error, :disallowed_host}
      {:error, {:blocked_address, _, _}} -> {:error, :disallowed_host}
      {:error, {:unresolved, _}} -> {:error, :dns_resolution_failed}
    end
  end

  defp resolver do
    SystemsRuntime.get_env(:bridge_for_teams_core, :oidc_dns_resolver, :inet)
  end
end
