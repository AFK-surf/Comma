defmodule SalixStore.Net.PublicHostPolicy do
  @moduledoc """
  Single-authority public-destination SSRF policy (RFC 6890 + IPv6 embedded
  address checks + internal hostname blocking) and DNS-pinned HTTP target
  builder.

  A host must resolve only to global unicast addresses. Loopback, private
  (RFC 1918), link-local/metadata, carrier-grade NAT, benchmarking,
  documentation, multicast, unspecified, reserved, IPv4-compatible (`::/96`),
  IPv4-mapped (`::ffff:0:0/96`), IPv4-translated (`::ffff:0:0:0/96`),
  NAT64 (`64:ff9b::/96`, `64:ff9b:1::/48`), discard (`100::/64`), and 6to4
  (`2002::/16`) ranges are refused, as are `localhost`,
  `localhost.localdomain`, `*.localhost`, `*.local`, `*.internal`, `*.svc`,
  and `*.cluster.local` names (with trailing dots normalized).
  """

  import Bitwise

  @blocked_host_names ~w(localhost localhost.localdomain)
  @blocked_host_suffixes ~w(.localhost .local .internal .svc .cluster.local)

  @type resolve_error ::
          {:blocked_name, String.t()}
          | {:blocked_address, String.t(), :inet.ip_address()}
          | {:unresolved, String.t()}

  @type pinned_target :: %{
          url: String.t(),
          host_header: String.t(),
          connect_options: keyword(),
          inet6: boolean()
        }

  @doc "Whether a hostname is an internal/reserved name (trailing dots normalized)."
  @spec blocked_name?(String.t()) :: boolean()
  def blocked_name?(host) when is_binary(host) do
    name = host |> String.trim() |> String.downcase() |> String.trim_trailing(".")

    name in @blocked_host_names or
      Enum.any?(@blocked_host_suffixes, &String.ends_with?(name, &1))
  end

  @doc "Parses an IPv4 or IPv6 literal (with optional `[...]` brackets)."
  @spec parse_ip_literal(String.t()) :: {:ok, :inet.ip_address()} | :error
  def parse_ip_literal(host) when is_binary(host) do
    unbracketed =
      host
      |> String.trim()
      |> String.trim_leading("[")
      |> String.trim_trailing("]")

    case :inet.parse_address(String.to_charlist(unbracketed)) do
      {:ok, address} -> {:ok, address}
      _ -> :error
    end
  end

  @doc "Whether an `:inet` address tuple lies outside global unicast space (RFC 6890)."
  @spec blocked_address?(:inet.ip_address()) :: boolean()
  def blocked_address?({a, b, c, _d}) do
    cond do
      a == 0 -> true
      a == 10 -> true
      a == 100 and b in 64..127 -> true
      a == 127 -> true
      a == 169 and b == 254 -> true
      a == 172 and b in 16..31 -> true
      a == 192 and b == 0 and c in [0, 2] -> true
      a == 192 and b == 88 and c == 99 -> true
      a == 192 and b == 168 -> true
      a == 198 and b in 18..19 -> true
      a == 198 and b == 51 and c == 100 -> true
      a == 203 and b == 0 and c == 113 -> true
      a >= 224 -> true
      true -> false
    end
  end

  # IPv4-mapped (::ffff:a.b.c.d) is judged by the embedded IPv4 address.
  def blocked_address?({0, 0, 0, 0, 0, 0xFFFF, g, h}),
    do: blocked_address?(embedded_v4(g, h))

  # IETF Protocol Assignments (2001::/23: Teredo, Benchmarking, ORCHIDv2, etc.),
  # Documentation (2001:db8::/32, RFC 3849; 3fff::/20, RFC 9637), and 6to4 (2002::/16, RFC 3056).
  def blocked_address?({0x2001, b, _, _, _, _, _, _}) when b in 0x0000..0x01FF, do: true
  def blocked_address?({0x2001, 0x0DB8, _, _, _, _, _, _}), do: true
  def blocked_address?({0x2002, _, _, _, _, _, _, _}), do: true
  def blocked_address?({0x3FFF, b, _, _, _, _, _, _}) when b in 0x0000..0x0FFF, do: true

  # Only Global Unicast (2000::/3) outside the reserved ranges above is routable public IPv6.
  # Everything else (::/128, ::1, ::a.b.c.d, ::ffff:0:0/96, 64:ff9b::/96, 64:ff9b:1::/48,
  # 100::/64, 5f00::/16, fc00::/7, fe80::/10, fec0::/10, ff00::/8, etc.) is blocked.
  def blocked_address?({a, _, _, _, _, _, _, _}) when a in 0x2000..0x3FFF, do: false
  def blocked_address?({_, _, _, _, _, _, _, _}), do: true

  def blocked_address?(_other), do: true

  @doc """
  Resolves `host` to allowed IP addresses (IPv4 first).

  Options:
    * `:allow_private` — when `true` (tests only), skips name and address checks.
    * `:resolver` — module implementing `getaddrs/2` (defaults to `:inet`).
  """
  @spec resolve_addresses(String.t(), keyword()) ::
          {:ok, [:inet.ip_address()]} | {:error, resolve_error()}
  def resolve_addresses(host, opts \\ []) when is_binary(host) do
    allow_private? = Keyword.get(opts, :allow_private, false) == true
    resolver = Keyword.get(opts, :resolver, :inet)

    if allow_private? do
      lookup_all(host, resolver)
    else
      if blocked_name?(host) do
        {:error, {:blocked_name, host}}
      else
        with {:ok, addresses} <- lookup_all(host, resolver) do
          case Enum.find(addresses, &blocked_address?/1) do
            nil -> {:ok, addresses}
            address -> {:error, {:blocked_address, host, address}}
          end
        end
      end
    end
  end

  @doc "Builds a DNS-pinned HTTP target map preserving original `Host` header and TLS SNI."
  @spec pinned_target(URI.t(), :inet.ip_address()) :: pinned_target()
  def pinned_target(%URI{} = uri, address) do
    %{
      url: pinned_url(uri, address),
      host_header: host_header(uri),
      connect_options: [hostname: uri.host],
      inet6: tuple_size(address) == 8
    }
  end

  defp lookup_all(host, resolver) do
    case parse_ip_literal(host) do
      {:ok, address} ->
        {:ok, [address]}

      :error ->
        chars = String.to_charlist(host)

        addresses =
          (lookup(resolver, chars, :inet) ++ lookup(resolver, chars, :inet6))
          |> Enum.uniq()

        case addresses do
          [] -> {:error, {:unresolved, host}}
          list -> {:ok, list}
        end
    end
  rescue
    _ -> {:error, {:unresolved, host}}
  end

  defp lookup(resolver, chars, family) do
    case resolver.getaddrs(chars, family) do
      {:ok, addresses} when is_list(addresses) -> addresses
      _ -> []
    end
  rescue
    _ -> []
  end

  defp embedded_v4(g, h), do: {bsr(g, 8), band(g, 0xFF), bsr(h, 8), band(h, 0xFF)}

  defp pinned_url(uri, address) do
    host = address |> :inet.ntoa() |> to_string() |> authority_host()
    port = if uri.port, do: ":" <> Integer.to_string(uri.port), else: ""
    path = uri.path || ""
    query = if uri.query, do: "?" <> uri.query, else: ""

    uri.scheme <> "://" <> host <> port <> path <> query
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
end
