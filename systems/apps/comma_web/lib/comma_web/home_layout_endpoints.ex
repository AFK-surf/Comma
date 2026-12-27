defmodule CommaWeb.HomeLayoutEndpoints do
  @moduledoc """
  REST and SSE endpoints for Comma Home Spaces, Home Widgets, and persistent
  Widget Records (`/v1/comma/workspaces/:workspace_id/home/*`).

  Translates Comma `workspace["id"]` <-> canonical Salix Group ID
  (`workspace["default_group_id"]`) at the HTTP boundary so `SalixStore`,
  `SalixAgent`, and `CommaWeb` share one single-authority scope with zero
  cross-database joins.
  """

  import Plug.Conn

  alias SalixStore.{HomeEvents, HomeSpaces, HomeWidgets}

  @heartbeat_ms 15_000
  @auth_recheck_ms 60_000

  def get_layout(conn, workspace) do
    group_id = group_id!(workspace)

    case HomeWidgets.get_layout(group_id) do
      {:ok, layout} ->
        send_json(conn, 200, rewrite_layout_workspace_id(layout, workspace["id"]))

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  @doc "Streams `event: snapshot` followed by incremental `event: layout_changed` frames."
  def events(conn, user, session, workspace) do
    group_id = group_id!(workspace)
    workspace_id = workspace["id"]

    # Subscribe before reading the snapshot so mutations racing with open
    # either appear in the snapshot or arrive as an event, never neither.
    with :ok <- HomeEvents.subscribe(group_id),
         {:ok, layout} <- HomeWidgets.get_layout(group_id) do
      conn = put_resp_header(conn, "cache-control", "no-cache")

      SalixWeb.EventStream.open(conn, CommaWeb.EventStreams, fn conn ->
        snapshot = rewrite_layout_workspace_id(layout, workspace_id)

        case chunk(conn, sse_event("snapshot", snapshot)) do
          {:ok, conn} ->
            SystemsClock.send_after(
              SystemsRuntime.Proc.self(),
              :home_layout_heartbeat,
              @heartbeat_ms
            )

            SystemsClock.send_after(
              SystemsRuntime.Proc.self(),
              :home_layout_auth_recheck,
              @auth_recheck_ms
            )

            event_loop(conn, user, session, workspace_id)

          {:error, _} ->
            conn
        end
      end)
    else
      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def create_space(conn, workspace, params) do
    group_id = group_id!(workspace)

    case HomeSpaces.create(group_id, params || %{}) do
      {:ok, space} ->
        send_json(conn, 201, %{"space" => rewrite_workspace_id(space, workspace["id"])})

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def update_space(conn, workspace, space_id, params) do
    group_id = group_id!(workspace)

    case HomeSpaces.update(group_id, space_id, params || %{}) do
      {:ok, space} ->
        send_json(conn, 200, %{"space" => rewrite_workspace_id(space, workspace["id"])})

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def delete_space(conn, workspace, space_id) do
    group_id = group_id!(workspace)

    case HomeSpaces.delete(group_id, space_id) do
      {:ok, result} ->
        send_json(conn, 200, result)

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def reorder_spaces(conn, workspace, params) do
    group_id = group_id!(workspace)
    space_ids = Map.get(params || %{}, "space_ids")

    case HomeSpaces.reorder(group_id, space_ids) do
      {:ok, spaces} ->
        send_json(conn, 200, %{
          "spaces" => Enum.map(spaces, &rewrite_workspace_id(&1, workspace["id"]))
        })

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def create_widget(conn, workspace, params) do
    group_id = group_id!(workspace)
    attrs = Map.put_new(params || %{}, "placement_owner", "user")

    case HomeWidgets.create(group_id, attrs) do
      {:ok, widget} ->
        send_json(conn, 201, %{"widget" => rewrite_workspace_id(widget, workspace["id"])})

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def update_widget(conn, workspace, widget_id, params) do
    group_id = group_id!(workspace)

    case HomeWidgets.update(group_id, widget_id, params || %{}) do
      {:ok, widget} ->
        send_json(conn, 200, %{"widget" => rewrite_workspace_id(widget, workspace["id"])})

      {:error, {:conflict, latest}} ->
        send_json(conn, 409, %{
          "error" => "conflict",
          "latest" => rewrite_workspace_id(latest, workspace["id"])
        })

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def upsert_widget_records(conn, user, workspace, widget_id, params) do
    group_id = group_id!(workspace)
    entries = Map.get(params || %{}, "records")
    by = (is_map(user) && user["id"]) || "user"

    case HomeWidgets.upsert_records(group_id, widget_id, entries, by) do
      {:ok, %{widget: widget, records: records}} ->
        send_json(conn, 200, %{
          "widget" => rewrite_workspace_id(widget, workspace["id"]),
          "records" => records
        })

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def delete_widget(conn, workspace, widget_id) do
    group_id = group_id!(workspace)

    case HomeWidgets.delete(group_id, widget_id) do
      :ok ->
        send_json(conn, 200, %{"deleted" => true, "widget_id" => widget_id})

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def reorder_widgets(conn, workspace, params) do
    group_id = group_id!(workspace)
    items = Map.get(params || %{}, "items")

    case HomeWidgets.reorder(group_id, items) do
      {:ok, widgets} ->
        send_json(conn, 200, %{
          "widgets" => Enum.map(widgets, &rewrite_workspace_id(&1, workspace["id"]))
        })

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  defp event_loop(conn, user, session, workspace_id) do
    receive do
      {SalixWeb.EventStream, :draining} ->
        conn

      {:EXIT, _pid, _reason} = exit_message ->
        SalixWeb.EventStream.forward_shutdown(conn, exit_message)

      {:home_layout_changed, event} when is_map(event) ->
        payload = rewrite_event_workspace_id(event, workspace_id)

        case chunk(conn, sse_event("layout_changed", payload)) do
          {:ok, conn} -> event_loop(conn, user, session, workspace_id)
          {:error, _} -> conn
        end

      :home_layout_heartbeat ->
        case chunk(conn, ": heartbeat\n\n") do
          {:ok, conn} ->
            SystemsClock.send_after(
              SystemsRuntime.Proc.self(),
              :home_layout_heartbeat,
              @heartbeat_ms
            )

            event_loop(conn, user, session, workspace_id)

          {:error, _} ->
            conn
        end

      :home_layout_auth_recheck ->
        with :ok <- Comma.HomeSpaces.Availability.check(user),
             {:ok, _workspace} <-
               Comma.Workspaces.authorize_capability(user, session, workspace_id, :workspace) do
          SystemsClock.send_after(
            SystemsRuntime.Proc.self(),
            :home_layout_auth_recheck,
            @auth_recheck_ms
          )

          event_loop(conn, user, session, workspace_id)
        else
          {:error, _reason} ->
            conn
        end
    end
  end

  defp sse_event(name, payload) do
    "event: #{name}\ndata: #{Jason.encode!(payload)}\n\n"
  end

  defp rewrite_layout_workspace_id(layout, workspace_id) do
    layout
    |> Map.put("workspace_id", workspace_id)
    |> Map.update("spaces", [], fn list ->
      Enum.map(list, &rewrite_workspace_id(&1, workspace_id))
    end)
    |> Map.update("widgets", [], fn list ->
      Enum.map(list, &rewrite_workspace_id(&1, workspace_id))
    end)
  end

  defp rewrite_event_workspace_id(event, workspace_id) do
    event
    |> Map.put("workspace_id", workspace_id)
    |> maybe_rewrite_nested("space", workspace_id)
    |> maybe_rewrite_nested("widget", workspace_id)
    |> maybe_rewrite_nested_list("spaces", workspace_id)
    |> maybe_rewrite_nested_list("widgets", workspace_id)
  end

  defp maybe_rewrite_nested(map, key, workspace_id) do
    case Map.get(map, key) do
      %{} = nested -> Map.put(map, key, rewrite_workspace_id(nested, workspace_id))
      _ -> map
    end
  end

  defp maybe_rewrite_nested_list(map, key, workspace_id) do
    case Map.get(map, key) do
      list when is_list(list) ->
        Map.put(map, key, Enum.map(list, &rewrite_workspace_id(&1, workspace_id)))

      _ ->
        map
    end
  end

  defp rewrite_workspace_id(map, workspace_id) when is_map(map),
    do: Map.put(map, "workspace_id", workspace_id)

  defp group_id!(workspace) do
    workspace["default_group_id"] || workspace["group_id"] || workspace["id"]
  end

  defp send_json(conn, status, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(payload))
  end

  defp send_error(conn, :not_found),
    do: send_json(conn, 404, %{"error" => "not_found"})

  defp send_error(conn, :space_not_found),
    do: send_json(conn, 404, %{"error" => "space_not_found"})

  defp send_error(conn, :conflict),
    do: send_json(conn, 409, %{"error" => "conflict"})

  defp send_error(conn, :cannot_delete_default_space),
    do: send_json(conn, 422, %{"error" => "cannot_delete_default_space"})

  defp send_error(conn, :space_limit_reached),
    do: send_json(conn, 422, %{"error" => "space_limit_reached"})

  defp send_error(conn, :widget_limit_reached),
    do: send_json(conn, 422, %{"error" => "widget_limit_reached"})

  defp send_error(conn, :per_turn_widget_limit_reached),
    do: send_json(conn, 429, %{"error" => "per_turn_widget_limit_reached"})

  defp send_error(conn, :record_limit_reached),
    do: send_json(conn, 422, %{"error" => "record_limit_reached"})

  defp send_error(conn, :empty_patch),
    do: send_json(conn, 400, %{"error" => "empty_patch"})

  defp send_error(conn, :invalid_space_ids),
    do: send_json(conn, 400, %{"error" => "invalid_space_ids"})

  defp send_error(conn, :invalid_arguments),
    do: send_json(conn, 400, %{"error" => "invalid_arguments"})

  defp send_error(conn, {:invalid_field, field, message}),
    do:
      send_json(conn, 400, %{"error" => "invalid_field", "field" => field, "message" => message})

  defp send_error(conn, :unavailable),
    do: send_json(conn, 503, %{"error" => "unavailable"})

  defp send_error(conn, _other),
    do: send_json(conn, 400, %{"error" => "bad_request"})
end
