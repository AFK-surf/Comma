defmodule SalixAgent.Tools.HttpRequest do
  @moduledoc """
  `web.http_request`: one HTTP request to a JSON API, with the method, headers
  and body chosen by the caller.

  One canonical tool serves every runtime. A model round calls it through the
  `call` envelope; a `script.run` / `script.run_file` program calls
  `sf_host_call("salix.call", {"tool": "web.http_request", ...})` through
  `SalixAgent.ScriptRun`; a
  background Loop calls `sf_host_call("web.http_request", ...)`, the tool
  being on the Loop allowlist (`SalixAgent.Loops.Capabilities`). All three
  reach this module through
  `SalixAgent.SessionToolDispatch`, so authorization and archival belong to
  the dispatcher, not to this module.

  ## Request

    * `url` — absolute `http` or `https` URL without userinfo.
    * `method` — `GET` (default), `POST`, `PUT`, `PATCH`, `DELETE` or `HEAD`.
    * `query` — object appended to the URL's query string.
    * `headers` — object of header name to string value. Framing and
      hop-by-hop headers (`host`, `content-length`, `transfer-encoding`,
      `connection`, ...) are refused. `accept` defaults to
      `application/json`, `user-agent` to a fixed platform value.
    * `body` — an object, array, number or boolean is JSON-encoded and sent
      with `content-type: application/json` (unless the caller set one). A
      string is sent verbatim, with `text/plain; charset=utf-8` unless the
      caller set a content type. `null` or absent sends no body.
    * `credential_env` — the same references `env.exec` takes
      (`SalixAgent.OAuthCredentials`). Header and query values may contain
      `${NAME}` placeholders that resolve to the credential bound to
      `env_var` NAME, so a token never passes through the model or the
      archived arguments. A placeholder without an entry is an error.
    * `timeout_ms` — 1 000 to 60 000, default 20 000. The dispatcher deadline
      is derived from it (`SalixAgent.Tools.tool_timeout_ms/2`).
    * `max_response_bytes` — the read cap on the response body, 256 to
      262 144, default 262 144. The body is read up to it and the connection
      closed: a poll that needs only the start of a page (a version, a newest
      entry) reads that much, and its result does not move when the rest of
      the page does.
    * `via_tailnet` — `true` sends the request to a device in the Group's
      tailnet (`SalixAgent.Tailnet`) instead of the public internet.
    * `tailcat` — a Tailcat address (`tc…`, or a DNS name with a `tailcat=`
      TXT record): the request goes to the URL's port on that Tailcat server,
      through the node's Tailcat gateway (`SalixAgent.SSH.TailcatGateway`),
      instead of the public internet. The URL host only names the `Host`
      header (and the TLS name for `https`). Not with `via_tailnet`.

  ## Response

  A JSON object: `status`, `ok` (2xx), `headers` (lower-cased names, one
  string per name; a header the client reports more than once is joined
  with `, `), `body` when the response parsed as JSON,
  otherwise `body_text` (neither for an empty body), `truncated` when the
  body was cut at the read cap (then always `body_text`, without a character
  the cut split), and `duration_ms`. A non-2xx status is a
  result, not a tool error, so a script or Loop can branch on it. Redirects
  are not followed: a 3xx comes back with its `location` header. Refused
  arguments, blocked destinations, transport failures and timeouts raise.
  Never retried: a POST is not known to be idempotent.

  ## Destination policy

  The request leaves from the platform's own network position, so the
  destination is checked before connecting: the host must resolve only to
  global unicast addresses. Loopback, private (RFC 1918), link-local,
  carrier-grade NAT, multicast, documentation, unspecified and reserved
  ranges are refused for IPv4, IPv6, IPv4-mapped, NAT64 and 6to4 addresses,
  as are `localhost`, `*.localhost`, `*.local`, `*.internal`, `*.svc` and
  `*.cluster.local` names.

  The name is resolved once, here, and the connection is made to one of the
  addresses that passed the check: Mint is given the IP as the address and
  the URL host as `:hostname`, so the `Host` header, TLS SNI and certificate
  verification still use the name while no second DNS lookup happens between
  the check and the connect. A DNS answer that changes after the check (DNS
  rebinding) therefore cannot move the connection. `:salix_agent,
  :http_request_allow_private_hosts` (tests) lifts the address check; the
  connection is still pinned to the resolved address.

  With `via_tailnet`, the Group's tailnet node resolves the host from its own
  network map and dials it; it reaches only peers and approved subnet routes,
  never the internet or the platform's network. HTTPS verifies the
  certificate against the URL host as usual.

  With `tailcat`, the gateway dials the Tailcat server with a new ephemeral
  node key; the server forwards the port to its own machine. Only that
  server is reached, never the platform's network.
  """

  alias SalixAgent.Egress.Destination
  alias SalixAgent.OAuthCredentials
  alias SalixAgent.Tools.WebSearchGrounding

  @tool "web.http_request"
  @methods ~w(GET POST PUT PATCH DELETE HEAD)
  @default_timeout_ms 20_000
  @min_timeout_ms 1_000
  @max_timeout_ms 60_000
  @connect_timeout_ms 10_000
  # Grace the dispatcher adds on top of the request timeout before it kills
  # the tool: the request must time out first and return a real error.
  @dispatch_grace_ms 5_000
  @max_response_bytes 256 * 1024
  @max_page_bytes 2 * 1024 * 1024
  @min_response_bytes 256
  @max_body_bytes 1024 * 1024
  @max_headers 32
  @max_header_bytes 8 * 1024
  @max_query_entries 64
  @user_agent "Salix-Agent/1.0 (web.http_request)"

  # Set by the transport, or a hop-by-hop header a caller has no business
  # choosing. `proxy-*` is refused as a family.
  @blocked_headers ~w(host content-length transfer-encoding connection keep-alive upgrade expect te trailer)
  @header_name ~r/^[a-z0-9!#$%&'*+.^_`|~-]+$/
  @placeholder ~r/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/

  @doc "The dispatcher deadline for one call: the request timeout plus grace. Never raises."
  @spec dispatch_timeout_ms(term()) :: pos_integer()
  def dispatch_timeout_ms(args) when is_map(args) do
    case parse_timeout(raw(args, "timeout_ms")) do
      {:ok, ms} -> ms + @dispatch_grace_ms
      {:error, _} -> @default_timeout_ms + @dispatch_grace_ms
    end
  end

  def dispatch_timeout_ms(_args), do: @default_timeout_ms + @dispatch_grace_ms

  @doc "Read cap on the response body, in bytes."
  @spec max_response_bytes() :: pos_integer()
  def max_response_bytes, do: @max_response_bytes

  @doc """
  SSRF-safe public HTTP(S) GET helper reusing this module's DNS-pinned Mint
  transport (no redirects, bounded response bytes and timeout).
  An internal page reader can set `:body_limit` to a function of the response
  headers. It returns a byte limit (up to 2 MiB) or zero to refuse the body.
  """
  @spec public_get(String.t(), keyword()) ::
          {:ok,
           %{
             status: pos_integer() | nil,
             headers: [{String.t(), String.t()}],
             body: binary(),
             truncated: boolean()
           }}
          | {:error, term()}
  def public_get(url, opts \\ []) when is_binary(url) and is_list(opts) do
    max_bytes =
      opts
      |> Keyword.get(:max_bytes, 131_072)
      |> clamp_bound(@min_response_bytes, @max_response_bytes, 131_072)

    accept =
      Keyword.get(opts, :accept, "text/html, text/plain, application/xhtml+xml;q=0.9, */*;q=0.5")

    headers = [
      {"accept", accept},
      {"accept-encoding", "identity"},
      {"user-agent", @user_agent}
    ]

    deadline_ms =
      case Keyword.get(opts, :deadline_ms) do
        ms when is_integer(ms) ->
          ms

        _ ->
          timeout_ms =
            case Keyword.get(opts, :timeout_ms, 8_000) do
              ms when is_integer(ms) -> min(ms, @max_timeout_ms)
              _ -> 8_000
            end

          SystemsClock.monotonic_time(:millisecond) + timeout_ms
      end

    remaining_before = deadline_ms - SystemsClock.monotonic_time(:millisecond)

    if remaining_before <= 0 do
      {:error, :timeout}
    else
      with {:ok, uri} <- parse_public_uri(url),
           {:ok, addresses} <-
             resolve_public_addresses_bounded(uri.host, min(remaining_before, @max_timeout_ms)) do
        remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, :timeout}
        else
          connect_fn = fn scheme, deadline ->
            connect(scheme, addresses, uri.host, uri.port, deadline)
          end

          case perform(
                 uri,
                 connect_fn,
                 "GET",
                 headers,
                 nil,
                 min(deadline_ms, SystemsClock.monotonic_time(:millisecond) + @max_timeout_ms),
                 Keyword.get(opts, :body_limit, max_bytes)
               ) do
            {:ok, _resp} = ok ->
              if SystemsClock.monotonic_time(:millisecond) >= deadline_ms do
                {:error, :timeout}
              else
                ok
              end

            other ->
              other
          end
        end
      end
    end
  end

  defp resolve_public_addresses_bounded(host, timeout_ms) do
    case SystemsClock.run_bounded(fn -> resolve_public_addresses(host) end, timeout_ms) do
      {:ok, result} -> result
      :timeout -> {:error, :timeout}
      {:exit, reason} -> {:error, {:resolve_failed, reason}}
    end
  end

  defp clamp_bound(value, low, high, _default) when is_integer(value),
    do: value |> max(low) |> min(high)

  defp clamp_bound(_value, _low, _high, default), do: default

  defp parse_public_uri(url) do
    trimmed = String.trim(url)

    with true <- trimmed != "" and byte_size(trimmed) <= 2_048,
         {:ok, %URI{scheme: scheme, host: host, userinfo: nil} = uri} <- URI.new(trimmed),
         true <- scheme in ["http", "https"],
         true <- is_binary(host) and host != "",
         false <- WebSearchGrounding.citation_host?(host) do
      {:ok, %{uri | fragment: nil}}
    else
      _ -> {:error, :invalid_url}
    end
  end

  defp resolve_public_addresses(host) do
    allow_private =
      SystemsRuntime.get_env(:salix_agent, :http_request_allow_private_hosts, false) == true

    Destination.resolve(host, allow_private: allow_private)
  end

  @doc false
  @spec request(map(), map()) :: String.t()
  def request(args, ctx) when is_map(args) do
    method = method!(args)
    uri = url!(args)
    timeout_ms = timeout!(args)
    max_bytes = response_cap!(args)
    via_tailnet? = via_tailnet!(args)
    tailcat = tailcat!(args)
    secrets = credentials!(args, ctx, uri, method, via_tailnet?, tailcat)
    uri = put_query(uri, query!(args, secrets))
    headers = headers!(args, secrets)
    {headers, body} = body!(args, headers)

    connect =
      case {via_tailnet?, tailcat} do
        {true, nil} ->
          group_id = tailnet_group!(ctx)

          fn scheme, deadline ->
            tailnet_connect(group_id, scheme, uri.host, uri.port, time_left(deadline))
          end

        {true, _target} ->
          raise "#{@tool}: tailcat and via_tailnet cannot be combined"

        {false, target} when is_binary(target) ->
          fn scheme, deadline ->
            tailcat_connect(target, scheme, uri.host, uri.port, time_left(deadline))
          end

        {false, nil} ->
          addresses = resolve_destination!(uri.host)
          fn scheme, deadline -> connect(scheme, addresses, uri.host, uri.port, deadline) end
      end

    started = SystemsClock.monotonic_time(:millisecond)
    result = perform(uri, connect, method, headers, body, started + timeout_ms, max_bytes)
    elapsed = SystemsClock.monotonic_time(:millisecond) - started

    case result do
      {:ok, response} ->
        emit(outcome(response.status), elapsed)
        note_refused_credentials(args, ctx, uri, secrets, response)
        format(response, elapsed)

      {:error, %Mint.TransportError{reason: :timeout}} ->
        emit("timeout", elapsed)
        raise "#{@tool}: no response within #{timeout_ms} ms"

      {:error, %Mint.TransportError{reason: reason}} ->
        emit("error", elapsed)
        raise "#{@tool}: transport error #{format_transport_reason(reason)}"

      {:error, exception} when is_exception(exception) ->
        emit("error", elapsed)
        raise "#{@tool}: transport error #{Exception.message(exception)}"

      {:error, reason} ->
        emit("error", elapsed)
        raise "#{@tool}: transport error #{inspect(reason) |> String.slice(0, 256)}"
    end
  end

  # ---- transport -------------------------------------------------------------

  defp time_left(deadline), do: max(deadline - SystemsClock.monotonic_time(:millisecond), 0)

  # One HTTP/1.1 exchange on a fresh connection to an address the policy
  # checked. The IP tuple is the address Mint connects to; the URL host is
  # only the `:hostname` (Host header, SNI, certificate check), so nothing
  # resolves the name a second time.
  defp perform(uri, connect, method, headers, body, deadline, max_bytes) do
    scheme = if uri.scheme == "https", do: :https, else: :http
    body = if is_nil(body) and method not in ["GET", "HEAD"], do: "", else: body

    case connect.(scheme, deadline) do
      {:ok, conn} ->
        exchange =
          with true <- time_left(deadline) > 0,
               {:ok, conn, ref} <-
                 Mint.HTTP.request(conn, method, request_target(uri), headers, body),
               {:ok, conn, response} <-
                 receive_response(conn, ref, deadline, max_bytes, new_response()) do
            {:ok, conn, response}
          end

        case exchange do
          false ->
            _ = Mint.HTTP.close(conn)
            {:error, %Mint.TransportError{reason: :timeout}}

          {:ok, conn, response} ->
            _ = Mint.HTTP.close(conn)
            {:ok, Map.delete(response, :limit)}

          {:error, conn, reason} ->
            _ = Mint.HTTP.close(conn)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Addresses come IPv4 first from `resolve_destination!/1`; the first one
  # that accepts the connection is used, the last failure is reported.
  defp connect(scheme, addresses, host, port, deadline) do
    connect_addresses(addresses, deadline, fn address, timeout ->
      Mint.HTTP.connect(scheme, address, port,
        hostname: host,
        mode: :passive,
        protocols: [:http1],
        transport_opts: [timeout: timeout]
      )
    end)
  end

  @doc false
  def connect_addresses(addresses, deadline, dial) do
    initial = {:error, %Mint.TransportError{reason: :nxdomain}}

    Enum.reduce_while(addresses, initial, fn address, _last ->
      case time_left(deadline) do
        0 ->
          {:halt, {:error, %Mint.TransportError{reason: :timeout}}}

        remaining ->
          case dial.(address, min(remaining, @connect_timeout_ms)) do
            {:ok, conn} -> {:halt, {:ok, conn}}
            {:error, reason} -> {:cont, {:error, reason}}
          end
      end
    end)
  end

  # The tailnet node dials; Mint takes over the connected socket. HTTPS
  # verifies the peer's certificate for the URL host.
  defp tailnet_connect(group_id, scheme, host, port, timeout_ms) do
    connect_timeout = min(timeout_ms, @connect_timeout_ms)

    case SalixAgent.Tailnet.dial(group_id, host, port, connect_timeout) do
      {:ok, socket, _reply} ->
        with {:ok, socket} <- tls(scheme, socket, host, connect_timeout) do
          Mint.HTTP.initiate(scheme, socket, host, port, mode: :passive)
        end

      {:error, %{"code" => code, "message" => message}} ->
        raise "#{@tool}: #{code}: #{message}"
    end
  end

  # The Tailcat gateway dials the server's port with an ephemeral key; Mint
  # takes over the connected socket, as for the tailnet.
  defp tailcat_connect(target, scheme, host, port, timeout_ms) do
    connect_timeout = min(timeout_ms, @connect_timeout_ms)

    case SalixAgent.SSH.TailcatGateway.dial(target, port, connect_timeout) do
      {:ok, socket, _node_key} ->
        :ok = :inet.setopts(socket, [:binary])

        with {:ok, socket} <- tls(scheme, socket, host, connect_timeout) do
          Mint.HTTP.initiate(scheme, socket, host, port, mode: :passive)
        end

      {:error, %{"code" => code, "message" => message}} ->
        raise "#{@tool}: #{code}: #{message}"
    end
  end

  defp tls(:http, socket, _host, _timeout), do: {:ok, socket}

  defp tls(:https, socket, host, timeout) do
    options = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      server_name_indication: String.to_charlist(host),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    case :ssl.connect(socket, options, timeout) do
      {:ok, ssl} ->
        {:ok, ssl}

      {:error, reason} ->
        :gen_tcp.close(socket)
        {:error, %Mint.TransportError{reason: reason}}
    end
  end

  defp via_tailnet!(args) do
    case raw(args, "via_tailnet") do
      nil -> false
      value when is_boolean(value) -> value
      _ -> raise "#{@tool}: via_tailnet must be a boolean"
    end
  end

  defp tailcat!(args) do
    case raw(args, "tailcat") do
      nil -> nil
      "" -> nil
      value when is_binary(value) and byte_size(value) <= 2048 -> value
      _ -> raise "#{@tool}: tailcat must be a Tailcat address"
    end
  end

  defp tailnet_group!(ctx) do
    case Map.get(ctx, :group_id) do
      group when is_binary(group) and group != "" -> group
      _ -> SalixStore.Ids.group_id_from_agent!(ctx.agent_id)
    end
  rescue
    _ ->
      reraise RuntimeError,
              [message: "#{@tool}: via_tailnet requires the Agent's Group"],
              __STACKTRACE__
  end

  defp request_target(uri) do
    path = if uri.path in [nil, ""], do: "/", else: uri.path
    if uri.query in [nil, ""], do: path, else: path <> "?" <> uri.query
  end

  defp new_response, do: %{status: nil, headers: [], body: "", truncated: false}

  # Passive mode: read until `:done`, the deadline, or the body cap. A body
  # over the cap is cut there and the connection is closed unread.
  defp receive_response(conn, ref, deadline, max_bytes, acc) do
    remaining = deadline - SystemsClock.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, conn, %Mint.TransportError{reason: :timeout}}
    else
      case Mint.HTTP.recv(conn, 0, remaining) do
        {:ok, conn, responses} ->
          case fold_responses(responses, ref, max_bytes, acc) do
            {:cont, acc} -> receive_response(conn, ref, deadline, max_bytes, acc)
            {:halt, acc} -> {:ok, conn, acc}
            {:error, reason} -> {:error, conn, reason}
          end

        {:error, conn, reason, responses} ->
          case fold_responses(responses, ref, max_bytes, acc) do
            {:halt, acc} -> {:ok, conn, acc}
            {:error, inner} -> {:error, conn, inner}
            {:cont, _acc} -> {:error, conn, reason}
          end
      end
    end
  end

  defp fold_responses(responses, ref, max_bytes, acc) do
    Enum.reduce_while(responses, {:cont, acc}, fn
      {:status, ^ref, status}, {:cont, acc} ->
        {:cont, {:cont, %{acc | status: status}}}

      {:headers, ^ref, headers}, {:cont, acc} ->
        headers = acc.headers ++ headers

        case body_limit(max_bytes, headers) do
          0 -> {:halt, {:error, :unsupported_content}}
          limit -> {:cont, {:cont, Map.put(%{acc | headers: headers}, :limit, limit)}}
        end

      {:data, ^ref, data}, {:cont, acc} ->
        remaining = acc.limit - byte_size(acc.body)

        if byte_size(data) > remaining do
          cut = %{acc | body: acc.body <> binary_part(data, 0, remaining), truncated: true}
          {:halt, {:halt, cut}}
        else
          {:cont, {:cont, %{acc | body: acc.body <> data}}}
        end

      {:done, ^ref}, {:cont, acc} ->
        {:halt, {:halt, acc}}

      {:error, ^ref, reason}, _state ->
        {:halt, {:error, reason}}

      _other, state ->
        {:cont, state}
    end)
  end

  defp body_limit(limit, _headers) when is_integer(limit), do: limit

  defp body_limit(limit, headers) when is_function(limit, 1),
    do: clamp_bound(limit.(headers), 0, @max_page_bytes, 0)

  # ---- argument parsing ------------------------------------------------------

  defp method!(args) do
    case raw(args, "method") do
      nil ->
        "GET"

      value ->
        method = value |> to_string() |> String.trim() |> String.upcase()

        if method in @methods,
          do: method,
          else: raise("#{@tool}: method must be one of #{Enum.join(@methods, ", ")}")
    end
  end

  defp url!(args) do
    url = args |> raw("url") |> to_string() |> String.trim()
    if url == "", do: raise("'url' is required")

    uri =
      case URI.new(url) do
        {:ok, uri} -> uri
        {:error, part} -> raise "#{@tool}: invalid url near #{inspect(part)}"
      end

    cond do
      uri.scheme not in ["http", "https"] ->
        raise "#{@tool}: url must be an absolute http or https URL"

      uri.host in [nil, ""] ->
        raise "#{@tool}: url has no host"

      WebSearchGrounding.citation_host?(uri.host) ->
        raise "#{@tool}: Google Search citation links are display-only"

      uri.userinfo != nil ->
        raise "#{@tool}: url must not carry credentials; use headers with credential_env"

      uri.fragment != nil ->
        %{uri | fragment: nil}

      true ->
        uri
    end
  end

  defp timeout!(args) do
    case parse_timeout(raw(args, "timeout_ms")) do
      {:ok, ms} -> ms
      {:error, message} -> raise "#{@tool}: #{message}"
    end
  end

  defp parse_timeout(nil), do: {:ok, @default_timeout_ms}
  defp parse_timeout(""), do: {:ok, @default_timeout_ms}

  defp parse_timeout(value) when is_integer(value) do
    if value >= @min_timeout_ms and value <= @max_timeout_ms,
      do: {:ok, value},
      else: {:error, "timeout_ms must be between #{@min_timeout_ms} and #{@max_timeout_ms}"}
  end

  defp parse_timeout(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> parse_timeout(int)
      _ -> {:error, "timeout_ms must be an integer"}
    end
  end

  defp parse_timeout(_value), do: {:error, "timeout_ms must be an integer"}

  # The read cap of this call: the body is cut at it and the connection
  # closed unread, so a poll that needs only the head of a page reads only
  # that and gets the same bytes each time the head is unchanged.
  defp response_cap!(args) do
    case raw(args, "max_response_bytes") do
      nil ->
        @max_response_bytes

      bytes
      when is_integer(bytes) and bytes >= @min_response_bytes and bytes <= @max_response_bytes ->
        bytes

      _other ->
        raise "#{@tool}: max_response_bytes must be an integer from #{@min_response_bytes} to #{@max_response_bytes}"
    end
  end

  # `credential_env` follows `env.exec`: absent or `[]` resolves to nothing;
  # anything else goes through the OAuth resolver under the calling Agent after
  # verifying that each provider allows sending its credential to `uri.host`.
  defp credentials!(args, ctx, uri, method, via_tailnet?, tailcat) do
    case raw(args, "credential_env") do
      nil ->
        %{}

      [] ->
        %{}

      entries ->
        agent_id = Map.get(ctx, :agent_id) || Map.get(ctx, "agent_id")

        if agent_id in [nil, ""],
          do: raise("#{@tool}: credential_env needs an agent context")

        ensure_credential_hosts_allowed!(
          entries,
          ctx,
          agent_id,
          uri,
          method,
          via_tailnet?,
          tailcat
        )

        case OAuthCredentials.resolve_for_call(ctx, agent_id, entries) do
          {:ok, resolved} -> resolved
          {:error, message} -> raise "#{@tool}: #{message}"
        end
    end
  end

  defp ensure_credential_hosts_allowed!(
         entries,
         ctx,
         agent_id,
         uri,
         method,
         via_tailnet?,
         tailcat
       )
       when is_list(entries) do
    adapters_fn =
      SystemsRuntime.get_env(
        :salix_agent,
        :oauth_adapters_fn,
        &SalixStore.OAuth.Adapters.for_provider/1
      )

    http_method = method |> to_string() |> String.trim() |> String.upcase()

    Enum.each(entries, fn
      entry when is_map(entry) ->
        provider =
          (Map.get(entry, "provider") || Map.get(entry, :provider) || "")
          |> to_string()
          |> String.trim()
          |> String.downcase()

        alias_name =
          (Map.get(entry, "alias") || Map.get(entry, :alias) || "")
          |> to_string()
          |> String.trim()

        # A person's own typed secret goes where they use it. Any other
        # provider sends its credential only to hosts its adapter names, and
        # a provider whose adapter names no allowed hosts sends its credential
        # nowhere: the token must not reach a host the provider never named.
        case adapters_fn.(provider) do
          {:ok, SalixStore.OAuth.Adapters.Secret} ->
            :ok

          {:ok, adapter} ->
            unless Code.ensure_loaded?(adapter) and
                     function_exported?(adapter, :credential_host_allowed?, 1) do
              raise "#{@tool}: credential for provider #{provider} has no allowed hosts, so it cannot be sent to #{uri.host}"
            end

            if via_tailnet? or is_binary(tailcat) do
              raise "#{@tool}: credential for provider #{provider} cannot be sent over via_tailnet or tailcat"
            end

            unless adapter.credential_host_allowed?(uri.host) or
                     http_override_matches?(provider, uri.host) do
              raise "#{@tool}: credential for provider #{provider} cannot be sent to host #{uri.host}"
            end

            unless uri.scheme == "https" or http_override_matches?(provider, uri.host) do
              raise "#{@tool}: credential for provider #{provider} requires https"
            end

            :ok

          _ ->
            raise "#{@tool}: credential for provider #{provider} has no allowed hosts, so it cannot be sent to #{uri.host}"
        end

        check_member_http_capability_policy!(
          provider,
          alias_name,
          ctx,
          agent_id,
          http_method,
          uri
        )

      _ ->
        :ok
    end)
  end

  defp ensure_credential_hosts_allowed!(
         _entries,
         _ctx,
         _agent_id,
         _uri,
         _method,
         _via_tailnet?,
         _tailcat
       ),
       do: :ok

  defp check_member_http_capability_policy!(
         provider,
         alias_name,
         ctx,
         agent_id,
         http_method,
         uri
       )
       when provider in ~w(feishu lark) do
    path = uri.path || ""

    if alias_name == "#{provider}-member" do
      group_id = resolve_group_id(ctx, agent_id)

      case group_id do
        gid when is_binary(gid) and gid != "" ->
          case SalixStore.OAuth.LarkSuite.OrgPolicy.check_member_path_for_group(
                 gid,
                 http_method,
                 path
               ) do
            :ok ->
              :ok

            {:error, :org_policy_unavailable} ->
              raise "#{@tool}: organization member IM policy is currently unavailable; #{provider}-member request refused fail-closed"

            {:error, {:capability_disabled, capability}} ->
              raise "#{@tool}: organization policy disables #{capability} for #{provider}-member requests"

            {:error, :im_send_requires_personal_im_tool} ->
              raise "#{@tool}: #{provider}-member credential cannot call #{http_method} #{uri.path} in a Team Workspace; use personal_im.send_message instead"

            {:error, :invalid_member_path} ->
              raise "#{@tool}: invalid #{provider}-member request path #{http_method} #{uri.path} refused fail-closed"

            {:error, :unclassified_path_blocked} ->
              raise "#{@tool}: organization policy disables personal IM capabilities; unclassified #{provider}-member path #{http_method} #{uri.path} is refused fail-closed"
          end

        _ ->
          raise "#{@tool}: organization member IM policy is currently unavailable; #{provider}-member request refused fail-closed"
      end
    else
      :ok
    end
  end

  defp check_member_http_capability_policy!(
         "slack",
         _alias_name,
         ctx,
         agent_id,
         http_method,
         uri
       ) do
    group_id = resolve_group_id(ctx, agent_id)

    case group_id do
      gid when is_binary(gid) and gid != "" ->
        case SalixStore.OAuth.LarkSuite.OrgPolicy.check_slack_member_path_for_group(
               gid,
               http_method,
               uri.host,
               uri.path || ""
             ) do
          :ok ->
            :ok

          {:error, :org_policy_unavailable} ->
            raise "#{@tool}: organization member IM policy is currently unavailable; slack request refused fail-closed"

          {:error, {:capability_disabled, capability}} ->
            raise "#{@tool}: organization policy disables #{capability} for slack requests"

          {:error, :im_send_requires_personal_im_tool} ->
            raise "#{@tool}: slack credential cannot call #{http_method} #{uri.path} in a Team Workspace; only read-only Slack Web API methods are allowed here, use personal_im.send_message for sending messages"

          {:error, :invalid_member_path} ->
            raise "#{@tool}: invalid slack request path #{http_method} #{uri.path} refused fail-closed"
        end

      _ ->
        raise "#{@tool}: organization member IM policy is currently unavailable; slack request refused fail-closed"
    end
  end

  defp check_member_http_capability_policy!(
         _provider,
         _alias_name,
         _ctx,
         _agent_id,
         _http_method,
         _uri
       ),
       do: :ok

  defp resolve_group_id(ctx, agent_id) do
    case Map.get(ctx, :group_id) || Map.get(ctx, "group_id") do
      gid when is_binary(gid) and gid != "" ->
        gid

      _ ->
        case SalixAgent.OAuthStore.agent_oauth_context(agent_id) do
          {:ok, %{group_id: gid}} when is_binary(gid) and gid != "" -> gid
          _ -> nil
        end
    end
  end

  defp http_override_matches?(provider, host) when is_binary(host) do
    normalized_host = host |> String.trim() |> String.downcase()

    api_url_matches? =
      case SalixStore.OAuth.Adapter.endpoint(provider, "api_url", nil) do
        url when is_binary(url) and url != "" ->
          case URI.parse(url) do
            %URI{scheme: "http", host: override_host}
            when is_binary(override_host) and override_host != "" ->
              String.downcase(String.trim(override_host)) == normalized_host

            _ ->
              false
          end

        _ ->
          false
      end

    api_host_loopback_matches? =
      case SalixStore.OAuth.Adapter.endpoint(provider, "api_host", nil) do
        override_host when is_binary(override_host) and override_host != "" ->
          normalized_override = override_host |> String.trim() |> String.downcase()

          normalized_override == normalized_host and
            normalized_host in ["127.0.0.1", "localhost", "::1"]

        _ ->
          false
      end

    api_url_matches? or api_host_loopback_matches?
  end

  defp http_override_matches?(_provider, _host), do: false

  # A provider whose own API refuses a token this request carried (Slack
  # `token_revoked`) marks that credential for reauthorization. Only the
  # entries whose placeholders the headers or query used count.
  defp note_refused_credentials(_args, _ctx, _uri, secrets, _response)
       when map_size(secrets) == 0,
       do: :ok

  defp note_refused_credentials(args, ctx, uri, secrets, %{truncated: false} = response) do
    used = Map.take(secrets, placeholders(args))

    with true <- map_size(used) > 0,
         {:ok, body} <- Jason.decode(response.body) do
      agent_id = Map.get(ctx, :agent_id) || Map.get(ctx, "agent_id")

      OAuthCredentials.note_response(
        agent_id,
        raw(args, "credential_env"),
        used,
        uri.host,
        response.status,
        body
      )
    else
      _ -> :ok
    end
  end

  defp note_refused_credentials(_args, _ctx, _uri, _secrets, _response), do: :ok

  defp placeholders(args) do
    [raw(args, "headers"), raw(args, "query")]
    |> Enum.flat_map(fn
      values when is_map(values) -> Map.values(values)
      _ -> []
    end)
    |> Enum.filter(&is_binary/1)
    |> Enum.flat_map(&Regex.scan(@placeholder, &1, capture: :all_but_first))
    |> List.flatten()
    |> Enum.uniq()
  end

  defp query!(args, secrets) do
    case raw(args, "query") do
      nil ->
        []

      query when is_map(query) ->
        if map_size(query) > @max_query_entries,
          do: raise("#{@tool}: query may carry at most #{@max_query_entries} entries")

        Enum.map(query, fn {key, value} ->
          key = to_string(key)
          if key == "", do: raise("#{@tool}: query keys must be non-empty")
          {key, substitute!(scalar!(value, "query value for #{key}"), secrets, "query #{key}")}
        end)

      _ ->
        raise "#{@tool}: query must be an object of name to scalar value"
    end
  end

  defp put_query(uri, []), do: uri

  defp put_query(uri, pairs) do
    encoded = URI.encode_query(pairs)

    case uri.query do
      nil -> %{uri | query: encoded}
      "" -> %{uri | query: encoded}
      existing -> %{uri | query: existing <> "&" <> encoded}
    end
  end

  defp headers!(args, secrets) do
    given =
      case raw(args, "headers") do
        nil -> %{}
        headers when is_map(headers) -> headers
        _ -> raise "#{@tool}: headers must be an object of name to string value"
      end

    if map_size(given) > @max_headers,
      do: raise("#{@tool}: at most #{@max_headers} headers")

    headers =
      Enum.reduce(given, [], fn {name, value}, acc ->
        name = name |> to_string() |> String.trim() |> String.downcase()
        value = header_value!(name, value, secrets)

        cond do
          not Regex.match?(@header_name, name) ->
            raise "#{@tool}: invalid header name #{inspect(name)}"

          name in @blocked_headers or String.starts_with?(name, "proxy-") ->
            raise "#{@tool}: header #{name} is set by the transport and cannot be overridden"

          List.keymember?(acc, name, 0) ->
            raise "#{@tool}: duplicate header #{name}"

          true ->
            [{name, value} | acc]
        end
      end)
      |> Enum.reverse()

    total = Enum.reduce(headers, 0, fn {n, v}, sum -> sum + byte_size(n) + byte_size(v) end)

    if total > @max_header_bytes,
      do: raise("#{@tool}: headers exceed #{@max_header_bytes} bytes")

    headers
    |> put_new_header("accept", "application/json")
    |> put_new_header("user-agent", @user_agent)
  end

  defp header_value!(name, value, secrets) do
    text = scalar!(value, "header #{name}")

    if String.contains?(text, ["\r", "\n"]),
      do: raise("#{@tool}: header #{name} must not contain line breaks")

    substitute!(text, secrets, "header #{name}")
  end

  defp scalar!(value, _what) when is_binary(value), do: value
  defp scalar!(value, _what) when is_number(value) or is_boolean(value), do: to_string(value)
  defp scalar!(_value, what), do: raise("#{@tool}: #{what} must be a string")

  # `${NAME}` resolves to the credential bound to env_var NAME. The error
  # names the placeholder, never a value.
  defp substitute!(text, secrets, where) do
    Regex.replace(@placeholder, text, fn _match, name ->
      case Map.fetch(secrets, name) do
        {:ok, value} ->
          value

        :error ->
          raise "#{@tool}: #{where} references ${#{name}} but credential_env has no entry with env_var #{name}"
      end
    end)
  end

  defp body!(args, headers) do
    content_type = List.keyfind(headers, "content-type", 0)

    {headers, body} =
      case Map.fetch(args, "body") do
        :error ->
          case Map.fetch(args, :body) do
            :error -> {headers, nil}
            {:ok, body} -> encode_body(body, headers, content_type)
          end

        {:ok, body} ->
          encode_body(body, headers, content_type)
      end

    if is_binary(body) and byte_size(body) > @max_body_bytes,
      do: raise("#{@tool}: body exceeds #{@max_body_bytes} bytes")

    {headers, body}
  end

  defp encode_body(nil, headers, _content_type), do: {headers, nil}

  defp encode_body(body, headers, content_type) when is_binary(body) do
    headers =
      if content_type,
        do: headers,
        else: headers ++ [{"content-type", "text/plain; charset=utf-8"}]

    {headers, body}
  end

  defp encode_body(body, headers, content_type) do
    headers =
      if content_type, do: headers, else: headers ++ [{"content-type", "application/json"}]

    {headers, Jason.encode!(body)}
  end

  defp put_new_header(headers, name, value) do
    if List.keymember?(headers, name, 0), do: headers, else: headers ++ [{name, value}]
  end

  # ---- destination policy ----------------------------------------------------

  @doc """
  Resolve `host` once and return the addresses the connection may use, IPv4
  first. Raises when the name is not a public destination or any resolved
  address lies outside global unicast space (`SalixAgent.Egress.Destination`).
  `:http_request_allow_private_hosts` lifts the check but not the resolution:
  the connection is always pinned to what was resolved here.
  """
  @spec resolve_destination!(String.t()) :: [:inet.ip_address()]
  def resolve_destination!(host) when is_binary(host) do
    allow_private =
      SystemsRuntime.get_env(:salix_agent, :http_request_allow_private_hosts, false) == true

    case Destination.resolve(host, allow_private: allow_private) do
      {:ok, addresses} ->
        addresses

      {:error, {:blocked_name, _}} ->
        raise "#{@tool}: #{host} is not a public destination"

      {:error, {:blocked_address, _, address}} ->
        raise "#{@tool}: #{host} resolves to #{:inet.ntoa(address)}, which is not a public address"

      {:error, {:unresolved, _}} ->
        raise "#{@tool}: could not resolve host #{host}"
    end
  end

  @doc "Whether an `:inet` address tuple lies outside global unicast space."
  @spec blocked_address?(:inet.ip_address()) :: boolean()
  defdelegate blocked_address?(address), to: Destination

  # ---- response --------------------------------------------------------------

  defp format(%{status: status, truncated: truncated} = response, elapsed) do
    headers = flatten_headers(response.headers)

    %{
      "status" => status,
      "ok" => status in 200..299,
      "headers" => headers,
      "truncated" => truncated,
      "duration_ms" => elapsed
    }
    |> put_body(response.body, truncated, Map.get(headers, "content-type", ""))
    |> Jason.encode!()
  end

  # Mint reports headers as a list; a header sent more than once is joined.
  defp flatten_headers(headers) when is_list(headers) do
    headers
    |> Enum.group_by(fn {name, _} -> String.downcase(to_string(name)) end, fn {_, v} -> v end)
    |> Map.new(fn {name, values} -> {name, Enum.join(values, ", ")} end)
  end

  defp put_body(result, "", _truncated, _content_type), do: result

  defp put_body(result, body, true, _content_type),
    do: Map.put(result, "body_text", SalixAgent.Utf8.scrub(drop_partial_character(body)))

  defp put_body(result, body, false, content_type) do
    with true <- json_like?(body, content_type),
         {:ok, decoded} <- Jason.decode(body) do
      Map.put(result, "body", decoded)
    else
      _ -> Map.put(result, "body_text", SalixAgent.Utf8.scrub(body))
    end
  end

  # A body cut at the read cap can end inside a multi-byte UTF-8 character.
  # That partial character is dropped, so the text is a prefix of the body
  # and not a replacement character that changes with where the cut fell.
  defp drop_partial_character(body), do: drop_partial_character(body, 1)

  defp drop_partial_character(body, back) when back > 3 or back > byte_size(body), do: body

  defp drop_partial_character(body, back) do
    byte = :binary.at(body, byte_size(body) - back)

    cond do
      byte in 0x80..0xBF -> drop_partial_character(body, back + 1)
      byte >= 0xC0 and utf8_length(byte) > back -> binary_part(body, 0, byte_size(body) - back)
      true -> body
    end
  end

  defp utf8_length(byte) when byte >= 0xF0, do: 4
  defp utf8_length(byte) when byte >= 0xE0, do: 3
  defp utf8_length(_byte), do: 2

  defp json_like?(body, content_type) do
    String.contains?(String.downcase(content_type), "json") or
      String.starts_with?(String.trim_leading(body), ["{", "["])
  end

  # Salix.Telemetry outcome vocabulary: a remote refusal is `rejected`, a
  # remote failure `failed`; `error` is kept for the transport.
  defp outcome(status) when status in 200..299, do: "ok"
  defp outcome(status) when status in 400..499, do: "rejected"
  defp outcome(status) when status in 500..599, do: "failed"
  defp outcome(_status), do: "other"

  defp format_transport_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_transport_reason(reason), do: inspect(reason) |> String.slice(0, 256)

  defp emit(outcome, elapsed_ms) do
    Salix.Telemetry.emit_operation(
      "salix_agent",
      "web_http_request",
      "salix",
      outcome,
      System.convert_time_unit(elapsed_ms, :millisecond, :native)
    )
  end

  defp raw(args, key), do: Map.get(args, key, Map.get(args, String.to_atom(key)))
end
