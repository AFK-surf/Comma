defmodule BridgeForTeams.Auth.OIDC.URLPolicy do
  @moduledoc """
  URL syntax and outbound DNS/IP pinning policy for generic OIDC connections.

  Blocks non-HTTPS schemes, userinfo, fragments, localhost/local domains, and
  private/loopback/link-local/metadata/reserved IPv4 and IPv6 addresses.
  """

  import Bitwise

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
          {:ok,
           %{
             url: String.t(),
             host_header: String.t(),
             connect_options: keyword(),
             inet6: boolean()
           }}
          | {:error, atom()}
  def resolve_public_https(url) when is_binary(url) do
    with :ok <- validate_endpoint_syntax(url),
         uri = URI.parse(url),
         {:ok, address} <- resolve_public_address(uri.host) do
      {:ok,
       %{
         url: pinned_url(uri, address),
         host_header: host_header(uri),
         connect_options: [hostname: uri.host],
         inet6: tuple_size(address) == 8
       }}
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

        private_hostname?(uri.host) ->
          {:error, :disallowed_host}

        disallowed_ip_literal?(uri.host) ->
          {:error, :disallowed_host}

        true ->
          :ok
      end
    end
  end

  defp private_hostname?(host) do
    normalized = host |> String.downcase() |> String.trim_trailing(".")

    normalized in ["localhost", "localhost.localdomain"] or
      String.ends_with?(normalized, ".localhost") or
      String.ends_with?(normalized, ".local")
  end

  defp disallowed_ip_literal?(host) do
    case parse_ip_literal(host) do
      {:ok, address} -> private_address?(address)
      :error -> false
    end
  end

  defp parse_ip_literal(host) do
    unbracketed =
      host
      |> String.trim_leading("[")
      |> String.trim_trailing("]")

    case :inet.parse_address(to_charlist(unbracketed)) do
      {:ok, address} -> {:ok, address}
      _ -> :error
    end
  end

  defp resolve_public_address(host) do
    case parse_ip_literal(host) do
      {:ok, address} ->
        if private_address?(address) do
          {:error, :disallowed_host}
        else
          {:ok, address}
        end

      :error ->
        lookup_public_address(host)
    end
  end

  defp lookup_public_address(host) do
    charlist_host = to_charlist(host)

    addresses =
      [:inet, :inet6]
      |> Enum.flat_map(fn family ->
        case resolver().getaddrs(charlist_host, family) do
          {:ok, addrs} -> addrs
          _ -> []
        end
      end)
      |> Enum.uniq()

    cond do
      addresses == [] ->
        {:error, :dns_resolution_failed}

      Enum.any?(addresses, &private_address?/1) ->
        {:error, :disallowed_host}

      true ->
        {:ok, prefer_ipv4(addresses)}
    end
  rescue
    _ -> {:error, :dns_resolution_failed}
  end

  defp resolver do
    SystemsRuntime.get_env(:bridge_for_teams_core, :oidc_dns_resolver, :inet)
  end

  defp prefer_ipv4(addresses) do
    Enum.find(addresses, &(tuple_size(&1) == 4)) || List.first(addresses)
  end

  defp pinned_url(uri, address) do
    host = address |> address_uri_host() |> authority_host()
    port = if uri.port, do: ":" <> Integer.to_string(uri.port), else: ""
    path = uri.path || ""
    query = if uri.query, do: "?" <> uri.query, else: ""

    uri.scheme <> "://" <> host <> port <> path <> query
  end

  defp address_uri_host(address) do
    address
    |> :inet.ntoa()
    |> to_string()
  end

  defp host_header(uri) do
    host = authority_host(uri.host)

    case explicit_port(uri) do
      nil -> host
      port -> host <> ":" <> Integer.to_string(port)
    end
  end

  defp explicit_port(uri) do
    cond do
      not is_integer(uri.port) -> nil
      uri.port == URI.default_port(uri.scheme) -> nil
      true -> uri.port
    end
  end

  defp authority_host(host) when is_binary(host) do
    if String.contains?(host, ":") and not String.starts_with?(host, "[") do
      "[" <> host <> "]"
    else
      host
    end
  end

  defp private_address?({0, _, _, _}), do: true
  defp private_address?({10, _, _, _}), do: true
  defp private_address?({127, _, _, _}), do: true
  defp private_address?({169, 254, _, _}), do: true
  defp private_address?({172, second, _, _}) when second >= 16 and second <= 31, do: true
  defp private_address?({192, 168, _, _}), do: true
  defp private_address?({100, second, _, _}) when second >= 64 and second <= 127, do: true
  defp private_address?({192, 0, 0, _}), do: true
  defp private_address?({192, 0, 2, _}), do: true
  defp private_address?({192, 88, 99, _}), do: true
  defp private_address?({198, second, _, _}) when second in [18, 19], do: true
  defp private_address?({198, 51, 100, _}), do: true
  defp private_address?({203, 0, 113, _}), do: true
  defp private_address?({first, _, _, _}) when first >= 224, do: true
  defp private_address?({0, 0, 0, 0, 0, 0, _, _}), do: true
  defp private_address?({0, 0, 0, 0, 0, 0xFFFF, a, b}), do: private_address?(ipv4_mapped(a, b))
  defp private_address?({0x0064, 0xFF9B, 0, 0, 0, 0, _, _}), do: true
  defp private_address?({0x0064, 0xFF9B, 1, _, _, _, _, _}), do: true
  defp private_address?({0x0100, 0, 0, 0, _, _, _, _}), do: true
  defp private_address?({0x2001, 0x0002, 0, _, _, _, _, _}), do: true
  defp private_address?({0x2001, 0x0DB8, _, _, _, _, _, _}), do: true
  defp private_address?({0x2002, _, _, _, _, _, _, _}), do: true
  defp private_address?({first, _, _, _, _, _, _, _}) when (first &&& 0xFE00) == 0xFC00, do: true
  defp private_address?({first, _, _, _, _, _, _, _}) when (first &&& 0xFFC0) == 0xFE80, do: true
  defp private_address?({first, _, _, _, _, _, _, _}) when (first &&& 0xFF00) == 0xFF00, do: true
  defp private_address?(_address), do: false

  defp ipv4_mapped(a, b), do: {a >>> 8, a &&& 0xFF, b >>> 8, b &&& 0xFF}
end
