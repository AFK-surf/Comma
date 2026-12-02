defmodule BridgeForTeamsWeb.Dashboard.BillingControlsController do
  use BridgeForTeamsWeb.Dashboard, :controller

  alias BillingCore.{OrgBillingControls, TeamWorkspacePools}
  alias BridgeForTeams.{Memberships, Observability, Orgs, Repo}

  def show(conn, %{"org" => slug}) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with {:ok, org} <- authorize(conn, slug),
         {:ok, controls} <- OrgBillingControls.status(org.id) do
      json(conn, controls)
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  def update(conn, %{"org" => slug}) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with {:ok, org} <- authorize(conn, slug),
         {:ok, :ok} <- update_and_audit(conn, org),
         {:ok, controls} <- OrgBillingControls.status(org.id) do
      json(conn, controls)
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  defp authorize(conn, slug) do
    with {:ok, org} <- Orgs.get_org_by_slug(slug) do
      case Memberships.org_role(org.id, conn.assigns.current_user.id) do
        {:ok, role} when role in ["owner", "admin"] -> {:ok, org}
        {:ok, _role} -> {:error, :forbidden}
        {:error, :not_found} -> {:error, :not_found}
      end
    end
  end

  defp update_and_audit(conn, org) do
    with {:ok, patch} <- OrgBillingControls.validate_patch(conn.body_params) do
      # Keep the same Bridge-to-Billing lock order as other pool writes.
      Repo.transaction(fn ->
        fields = patch |> Map.keys() |> Enum.sort()

        with :ok <- audit(conn.assigns.current_user, org.id, fields),
             {:ok, _fields} <- update_controls(org, patch) do
          :ok
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  defp update_controls(org, patch) do
    case OrgBillingControls.update(org.id, patch) do
      {:error, :not_found} ->
        case TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id) do
          {:ok, _pool} -> OrgBillingControls.update(org.id, patch)
          {:error, _reason} -> {:error, :pool_unavailable}
        end

      result ->
        result
    end
  end

  defp audit(user, org_id, fields) do
    case Observability.record_audit(%{
           org_id: org_id,
           actor_user_id: user.id,
           actor_label: user.email || user.name || user.id,
           action: "billing_controls.updated",
           resource_type: "billing_controls",
           resource_id: org_id,
           result: "ok",
           metadata: %{"fields" => fields}
         }) do
      {:ok, _audit} -> :ok
      {:error, _reason} -> {:error, :audit_unavailable}
    end
  end

  defp error(conn, :forbidden), do: conn |> put_status(:forbidden) |> json(%{error: "forbidden"})
  defp error(conn, :not_found), do: conn |> put_status(:not_found) |> json(%{error: "not_found"})

  defp error(conn, {:invalid_field, field}) do
    conn |> put_status(:bad_request) |> json(%{error: "invalid_field", field: field})
  end

  defp error(conn, :audit_unavailable) do
    conn |> put_status(:service_unavailable) |> json(%{error: "audit_unavailable"})
  end

  defp error(conn, :pool_unavailable) do
    conn |> put_status(:service_unavailable) |> json(%{error: "pool_unavailable"})
  end
end
