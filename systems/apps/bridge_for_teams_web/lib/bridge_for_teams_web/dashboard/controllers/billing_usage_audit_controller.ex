defmodule BridgeForTeamsWeb.Dashboard.BillingUsageAuditController do
  use BridgeForTeamsWeb.Dashboard, :controller

  require Logger

  alias BridgeForTeams.{BillingAudit, Memberships, Observability, Orgs}

  @batch_size 500
  @row_limit 100_000
  @columns [
    :id,
    :inserted_at,
    :source,
    :source_key,
    :member_user_id,
    :member_name,
    :member_email,
    :project_id,
    :swarm_name,
    :resource_kind,
    :provider,
    :model,
    :calculated_credits,
    :charged_credits,
    :grace_credits,
    :credits_per_usd,
    :usd_amount,
    :status
  ]

  def index(conn, %{"org" => slug} = params) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with {:ok, org, role} <- authorize(conn, slug),
         {:ok, query} <- BillingAudit.prepare(org, params, role) do
      json(conn, BillingAudit.list(query))
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  def export(conn, %{"org" => slug} = params) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with {:ok, org, role} <- authorize(conn, slug),
         {:ok, format} <- export_format(params["format"]),
         {:ok, query} <- BillingAudit.prepare(org, Map.drop(params, ["cursor", "limit"]), role),
         :ok <- record_export(conn, org, format, params) do
      content_type = if format == "csv", do: "text/csv", else: "application/json"

      conn
      |> put_resp_content_type(content_type)
      |> put_resp_header(
        "content-disposition",
        ~s(attachment; filename="billing-usage.#{format}")
      )
      |> put_resp_header("x-billing-usage-export-row-limit", Integer.to_string(@row_limit))
      |> send_chunked(200)
      |> stream_export(format, query)
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  defp authorize(conn, slug) do
    with {:ok, org} <- Orgs.get_org_by_slug(slug) do
      case Memberships.org_role(org.id, conn.assigns.current_user.id) do
        {:ok, role} when role in ["owner", "admin"] -> {:ok, org, role}
        _ -> {:error, :forbidden}
      end
    end
  end

  defp export_format(nil), do: {:ok, "csv"}
  defp export_format(format) when format in ["csv", "json"], do: {:ok, format}
  defp export_format(_), do: {:error, {:invalid_filter, "format"}}

  defp error(conn, :forbidden), do: conn |> put_status(:forbidden) |> json(%{error: "forbidden"})
  defp error(conn, :not_found), do: conn |> put_status(:not_found) |> json(%{error: "not_found"})

  defp error(conn, {:invalid_filter, field}) do
    conn |> put_status(:bad_request) |> json(%{error: "invalid_filter", field: field})
  end

  defp error(conn, :audit_unavailable) do
    conn |> put_status(:service_unavailable) |> json(%{error: "audit_unavailable"})
  end

  defp record_export(conn, org, format, params) do
    user = conn.assigns.current_user

    case Observability.record_audit(%{
           org_id: org.id,
           actor_user_id: user.id,
           actor_label: user.email || user.name || user.id,
           action: "billing_usage_audit.exported",
           resource_type: "billing_usage_audit",
           resource_id: org.id,
           result: "ok",
           request_id: Logger.metadata()[:request_id] || SystemsRuntime.Proc.uuid(),
           metadata: %{
             "format" => format,
             "limit" => @row_limit,
             "filter_keys" =>
               params
               |> Map.take(
                 ~w(from to member_user_id project_id provider model resource_kind source)
               )
               |> Map.keys()
               |> Enum.sort()
           }
         }) do
      {:ok, _audit} -> :ok
      {:error, _reason} -> {:error, :audit_unavailable}
    end
  end

  defp stream_export(conn, format, query) do
    header = if format == "csv", do: csv_row(@columns), else: "["

    case chunk(conn, header) do
      {:ok, conn} -> stream_pages(conn, format, query, nil, @row_limit)
      {:error, _reason} -> conn
    end
  end

  defp stream_pages(conn, format, query, cursor, remaining) do
    {rows, next} = BillingAudit.page(query, cursor, min(remaining, @batch_size))
    payload = encode_batch(format, rows, cursor)

    case chunk(conn, payload) do
      {:ok, conn} when not is_nil(next) and length(rows) < remaining ->
        stream_pages(conn, format, query, next, remaining - length(rows))

      {:ok, conn} ->
        close_export(conn, format)

      {:error, _reason} ->
        conn
    end
  end

  defp close_export(conn, "csv"), do: conn

  defp close_export(conn, "json") do
    case chunk(conn, "]") do
      {:ok, conn} -> conn
      {:error, _reason} -> conn
    end
  end

  defp encode_batch("csv", rows, _cursor) do
    Enum.map(rows, fn row -> csv_row(Enum.map(@columns, &Map.fetch!(row, &1))) end)
  end

  defp encode_batch("json", [], _cursor), do: []

  defp encode_batch("json", rows, cursor) do
    [if(cursor, do: ",", else: ""), Enum.map_intersperse(rows, ",", &Jason.encode_to_iodata!/1)]
  end

  defp csv_row(values), do: [Enum.map_intersperse(values, ",", &csv_cell/1), "\r\n"]

  defp csv_cell(nil), do: ""

  defp csv_cell(value) do
    value = to_string(value)
    prefix = if Regex.match?(~r/\A\s*[=+\-@\t\r]/u, value), do: "'", else: ""
    ["\"", prefix, String.replace(value, "\"", "\"\""), "\""]
  end
end
