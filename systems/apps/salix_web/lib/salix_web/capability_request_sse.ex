defmodule SalixWeb.CapabilityRequestSSE do
  require SystemsClock

  @moduledoc """
  Live durable capability request stream for agent groups.

  The stream is snapshot-then-live: it first emits current pending durable
  requests, then publishes durable request updates for the group.
  """

  import Plug.Conn

  alias Salix.Control.Groups
  alias SalixAgent.CapabilityRequests

  @heartbeat_ms 15_000

  @spec serve(Plug.Conn.t(), String.t(), String.t()) :: Plug.Conn.t()
  def serve(conn, group_id, tenant_id) do
    with {:ok, _group} <- Groups.get(group_id, tenant_id) do
      if SystemsRuntime.Proc.whereis(SalixWeb.PubSub) do
        Phoenix.PubSub.subscribe(
          SalixWeb.PubSub,
          CapabilityRequests.topic(group_id)
        )
      end

      case CapabilityRequests.list_group(group_id, tenant_id, status: "pending") do
        {:ok, requests} ->
          conn = put_resp_header(conn, "cache-control", "no-cache")

          SalixWeb.EventStream.open(conn, SalixWeb.EventStreams, fn conn ->
            case emit_all(conn, Enum.map(requests, &{"request_upsert", &1})) do
              {:ok, conn} -> loop(conn, group_id, tenant_id)
              {:error, _reason} -> conn
            end
          end)

        {:error, reason} ->
          conn
          |> put_resp_header("content-type", "application/json")
          |> send_resp(500, Jason.encode!(%{error: inspect(reason)}))
      end
    else
      {:error, :not_found} ->
        conn
        |> put_resp_header("content-type", "application/json")
        |> send_resp(404, Jason.encode!(%{error: "agent group not found"}))

      {:error, reason} ->
        conn
        |> put_resp_header("content-type", "application/json")
        |> send_resp(500, Jason.encode!(%{error: inspect(reason)}))
    end
  end

  defp loop(conn, group_id, tenant_id) do
    SystemsClock.vreceive do
      {SalixWeb.EventStream, :draining} ->
        conn

      {:EXIT, _parent, :shutdown} = exit_message ->
        SalixWeb.EventStream.forward_shutdown(conn, exit_message)

      {:capability_request_event, ^group_id, request_id} ->
        case CapabilityRequests.get(group_id, request_id, tenant_id) do
          {:ok, request} ->
            case emit(conn, "request_upsert", request) do
              {:ok, conn} -> loop(conn, group_id, tenant_id)
              {:error, _reason} -> conn
            end

          {:error, _reason} ->
            loop(conn, group_id, tenant_id)
        end
    after
      @heartbeat_ms ->
        case chunk(conn, ": heartbeat\n\n") do
          {:ok, conn} -> loop(conn, group_id, tenant_id)
          {:error, _reason} -> conn
        end
    end
  end

  defp emit_all(conn, []), do: {:ok, conn}

  defp emit_all(conn, [{event, data} | rest]) do
    case emit(conn, event, data) do
      {:ok, conn} -> emit_all(conn, rest)
      {:error, _reason} = err -> err
    end
  end

  defp emit(conn, event, data) do
    chunk(conn, "event: #{event}\ndata: #{Jason.encode!(data)}\n\n")
  end
end
