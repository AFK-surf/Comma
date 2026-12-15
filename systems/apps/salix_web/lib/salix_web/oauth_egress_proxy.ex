defmodule SalixWeb.OAuthEgressProxy do
  @moduledoc """
  Controlled outbound egress proxy for Feishu / Lark user OAuth credentials
  carrying IM send scopes used inside sandbox scripts (`compute.exec` /
  `process.start`).

  Mounted at `/v1/oauth/egress-proxy/:provider/*rest`. Sandbox scripts receive
  a short-lived HMAC-signed proxy credential (`cpx1.<payload>.<mac>`) and
  `<PROVIDER>_API_BASE_URL` pointing here; raw `u-...` user access tokens never
  leave the server.

  Every request is verified fail-closed against:
    1. `Authorization: Bearer cpx1....` signature and expiry (`EgressProxyToken`);
    2. Route `:provider` == token `"provider"` (`"feishu"` | `"lark"`);
    3. Path allowlist (`/open-apis/...`) and IM/message write blocklist
       (`EgressPolicy`);
    4. Bounded in-flight concurrency (global and per-connection ETS counters;
       `429` with `retry-after: 1` when saturated);
    5. Live Group governance (non-`privacy`, strict Swarm lead rules when active),
       live Group OAuth binding (exists, enabled, matching `connection_id`,
       matching `owner`), live OAuth connection (exists, matching `"tenant"` and
       `"provider"`, not `revoked` or `reauthorization_required`), and live
       organization 4A `require_directory_email_match` policy;
    6. Official upstream host binding with `redirect: false`, request/response
       10 MiB caps, strict header allowlists, `token_refused?` detection, and
       defensive token redaction on responses.
  """

  import Plug.Conn

  alias Salix.Control.{OAuthApps, OAuthBindings}
  alias SalixAgent.{OAuthCredentials, SwarmGovernance}
  alias SalixStore.OAuth.{EgressPolicy, EgressProxyToken}
  alias SalixStore.OAuth.LarkSuite.OrgPolicy
  alias SalixWeb.OAuthEgressProxy.Limiter

  @allowed_methods ~w(GET HEAD POST PUT PATCH DELETE)
  @max_request_bytes 10 * 1024 * 1024
  @max_response_bytes 10 * 1024 * 1024
  @upstream_timeout_ms 30_000
  @upstream_connect_timeout_ms 10_000
  @refresh_leeway_ms 60_000

  @allowed_request_headers MapSet.new([
                             "content-type",
                             "accept",
                             "accept-language",
                             "x-lark-request-id"
                           ])

  @allowed_response_headers MapSet.new([
                              "content-type",
                              "x-tt-logid",
                              "x-ogw-ratelimit-limit",
                              "x-ogw-ratelimit-reset",
                              "x-slack-req-id",
                              "retry-after"
                            ])

  @doc false
  @spec reset_inflight_for_test() :: :ok
  def reset_inflight_for_test, do: Limiter.reset_for_test()

  @doc "Maximum request and response body size in bytes (10 MiB)."
  @spec max_body_bytes() :: pos_integer()
  def max_body_bytes, do: @max_request_bytes

  @doc "Handle one proxied Feishu/Lark API request."
  @spec serve(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def serve(conn, provider) do
    with {:ok, token} <- extract_bearer_token(conn),
         {:ok, claims} <- verify_proxy_token(token),
         :ok <- verify_provider(provider, claims),
         :ok <- verify_method(conn.method),
         {:ok, safe_path} <- verify_path(provider, conn.method, conn.request_path) do
      serve_with_concurrency_gate(conn, provider, safe_path, claims)
    else
      {:error, status, code, message} ->
        send_json_error(conn, status, code, message)
    end
  end

  defp serve_with_concurrency_gate(conn, provider, safe_path, claims) do
    tenant_id = claims["tenant_id"]
    connection_id = claims["connection_id"]

    case Limiter.acquire(tenant_id, connection_id) do
      {:ok, lease_ref} ->
        try do
          with {:ok, conn_record} <- verify_live_authorization(claims, conn.method, safe_path),
               {:ok, body, conn} <- read_bounded_request_body(conn),
               {:ok, adapter, real_token} <- resolve_real_token(claims, conn_record) do
            forward_request(
              conn,
              provider,
              safe_path,
              body,
              adapter,
              connection_id,
              real_token
            )
          else
            {:error, status, code, message} ->
              send_json_error(conn, status, code, message)
          end
        after
          Limiter.release(lease_ref)
        end

      {:error, :too_many_requests} ->
        conn
        |> put_resp_header("retry-after", "1")
        |> send_json_error(
          429,
          "too_many_requests",
          "too many concurrent egress proxy requests; retry shortly"
        )
    end
  end

  defp extract_bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] when is_binary(token) and token != "" ->
        {:ok, String.trim(token)}

      _ ->
        {:error, 401, "unauthorized", "missing or invalid Authorization Bearer token"}
    end
  end

  defp verify_proxy_token(token) do
    case EgressProxyToken.verify(token) do
      {:ok, claims} ->
        {:ok, claims}

      {:error, :expired} ->
        {:error, 401, "token_expired", "egress proxy token has expired"}

      {:error, _reason} ->
        {:error, 401, "invalid_token", "invalid egress proxy token"}
    end
  end

  defp verify_provider(provider, %{"provider" => claim_provider})
       when provider in ["feishu", "lark", "slack"] and provider == claim_provider,
       do: :ok

  defp verify_provider(_provider, _claims),
    do: {:error, 403, "provider_mismatch", "egress proxy token does not match route provider"}

  defp verify_method(method) do
    if String.upcase(to_string(method)) in @allowed_methods do
      :ok
    else
      {:error, 405, "method_not_allowed", "HTTP method is not allowed by egress proxy"}
    end
  end

  defp verify_path(provider, method, request_path) when is_binary(request_path) do
    prefix = "/v1/oauth/egress-proxy/" <> provider

    if String.starts_with?(request_path, prefix) do
      raw_upstream_path =
        binary_part(request_path, byte_size(prefix), byte_size(request_path) - byte_size(prefix))

      expected_prefix = if provider == "slack", do: "/api/", else: "/open-apis/"

      cond do
        raw_upstream_path == "" or not String.starts_with?(raw_upstream_path, "/") ->
          {:error, 403, "path_not_allowed", "upstream path must start with #{expected_prefix}"}

        not EgressPolicy.allowed_proxy_path?(provider, raw_upstream_path) ->
          {:error, 403, "path_not_allowed",
           "upstream path must be a valid #{expected_prefix} path"}

        EgressPolicy.blocked_member_im_path?(provider, method, raw_upstream_path) ->
          {:error, 403, "im_send_blocked_by_egress_proxy",
           "#{provider} IM write endpoints are blocked by the egress proxy; use personal_im.send_message instead"}

        true ->
          case EgressPolicy.sanitize_forward_path(provider, raw_upstream_path) do
            {:ok, safe_path} ->
              {:ok, safe_path}

            {:error, :invalid_path} ->
              {:error, 403, "path_not_allowed",
               "upstream path contains disallowed segments or encoding"}
          end
      end
    else
      {:error, 403, "path_not_allowed", "invalid egress proxy route prefix"}
    end
  end

  defp verify_path(_provider, _method, _request_path),
    do: {:error, 403, "path_not_allowed", "invalid request path"}

  defp verify_live_authorization(
         %{
           "tenant_id" => tenant_id,
           "group_id" => group_id,
           "provider" => provider,
           "alias" => alias_name,
           "connection_id" => connection_id,
           "owner" => owner
         },
         method,
         safe_path
       ) do
    with {:ok, group} <- check_group(group_id, tenant_id),
         {:ok, _binding} <-
           check_binding(group, group_id, provider, alias_name, connection_id, owner),
         {:ok, conn_record} <- check_connection(connection_id, tenant_id, provider),
         :ok <- check_org_member_im_policy(group_id, provider, conn_record, method, safe_path) do
      {:ok, conn_record}
    end
  end

  defp check_group(group_id, tenant_id) do
    case SwarmGovernance.group(group_id, tenant_id) do
      {:ok, %{"project_kind" => "privacy"}} ->
        {:error, 403, "privacy_group_forbidden", "egress proxy is disabled for privacy groups"}

      {:ok, group} when is_map(group) ->
        {:ok, group}

      {:error, _reason} ->
        {:error, 403, "group_unavailable", "unable to verify group governance policy"}
    end
  end

  defp check_binding(group, group_id, provider, alias_name, connection_id, owner) do
    binding =
      OAuthBindings.list(group_id)
      |> Enum.find(fn b -> b["provider"] == provider and b["alias"] == alias_name end)

    cond do
      is_nil(binding) ->
        {:error, 403, "binding_not_found", "OAuth binding is no longer present for this group"}

      Map.get(binding, "enabled", true) == false ->
        {:error, 403, "binding_disabled", "OAuth binding is disabled"}

      binding["connection_id"] != connection_id ->
        {:error, 403, "connection_rebound", "OAuth binding now points to a different connection"}

      not OAuthCredentials.usable_by?(binding, owner) ->
        {:error, 403, "owner_mismatch", "OAuth binding does not belong to token owner"}

      SwarmGovernance.strict?(group) and
          SwarmGovernance.authorize_credential(group, binding, provider, binding) != :ok ->
        {:error, 403, "governance_forbidden",
         "OAuth binding is not authorized under strict Swarm governance"}

      true ->
        {:ok, binding}
    end
  end

  defp check_connection(connection_id, tenant_id, provider) do
    case SalixStore.OAuth.get(connection_id) do
      {:ok, conn_record} when is_map(conn_record) ->
        cond do
          conn_record["tenant"] != tenant_id ->
            {:error, 403, "tenant_mismatch", "OAuth connection tenant mismatch"}

          conn_record["provider"] != provider ->
            {:error, 403, "provider_mismatch", "OAuth connection provider mismatch"}

          conn_record["status"] in ["revoked", "reauthorization_required"] ->
            {:error, 403, "connection_inactive", "OAuth connection is #{conn_record["status"]}"}

          true ->
            {:ok, conn_record}
        end

      _ ->
        {:error, 403, "connection_not_found", "OAuth connection is no longer available"}
    end
  end

  # Single org member_im_policy lookup per request: enforces both 4A
  # `require_directory_email_match` and 3B `disabled_personal_im_capabilities`
  # with zero extra RPCs, failing closed when the policy cannot be fetched.
  defp check_org_member_im_policy(_group_id, "slack", _conn_record, _method, _safe_path), do: :ok

  defp check_org_member_im_policy(group_id, provider, conn_record, method, safe_path) do
    case OrgPolicy.for_group(group_id) do
      {:ok, :not_team} ->
        :ok

      {:error, :org_policy_unavailable} ->
        if conn_record["verification_method"] != "device_directory_email" do
          {:error, 403, "directory_email_verification_required",
           "organization policy requires a directory-email-verified account"}
        else
          {:error, 403, "org_policy_unavailable",
           "organization member IM policy is currently unavailable"}
        end

      {:ok, {:team, policy}} ->
        cond do
          policy.require_directory_email_match == true and
              conn_record["verification_method"] != "device_directory_email" ->
            {:error, 403, "directory_email_verification_required",
             "organization policy requires a directory-email-verified account"}

          policy.disabled_personal_im_capabilities != [] ->
            capability =
              case EgressPolicy.decode_and_normalize_path(safe_path) do
                {:ok, normalized} -> EgressPolicy.path_capability(method, normalized)
                :invalid -> nil
              end

            cond do
              capability == :core ->
                :ok

              is_binary(capability) and OrgPolicy.capability_disabled?(policy, capability) ->
                {:error, 403, "capability_disabled_by_org_policy",
                 "organization policy disables #{capability} for #{provider} member access"}

              is_nil(capability) ->
                {:error, 403, "capability_disabled_by_org_policy",
                 "organization policy disables personal IM capabilities; unclassified #{provider} path is blocked fail-closed"}

              true ->
                :ok
            end

          true ->
            :ok
        end
    end
  end

  defp read_bounded_request_body(%Plug.Conn{method: method} = conn)
       when method in ["GET", "HEAD"] do
    {:ok, "", conn}
  end

  defp read_bounded_request_body(conn) do
    read_chunks(conn, 0, [])
  end

  defp read_chunks(conn, total, acc) do
    remaining = @max_request_bytes - total
    chunk_limit = min(remaining + 1, 1_048_576)

    case Plug.Conn.read_body(conn, length: remaining + 1, read_length: chunk_limit) do
      {:ok, chunk, conn} ->
        new_total = total + byte_size(chunk)

        if new_total > @max_request_bytes do
          {:error, 413, "payload_too_large", "request body exceeds 10 MiB limit"}
        else
          {:ok, IO.iodata_to_binary(Enum.reverse([chunk | acc])), conn}
        end

      {:more, chunk, conn} ->
        new_total = total + byte_size(chunk)

        if new_total > @max_request_bytes do
          {:error, 413, "payload_too_large", "request body exceeds 10 MiB limit"}
        else
          read_chunks(conn, new_total, [chunk | acc])
        end

      {:error, _reason} ->
        {:error, 400, "invalid_request_body", "failed to read request body"}
    end
  end

  defp resolve_real_token(
         %{
           "tenant_id" => tenant_id,
           "group_id" => group_id,
           "provider" => provider,
           "alias" => alias_name,
           "connection_id" => connection_id
         },
         conn_record
       ) do
    with {:ok, adapter} <- adapter_for(provider),
         {:ok, fresh_conn} <-
           maybe_refresh(
             adapter,
             tenant_id,
             group_id,
             provider,
             alias_name,
             connection_id,
             conn_record
           ),
         {:ok, real_token} <- extract_access_token(adapter, fresh_conn) do
      {:ok, adapter, real_token}
    end
  end

  defp adapter_for(provider) do
    case adapters_fn().(provider) do
      {:ok, adapter} -> {:ok, adapter}
      _ -> {:error, 403, "unsupported_provider", "OAuth provider is not supported"}
    end
  end

  defp maybe_refresh(
         adapter,
         tenant_id,
         group_id,
         provider,
         alias_name,
         connection_id,
         conn_record
       ) do
    now = SystemsClock.system_time(:millisecond)
    expires_at = conn_record["expires_at"]

    cond do
      not is_integer(expires_at) or expires_at <= 0 ->
        {:ok, conn_record}

      now < expires_at - @refresh_leeway_ms ->
        {:ok, conn_record}

      true ->
        do_refresh(
          adapter,
          tenant_id,
          group_id,
          provider,
          alias_name,
          connection_id,
          conn_record,
          now
        )
    end
  end

  defp do_refresh(
         adapter,
         tenant_id,
         group_id,
         provider,
         alias_name,
         connection_id,
         conn_record,
         now
       ) do
    with {:ok, app} <- connection_app(tenant_id, provider, alias_name, conn_record) do
      refresher = fn record ->
        case refresher_fn().(adapter, app, record) do
          {:ok, tokens} when is_map(tokens) -> {:ok, sanitize_tokens(tokens, record)}
          {:error, _} = err -> err
          other -> {:error, "unexpected refresh result: #{inspect(other)}"}
        end
      end

      case SalixStore.OAuth.valid_token(connection_id, refresher,
             now: now,
             leeway_ms: @refresh_leeway_ms
           ) do
        {:ok, _token} ->
          case SalixStore.OAuth.get(connection_id) do
            {:ok, reloaded} ->
              {:ok, reloaded}

            _ ->
              {:error, 502, "token_refresh_failed", "failed to reload refreshed OAuth connection"}
          end

        {:error, :reauthorization_required} ->
          mark_reauthorization_required(
            connection_id,
            conn_record,
            group_id,
            provider,
            alias_name
          )

          {:error, 403, "reauthorization_required", "OAuth connection requires reauthorization"}

        {:error, reason} ->
          if invalid_grant?(reason) do
            mark_reauthorization_required(
              connection_id,
              conn_record,
              group_id,
              provider,
              alias_name
            )

            {:error, 403, "reauthorization_required", "OAuth connection requires reauthorization"}
          else
            {:error, 502, "token_refresh_failed", "failed to refresh OAuth access token"}
          end
      end
    end
  end

  defp mark_reauthorization_required(connection_id, conn_record, group_id, provider, alias_name) do
    with :ok <- SalixStore.OAuth.mark_reauthorization_required(connection_id, conn_record),
         {:ok, %{"status" => "reauthorization_required"}} <- SalixStore.OAuth.get(connection_id) do
      SalixAgent.Ports.OwnerAlerts.notify(
        group_id,
        "reauthorization_required",
        provider <> "/" <> alias_name,
        %{"provider" => provider, "alias" => alias_name}
      )
    end

    :ok
  end

  defp connection_app(tenant_id, provider, _alias_name, %{"app_source" => source})
       when is_map(source) do
    case SalixWeb.OAuthFlow.source_app(tenant_id, provider, source) do
      {:ok, app} when is_map(app) -> {:ok, app}
      _ -> {:error, 403, "oauth_app_unavailable", "OAuth source app is not configured"}
    end
  end

  defp connection_app(tenant_id, provider, alias_name, _conn_record) do
    lookup =
      if provider in ["feishu", "lark"] and alias_name == "#{provider}-member",
        do: OAuthApps.get_own(tenant_id, provider),
        else: OAuthApps.get(tenant_id, provider)

    case lookup do
      {:ok, %{"client_id" => cid, "client_secret" => secret} = app}
      when is_binary(cid) and cid != "" and is_binary(secret) and secret != "" ->
        {:ok, app}

      _ ->
        {:error, 403, "oauth_app_unavailable", "provider OAuth app is not configured"}
    end
  end

  defp sanitize_tokens(tokens, record) do
    access_token = to_string(tokens["access_token"] || "")

    if access_token == "" or access_token == record["access_token"] do
      %{}
    else
      tokens
      |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
      |> Map.new()
      |> then(fn m -> if m["scopes"] in [nil, []], do: Map.delete(m, "scopes"), else: m end)
    end
  end

  defp invalid_grant?(reason) when is_binary(reason) do
    msg = String.downcase(reason)

    String.contains?(msg, "invalid_grant") or String.contains?(msg, "invalid grant") or
      String.contains?(msg, "expired_token")
  end

  defp invalid_grant?(_reason), do: false

  defp extract_access_token(adapter, conn_record) do
    case adapter.resolve_credential_value(conn_record, "access_token") do
      {:ok, token} when is_binary(token) and token != "" ->
        {:ok, token}

      _ ->
        {:error, 403, "access_token_unavailable", "OAuth access token is unavailable"}
    end
  end

  defp forward_request(conn, provider, safe_path, body, adapter, connection_id, real_token) do
    upstream_base = EgressPolicy.upstream_base_url(provider)

    upstream_url =
      case conn.query_string do
        qs when is_binary(qs) and qs != "" -> "#{upstream_base}#{safe_path}?#{qs}"
        _ -> "#{upstream_base}#{safe_path}"
      end

    upstream_host = URI.parse(upstream_base).host

    req_headers =
      conn.req_headers
      |> filter_request_headers()
      |> Kernel.++([{"authorization", "Bearer " <> real_token}])

    request = %{
      method: conn.method,
      url: upstream_url,
      headers: req_headers,
      body: body,
      redirect: false,
      receive_timeout: @upstream_timeout_ms,
      max_response_bytes: @max_response_bytes
    }

    case perform_upstream(request) do
      {:ok, %{status: status, headers: resp_headers, body: resp_body}}
      when is_integer(status) and is_binary(resp_body) ->
        if byte_size(resp_body) > @max_response_bytes do
          send_json_error(
            conn,
            502,
            "upstream_response_too_large",
            "upstream response exceeds 10 MiB limit"
          )
        else
          maybe_mark_token_refused(
            adapter,
            upstream_host,
            status,
            resp_body,
            connection_id,
            real_token
          )

          safe_body = redact_secret(resp_body, real_token)

          conn =
            resp_headers
            |> filter_response_headers()
            |> Enum.reduce(conn, fn {name, value}, acc ->
              put_resp_header(acc, name, redact_secret(value, real_token))
            end)
            |> put_resp_header("cache-control", "no-store")
            |> put_resp_header("x-content-type-options", "nosniff")

          send_resp(conn, status, safe_body)
        end

      {:error, :upstream_response_too_large} ->
        send_json_error(
          conn,
          502,
          "upstream_response_too_large",
          "upstream response exceeds 10 MiB limit"
        )

      {:error, _reason} ->
        send_json_error(conn, 502, "upstream_request_failed", "upstream API request failed")
    end
  end

  defp filter_request_headers(headers) do
    headers
    |> Enum.reduce([], fn {name, value}, acc ->
      down = name |> to_string() |> String.trim() |> String.downcase()

      if MapSet.member?(@allowed_request_headers, down) and is_binary(value) and
           not String.contains?(value, ["\r", "\n"]) do
        [{down, value} | acc]
      else
        acc
      end
    end)
    |> Enum.reverse()
  end

  defp filter_response_headers(headers) when is_map(headers) do
    headers
    |> Enum.flat_map(fn
      {name, values} when is_list(values) ->
        Enum.map(values, fn v -> {name, to_string(v)} end)

      {name, value} ->
        [{name, to_string(value)}]
    end)
    |> filter_response_headers()
  end

  defp filter_response_headers(headers) when is_list(headers) do
    headers
    |> Enum.reduce([], fn {name, value}, acc ->
      down = name |> to_string() |> String.trim() |> String.downcase()

      if MapSet.member?(@allowed_response_headers, down) and is_binary(value) and
           not String.contains?(value, ["\r", "\n"]) do
        [{down, value} | acc]
      else
        acc
      end
    end)
    |> Enum.reverse()
  end

  defp filter_response_headers(_headers), do: []

  defp perform_upstream(request) do
    case SystemsRuntime.get_env(:salix_web, :oauth_egress_proxy_http_client) do
      client when is_function(client, 1) ->
        client.(request)

      _ ->
        default_http_client(request)
    end
  end

  defp default_http_client(request) do
    method = request.method |> String.downcase() |> String.to_existing_atom()
    max_bytes = request.max_response_bytes

    req_opts =
      [
        method: method,
        url: request.url,
        headers: request.headers,
        redirect: false,
        retry: false,
        decode_body: false,
        receive_timeout: request.receive_timeout,
        connect_options: [timeout: @upstream_connect_timeout_ms],
        into: fn {:data, chunk}, {req, resp} ->
          chunks = Req.Response.get_private(resp, :proxy_chunks, [])
          total = Req.Response.get_private(resp, :proxy_bytes, 0) + byte_size(chunk)

          if total > max_bytes do
            resp = Req.Response.put_private(resp, :proxy_too_large, true)
            {:halt, {req, resp}}
          else
            resp =
              resp
              |> Req.Response.put_private(:proxy_chunks, [chunk | chunks])
              |> Req.Response.put_private(:proxy_bytes, total)

            {:cont, {req, resp}}
          end
        end
      ]
      |> maybe_put_body(request.method, request.body)

    case Req.request(req_opts) do
      {:ok, %Req.Response{} = resp} ->
        if Req.Response.get_private(resp, :proxy_too_large, false) do
          {:error, :upstream_response_too_large}
        else
          body =
            resp
            |> Req.Response.get_private(:proxy_chunks, [])
            |> Enum.reverse()
            |> IO.iodata_to_binary()

          {:ok, %{status: resp.status, headers: resp.headers, body: body}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_put_body(opts, method, _body) when method in ["GET", "HEAD"], do: opts

  defp maybe_put_body(opts, _method, body) when is_binary(body),
    do: Keyword.put(opts, :body, body)

  defp maybe_put_body(opts, _method, _body), do: opts

  defp maybe_mark_token_refused(adapter, host, status, body, connection_id, real_token) do
    with true <- is_binary(host) and host != "",
         true <- Code.ensure_loaded?(adapter) and function_exported?(adapter, :token_refused?, 3),
         {:ok, decoded} <- Jason.decode(body),
         true <- adapter.token_refused?(host, status, decoded) == true do
      _ = SalixStore.OAuth.mark_token_refused(connection_id, real_token)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp redact_secret(text, secret)
       when is_binary(text) and is_binary(secret) and secret != "" do
    String.replace(text, secret, "[REDACTED]")
  end

  defp redact_secret(text, _secret), do: text

  defp send_json_error(conn, status, code, message) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> send_resp(status, Jason.encode!(%{error: code, message: message}))
  end

  defp adapters_fn do
    SystemsRuntime.get_env(
      :salix_agent,
      :oauth_adapters_fn,
      &SalixStore.OAuth.Adapters.for_provider/1
    )
  end

  defp refresher_fn do
    SystemsRuntime.get_env(:salix_agent, :oauth_refresher_fn, fn adapter, app, conn ->
      adapter.refresh(app, conn)
    end)
  end
end
