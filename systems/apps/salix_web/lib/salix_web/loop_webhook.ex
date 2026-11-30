defmodule SalixWeb.LoopWebhook do
  @moduledoc "Secret-URL ingress for one Agent-owned Loop."
  import Plug.Conn

  alias SalixAgent.Loops
  alias SalixAgent.Loops.WebhookCompactor
  alias SalixStore.Loops, as: Store
  alias Salix.App.RouterInbox.RateLimit

  # Authenticate and limit before the parser reads the request body. Redis
  # buckets contain Loop IDs, never secrets, and expire with their window.
  def admit(conn) do
    secret = List.last(conn.path_info)

    with :ok <- limit("global", 6_000),
         {:ok, record} <- Store.get_by_webhook_secret(secret),
         :ok <- limit("loop:" <> record["id"], 60) do
      conn |> put_resp_header("cache-control", "no-store")
    else
      {:error, :not_found} ->
        reply(conn, 404, %{error: "not_found"}) |> halt()

      {:error, {:rate_limited, seconds}} ->
        conn
        |> put_resp_header("retry-after", to_string(seconds))
        |> reply(429, %{error: "rate_limited"})
        |> halt()

      {:error, _} ->
        reply(conn, 503, %{error: "unavailable"}) |> halt()
    end
  end

  def receive_event(conn, secret) do
    cond do
      conn.assigns[:raw_body_too_large] == true ->
        reply(conn, 413, %{error: "payload_too_large"})

      not json_content_type?(conn) ->
        reply(conn, 415, %{error: "json_required"})

      not is_map(conn.body_params) or match?(%Plug.Conn.Unfetched{}, conn.body_params) or
        not is_binary(conn.assigns[:raw_body]) or
          not String.starts_with?(String.trim_leading(conn.assigns[:raw_body]), "{") ->
        reply(conn, 400, %{error: "json_object_required"})

      true ->
        case resolve_event_id(conn) do
          {:error, :invalid_event_id} ->
            reply(conn, 422, %{error: "invalid_event_id"})

          {:ok, event_id, source_header} ->
            headers =
              conn.req_headers
              |> WebhookCompactor.sanitize_headers()
              |> maybe_sync_delivery_header(source_header, event_id)

            event =
              %{"event_id" => event_id, "topic" => "webhook", "payload" => conn.body_params}
              |> maybe_put_headers(headers)

            deliver(conn, secret, event)
        end
    end
  end

  defp resolve_event_id(conn) do
    cond do
      (vals = get_req_header(conn, "idempotency-key")) != [] ->
        validate_idempotency_key(vals)

      (vals = get_req_header(conn, "x-github-delivery")) != [] ->
        validate_delivery_token(vals, "x-github-delivery")

      (vals = get_req_header(conn, "x-delivery-id")) != [] ->
        validate_delivery_token(vals, "x-delivery-id")

      true ->
        {:ok, Base.url_encode64(SystemsRuntime.Proc.random_bytes(24), padding: false), nil}
    end
  end

  defp validate_idempotency_key([value]) when is_binary(value) do
    if String.valid?(value) do
      trimmed = String.trim(value)

      if trimmed != "" and byte_size(trimmed) <= 128,
        do: {:ok, trimmed, "idempotency-key"},
        else: {:error, :invalid_event_id}
    else
      {:error, :invalid_event_id}
    end
  end

  defp validate_idempotency_key(_), do: {:error, :invalid_event_id}

  defp validate_delivery_token([value], source) when is_binary(value) do
    if String.valid?(value) do
      trimmed = trim_http_ows(value)

      if trimmed != "" and byte_size(trimmed) <= 128 and
           not has_invalid_delivery_chars?(trimmed) do
        {:ok, trimmed, source}
      else
        {:error, :invalid_event_id}
      end
    else
      {:error, :invalid_event_id}
    end
  end

  defp validate_delivery_token(_, _source), do: {:error, :invalid_event_id}

  defp trim_http_ows(str) do
    str
    |> String.trim_leading(" ")
    |> trim_leading_ows()
    |> trim_trailing_ows()
  end

  defp trim_leading_ows(<<c, rest::binary>>) when c in [?\s, ?\t], do: trim_leading_ows(rest)
  defp trim_leading_ows(str), do: str

  defp trim_trailing_ows(str) do
    case str do
      "" ->
        ""

      _ ->
        len = byte_size(str)

        if :binary.at(str, len - 1) in [?\s, ?\t],
          do: trim_trailing_ows(binary_part(str, 0, len - 1)),
          else: str
    end
  end

  defp has_invalid_delivery_chars?(str), do: Regex.match?(~r/[\s,\x00-\x1f\x7f]/u, str)

  defp maybe_sync_delivery_header(headers, source, event_id)
       when source in ["x-github-delivery", "x-delivery-id"],
       do: Map.put(headers, source, event_id)

  defp maybe_sync_delivery_header(headers, _source, _event_id), do: headers

  defp maybe_put_headers(event, headers) when map_size(headers) > 0,
    do: Map.put(event, "headers", headers)

  defp maybe_put_headers(event, _headers), do: event

  defp json_content_type?(conn) do
    case get_req_header(conn, "content-type") do
      [value] ->
        value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase() ==
          "application/json"

      _ ->
        false
    end
  end

  defp deliver(conn, secret, event) do
    case Loops.deliver_webhook_event(secret, event) do
      {:ok, result} ->
        reply(conn, 202, %{
          status: "accepted",
          event_id: event["event_id"],
          duplicate: result["duplicate"] == true
        })

      {:error, :not_found} ->
        reply(conn, 404, %{error: "not_found"})

      {:error, {:not_active, status}} ->
        reply(conn, 409, %{error: "loop_not_active", status: status})

      {:error, {:invalid_event, field}} ->
        reply(conn, 422, %{error: "invalid_request", field: field})

      {:error, :mailbox_full} ->
        conn |> put_resp_header("retry-after", "5") |> reply(429, %{error: "mailbox_full"})

      {:error, _} ->
        reply(conn, 503, %{error: "unavailable"})
    end
  end

  defp limit(bucket, count) do
    case RateLimit.admit("loop-webhook:" <> bucket, 60_000, count) do
      {:allow, _} -> :ok
      {:deny, ms} -> {:error, {:rate_limited, max(1, div(ms + 999, 1000))}}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp reply(conn, status, body) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
