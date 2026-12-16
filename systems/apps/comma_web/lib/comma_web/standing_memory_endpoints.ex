defmodule CommaWeb.StandingMemoryEndpoints do
  @moduledoc """
  HTTP endpoints for sole-owner Private Standing Memory inspection, editing,
  pinning, forgetting, and workspace-level toggling (D2/D3).

  Organization admins, CXO readers, other members, multi-owner Swarms, and
  `privacy` Groups are strictly rejected with HTTP 403.
  """

  import Plug.Conn

  alias Comma.StandingMemory
  alias Salix.Control.Groups

  def get(conn, group_id) do
    with_user(conn, fn user, session ->
      with :ok <- reject_privacy_group(group_id),
           {:ok, view} <- StandingMemory.get_for_group(user, session, group_id) do
        json(conn, 200, view)
      else
        err -> error(conn, err)
      end
    end)
  end

  def apply_operations(conn, group_id) do
    with_user(conn, fn user, session ->
      ops = (conn.body_params || %{})["operations"]

      with :ok <- reject_privacy_group(group_id),
           {:ok, view} <- StandingMemory.apply_operations_for_group(user, session, group_id, ops) do
        json(conn, 200, view)
      else
        err -> error(conn, err)
      end
    end)
  end

  def update_settings(conn, group_id) do
    with_user(conn, fn user, session ->
      enabled = (conn.body_params || %{})["enabled"]

      with :ok <- reject_privacy_group(group_id),
           {:ok, view} <- StandingMemory.set_enabled_for_group(user, session, group_id, enabled) do
        json(conn, 200, view)
      else
        err -> error(conn, err)
      end
    end)
  end

  def clear_all(conn, group_id) do
    with_user(conn, fn user, session ->
      with :ok <- reject_privacy_group(group_id),
           {:ok, view} <-
             StandingMemory.apply_operations_for_group(user, session, group_id, [
               %{"op" => "clear_all"}
             ]) do
        json(conn, 200, view)
      else
        err -> error(conn, err)
      end
    end)
  end

  defp reject_privacy_group(group_id) do
    case Groups.get(group_id) do
      {:ok, %{"project_kind" => "privacy"}} -> {:error, :forbidden}
      _ -> :ok
    end
  end

  defp with_user(conn, fun) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        fun.(user, session)

      _ ->
        json(conn, 401, %{"error" => "unauthorized"})
    end
  end

  defp error(conn, {:error, :unauthenticated}),
    do: json(conn, 401, %{"error" => "unauthenticated"})

  defp error(conn, {:error, :forbidden}),
    do: json(conn, 403, %{"error" => "forbidden"})

  defp error(conn, {:error, :workspace_binding_revoked}),
    do: json(conn, 403, %{"error" => "forbidden"})

  defp error(conn, {:error, :not_found}),
    do: json(conn, 404, %{"error" => "not_found"})

  defp error(conn, {:error, {:bad_request, msg}}),
    do: json(conn, 400, %{"error" => "bad_request", "message" => msg})

  defp error(conn, {:error, {:invalid, msg}}),
    do: json(conn, 400, %{"error" => "invalid_request", "message" => msg})

  defp error(conn, {:error, {:g4_rejected, msg}}),
    do: json(conn, 422, %{"error" => "g4_rejected", "message" => msg})

  defp error(conn, {:error, {:conflict, missing, current}}),
    do:
      json(conn, 409, %{
        "error" => "conflict",
        "missing_ids" => missing,
        "revision" => current.revision,
        "statements" => current.statements
      })

  defp error(conn, {:error, {:overflow, bytes, limit, current}}),
    do:
      json(conn, 422, %{
        "error" => "overflow",
        "bytes" => bytes,
        "limit" => limit,
        "revision" => current.revision,
        "statements" => current.statements
      })

  defp error(conn, {:error, _reason}),
    do: json(conn, 503, %{"error" => "standing_memory_unavailable"})

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
