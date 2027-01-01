defmodule Comma.Synchronicity.HTTP do
  @moduledoc """
  Req adapter for the Synchronicity control-plane internal routes under
  `/internal/v1/integrations/comma/workspaces/{workspace_id}`, all with the
  shared provisioning bearer: `PUT` provisions the Workspace's org + default
  network and ensures the owner's identity/membership (idempotent by
  workspace id); `POST .../devices` enrolls a device; `POST .../api-keys`
  mints a member org key for the Workspace's org and `DELETE
  .../api-keys/{key_id}` revokes one.

  The provisioning secret and base URL come from `:comma_core, :synchronicity`
  config and never leave the server. Responses are classified into a small
  tagged set that convergence maps to a durable outcome.
  """

  @behaviour Comma.Synchronicity.Client

  @connect_timeout 5_000
  @idempotent_receive_timeout 8_000
  @mint_receive_timeout 15_000
  @idempotent_total_budget_ms 24_000
  @idempotent_min_retry_buffer_ms 250
  @idempotent_retry_delays_ms [250, 750]

  @impl true
  def provision_workspace(workspace_id, workspace_name, owner)
      when is_binary(workspace_id) and is_binary(workspace_name) and is_map(owner) do
    config = Comma.Synchronicity.config!()

    options =
      build_request_options(
        [
          method: :put,
          url:
            config.base_url <>
              "/internal/v1/integrations/comma/workspaces/" <> URI.encode(workspace_id),
          headers: [{"authorization", "Bearer " <> config.provisioning_secret}],
          json: %{"name" => workspace_name, "owner" => owner_body(owner)},
          receive_timeout: @idempotent_receive_timeout
        ],
        config.req_options
      )

    case request_idempotent(options) do
      {:ok, %Req.Response{status: status, body: body}} -> classify(status, body)
      {:error, reason} -> {:error, {:retryable, transport_reason(reason)}}
    end
  end

  @impl true
  def enroll_device(workspace_id, nk, label, owner)
      when is_binary(workspace_id) and is_binary(nk) and is_binary(label) and is_map(owner) do
    config = Comma.Synchronicity.config!()

    options =
      build_request_options(
        [
          method: :post,
          url:
            config.base_url <>
              "/internal/v1/integrations/comma/workspaces/" <>
              URI.encode(workspace_id) <> "/devices",
          headers: [{"authorization", "Bearer " <> config.provisioning_secret}],
          json: %{"nk" => nk, "label" => label, "owner" => owner_body(owner)},
          receive_timeout: @idempotent_receive_timeout
        ],
        config.req_options
      )

    case request_idempotent(options) do
      {:ok, %Req.Response{status: status, body: body}} -> classify_device(status, body)
      {:error, reason} -> {:error, {:retryable, transport_reason(reason)}}
    end
  end

  @impl true
  def mint_api_key(workspace_id, owner, name)
      when is_binary(workspace_id) and is_map(owner) and is_binary(name) do
    config = Comma.Synchronicity.config!()

    options =
      build_request_options(
        [
          method: :post,
          url:
            config.base_url <>
              "/internal/v1/integrations/comma/workspaces/" <>
              URI.encode(workspace_id) <> "/api-keys",
          headers: [{"authorization", "Bearer " <> config.provisioning_secret}],
          json: %{"name" => name, "owner" => owner_body(owner)},
          receive_timeout: @mint_receive_timeout
        ],
        config.req_options
      )

    case Process.get(:synchronicity_http_deadline_ms) do
      caller_deadline_ms when is_integer(caller_deadline_ms) ->
        remaining_ms = caller_deadline_ms - SystemsClock.monotonic_time(:millisecond)

        if remaining_ms <= 0 do
          {:error, {:retryable, {Req.TransportError, :timeout}}}
        else
          attempt_options = clamp_receive_timeout(options, remaining_ms)

          case Req.request(Req.new(attempt_options)) do
            {:ok, %Req.Response{status: status, body: body}} -> classify_key(status, body)
            {:error, reason} -> {:error, {:retryable, transport_reason(reason)}}
          end
        end

      _ ->
        case Req.request(Req.new(options)) do
          {:ok, %Req.Response{status: status, body: body}} -> classify_key(status, body)
          {:error, reason} -> {:error, {:retryable, transport_reason(reason)}}
        end
    end
  end

  @impl true
  def revoke_api_key(workspace_id, key_id) when is_binary(workspace_id) and is_binary(key_id) do
    config = Comma.Synchronicity.config!()

    options =
      build_request_options(
        [
          method: :delete,
          url:
            config.base_url <>
              "/internal/v1/integrations/comma/workspaces/" <>
              URI.encode(workspace_id) <> "/api-keys/" <> URI.encode(key_id),
          headers: [{"authorization", "Bearer " <> config.provisioning_secret}],
          receive_timeout: @idempotent_receive_timeout
        ],
        config.req_options
      )

    case request_idempotent(options) do
      {:ok, %Req.Response{status: status, body: body}} -> classify_revoke(status, body)
      {:error, reason} -> {:error, {:retryable, transport_reason(reason)}}
    end
  end

  @doc """
  Maps an HTTP status + decoded body to a durable outcome. Pure, so the
  branching is unit-tested without a transport. Success is nested under
  `result` (the create path wraps it with the zone serial). `org_slug` is
  what the org API routes by; a control plane that predates it answers
  without one, and the slug then arrives with the first minted key.
  """
  def classify(status, %{"result" => result}) when status in 200..299 do
    case result do
      %{
        "org_id" => org_id,
        "network_id" => network_id,
        "sync_user_id" => sync_user_id,
        "created" => created
      } ->
        {:ok,
         %{
           sync_org_id: org_id,
           sync_org_slug: optional_string(result["org_slug"]),
           sync_network_id: network_id,
           sync_user_id: sync_user_id,
           created: created
         }}

      _ ->
        {:error, {:invalid, :malformed_success_body}}
    end
  end

  def classify(status, _body) when status in 200..299,
    do: {:error, {:invalid, :malformed_success_body}}

  def classify(409, body) do
    case error_code(body) do
      "explicit_link_required" -> {:error, :explicit_link_required}
      other -> {:error, {:invalid, {:conflict, other}}}
    end
  end

  def classify(status, _body) when status in [401, 403], do: {:error, :auth}

  def classify(status, _body) when status == 429 or status in 500..599,
    do: {:error, {:retryable, {:status, status}}}

  def classify(400, body), do: {:error, {:invalid, {:bad_request, error_code(body)}}}

  def classify(status, _body), do: {:error, {:invalid, {:unexpected_status, status}}}

  @doc """
  Device-enrollment counterpart to `classify/2`. Success carries the device id
  + assigned network + domain; a 404 means the Workspace has no org yet.
  """
  def classify_device(status, %{"result" => result}) when status in 200..299 do
    case result do
      %{
        "device_id" => device_id,
        "network" => network,
        "domain" => domain,
        "created" => created
      } ->
        {:ok, %{device_id: device_id, network: network, domain: domain, created: created}}

      _ ->
        {:error, {:invalid, :malformed_success_body}}
    end
  end

  def classify_device(status, _body) when status in 200..299,
    do: {:error, {:invalid, :malformed_success_body}}

  def classify_device(404, body) do
    case error_code(body) do
      code when code in ["workspace_not_provisioned", "not_found"] ->
        {:error, :not_provisioned}

      _ ->
        {:error, {:retryable, {:status, 404}}}
    end
  end

  def classify_device(409, body),
    do: {:error, {:invalid, {:conflict, error_code(body)}}}

  def classify_device(status, _body) when status in [401, 403], do: {:error, :auth}

  def classify_device(status, _body) when status == 429 or status in 500..599,
    do: {:error, {:retryable, {:status, status}}}

  def classify_device(400, body), do: {:error, {:invalid, {:bad_request, error_code(body)}}}

  def classify_device(status, _body), do: {:error, {:invalid, {:unexpected_status, status}}}

  @doc """
  Key-mint counterpart to `classify/2`. Success carries the one-time token
  beside the ids the org API routes by; a 404 means the Workspace has no org
  yet.
  """
  def classify_key(status, %{"result" => %{} = result}) when status in 200..299 do
    case result do
      %{
        "key_id" => key_id,
        "token" => token,
        "prefix" => prefix,
        "org_id" => org_id,
        "org_slug" => org_slug,
        "network" => network,
        "expires_at" => expires_at
      }
      when is_binary(key_id) and is_binary(token) and is_binary(prefix) and is_binary(org_id) and
             is_binary(org_slug) and is_binary(network) and is_integer(expires_at) and
             expires_at >= 0 ->
        trimmed_key_id = String.trim(key_id)
        trimmed_token = String.trim(token)
        trimmed_org_id = String.trim(org_id)
        trimmed_org_slug = String.trim(org_slug)

        if trimmed_key_id != "" and trimmed_token != "" and trimmed_org_id != "" and
             trimmed_org_slug != "" do
          {:ok,
           %{
             key_id: trimmed_key_id,
             token: trimmed_token,
             prefix: prefix,
             org_id: trimmed_org_id,
             org_slug: trimmed_org_slug,
             network: String.trim(network),
             expires_at: expires_at
           }}
        else
          malformed_key_result(result)
        end

      _ ->
        malformed_key_result(result)
    end
  end

  def classify_key(status, _body) when status in 200..299,
    do: {:error, {:invalid, :malformed_success_body}}

  def classify_key(404, _body), do: {:error, :not_provisioned}
  def classify_key(status, _body) when status in [401, 403], do: {:error, :auth}

  def classify_key(status, _body) when status == 429 or status in 500..599,
    do: {:error, {:retryable, {:status, status}}}

  def classify_key(400, body), do: {:error, {:invalid, {:bad_request, error_code(body)}}}
  def classify_key(status, _body), do: {:error, {:invalid, {:unexpected_status, status}}}

  defp malformed_key_result(%{"key_id" => key_id}) when is_binary(key_id) do
    case String.trim(key_id) do
      "" -> {:error, {:invalid, :malformed_success_body}}
      trimmed -> {:error, {:invalid, {:malformed_success_body, trimmed}}}
    end
  end

  defp malformed_key_result(_result), do: {:error, {:invalid, :malformed_success_body}}

  @doc """
  Revocation outcome. A 404 is `:not_found` whether the key was never this
  Workspace's or is already gone; the control plane answers the same for both.
  """
  def classify_revoke(status, _body) when status in 200..299, do: :ok

  def classify_revoke(404, body) do
    case error_code(body) do
      "workspace_not_provisioned" -> {:error, :not_provisioned}
      _ -> {:error, :not_found}
    end
  end

  def classify_revoke(status, _body) when status in [401, 403], do: {:error, :auth}

  def classify_revoke(status, _body) when status == 429 or status in 500..599,
    do: {:error, {:retryable, {:status, status}}}

  def classify_revoke(400, body), do: {:error, {:invalid, {:bad_request, error_code(body)}}}
  def classify_revoke(status, _body), do: {:error, {:invalid, {:unexpected_status, status}}}

  defp build_request_options(base_options, req_options) do
    merged = Keyword.merge(base_options, req_options)

    merged =
      if Keyword.has_key?(merged, :finch) do
        merged
      else
        connect_options =
          case Keyword.get(req_options, :connect_options) do
            custom when is_list(custom) -> Keyword.merge([timeout: @connect_timeout], custom)
            _ -> [timeout: @connect_timeout]
          end

        Keyword.put(merged, :connect_options, connect_options)
      end

    Keyword.put(merged, :retry, false)
  end

  defp request_idempotent(options) do
    now_ms = SystemsClock.monotonic_time(:millisecond)
    default_deadline_ms = now_ms + @idempotent_total_budget_ms

    deadline_ms =
      case Process.get(:synchronicity_http_deadline_ms) do
        caller_deadline_ms when is_integer(caller_deadline_ms) ->
          min(default_deadline_ms, caller_deadline_ms)

        _ ->
          default_deadline_ms
      end

    do_request_idempotent(options, @idempotent_retry_delays_ms, deadline_ms)
  end

  defp do_request_idempotent(options, delays_ms, deadline_ms) do
    remaining_ms = deadline_ms - SystemsClock.monotonic_time(:millisecond)

    if remaining_ms <= 0 do
      {:error, %Req.TransportError{reason: :timeout}}
    else
      attempt_options = clamp_receive_timeout(options, remaining_ms)

      case run_bounded_request(attempt_options, remaining_ms) do
        {:ok, %Req.Response{status: status, body: body}} = response ->
          if retryable_response?(status, body) do
            maybe_retry(options, delays_ms, deadline_ms, response)
          else
            response
          end

        {:error, _reason} = error ->
          maybe_retry(options, delays_ms, deadline_ms, error)
      end
    end
  end

  defp run_bounded_request(_options, remaining_ms) when remaining_ms <= 0,
    do: {:error, %Req.TransportError{reason: :timeout}}

  defp run_bounded_request(options, remaining_ms) do
    case SystemsClock.run_bounded(fn -> Req.request(Req.new(options)) end, remaining_ms) do
      {:ok, result} -> result
      :timeout -> {:error, %Req.TransportError{reason: :timeout}}
      {:exit, {kind, reason}} -> :erlang.raise(kind, reason, [])
      {:exit, reason} -> exit(reason)
    end
  end

  defp maybe_retry(options, [default_delay_ms | rest], deadline_ms, result) do
    delay_ms = retry_delay_ms(result, default_delay_ms)
    remaining_ms = deadline_ms - SystemsClock.monotonic_time(:millisecond)

    if remaining_ms > delay_ms + @idempotent_min_retry_buffer_ms do
      if delay_ms > 0, do: SystemsClock.sleep(delay_ms)
      remaining_after_sleep = deadline_ms - SystemsClock.monotonic_time(:millisecond)

      if remaining_after_sleep > 0 do
        do_request_idempotent(options, rest, deadline_ms)
      else
        result
      end
    else
      result
    end
  end

  defp maybe_retry(_options, [], _deadline_ms, result), do: result

  @max_retry_after_cap_ms 86_400_000

  defp retry_delay_ms({:ok, %Req.Response{status: status} = response}, default_delay_ms)
       when status in [429, 503] do
    case Req.Response.get_header(response, "retry-after") do
      [value | _] when is_binary(value) ->
        parse_retry_after_ms(String.trim(value), default_delay_ms)

      _ ->
        default_delay_ms
    end
  end

  defp retry_delay_ms(_result, default_delay_ms), do: default_delay_ms

  defp parse_retry_after_ms("", default_delay_ms), do: default_delay_ms

  defp parse_retry_after_ms(trimmed, default_delay_ms) do
    if all_ascii_digits?(trimmed) do
      case String.trim_leading(trimmed, "0") do
        "" -> 0
        digits when byte_size(digits) > 10 -> @max_retry_after_cap_ms
        digits -> String.to_integer(digits) * 1_000
      end
    else
      default_delay_ms
    end
  end

  defp all_ascii_digits?(<<c, rest::binary>>) when c in ?0..?9, do: all_ascii_digits?(rest)
  defp all_ascii_digits?(<<>>), do: true
  defp all_ascii_digits?(_), do: false

  defp clamp_receive_timeout(options, remaining_ms) do
    effective_timeout =
      case Keyword.get(options, :receive_timeout, @idempotent_receive_timeout) do
        ms when is_integer(ms) and ms > 0 -> ms
        _ -> @idempotent_receive_timeout
      end

    Keyword.put(options, :receive_timeout, min(effective_timeout, max(remaining_ms, 1)))
  end

  defp retryable_response?(status, body)
       when status == 429 or status in 500..599,
       do: not non_retryable_503?(status, body)

  defp retryable_response?(_status, _body), do: false

  defp non_retryable_503?(503, body), do: error_code(body) == "provisioning_not_configured"
  defp non_retryable_503?(_status, _body), do: false

  defp optional_string(value) when is_binary(value) and value != "", do: value
  defp optional_string(_value), do: nil

  defp owner_body(%{subject: subject, email: email, name: name}) when is_binary(name),
    do: %{"subject" => subject, "email" => email, "name" => name}

  defp owner_body(%{subject: subject, email: email}),
    do: %{"subject" => subject, "email" => email}

  defp error_code(%{"error" => %{"code" => code}}) when is_binary(code), do: code
  defp error_code(_), do: nil

  defp transport_reason(%{__struct__: struct, reason: reason}), do: {struct, reason}
  defp transport_reason(%{__struct__: struct}), do: struct
  defp transport_reason(reason), do: reason
end
