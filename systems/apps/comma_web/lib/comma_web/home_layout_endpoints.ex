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

  alias Comma.HomeOnboarding
  alias Comma.HomeOnboarding.Geo
  alias CommaWeb.HomeWidgetRefresh
  alias SalixStore.{HomeEvents, HomeSpaces, HomeWidgets}

  @heartbeat_ms 15_000
  @auth_recheck_ms 60_000
  @create_widget_allowed_keys ~w(
    id space_id kind size sort_order col title icon phase ui_ref ui_payload
    loop_id schedule_id source_conversation_id source_message_id builtin_type state_json
  )
  @update_widget_allowed_keys ~w(
    space_id kind size sort_order col title icon phase ui_ref ui_payload
    loop_id schedule_id state_json base_view_rev expected_revision
  )

  def get_layout(conn, workspace, user \\ nil) do
    group_id = group_id!(workspace)

    case fetch_reconciled_layout(conn, workspace, group_id, user) do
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
    lazy_geo = fn -> Geo.from_conn(conn) end
    locale = Comma.Locale.resolve(user, conn)

    # Reconcile idempotently BEFORE subscribing so first-time seeding never emits
    # redundant self-triggered widget.created frames on top of the initial snapshot.
    # Workspaces with defaults_seeded_at set short-circuit in O(1) (0 locks, 0 Comma.Repo queries).
    with {:ok, pre_layout} <- HomeWidgets.get_layout(group_id),
         _ <-
           HomeOnboarding.reconcile_layout(workspace, pre_layout, lazy_geo,
             user: user,
             locale: locale
           ),
         :ok <- HomeEvents.subscribe(group_id),
         {:ok, layout} <- HomeWidgets.get_layout(group_id) do
      live_layout =
        HomeOnboarding.refresh_ephemeral_layout(layout, lazy_geo,
          locale: locale,
          user: user,
          group_id: group_id
        )

      conn = put_resp_header(conn, "cache-control", "no-cache")

      SalixWeb.EventStream.open(conn, CommaWeb.EventStreams, fn conn ->
        snapshot = rewrite_layout_workspace_id(live_layout, workspace_id)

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

            event_loop(conn, user, session, workspace_id, group_id, lazy_geo, locale)

          {:error, _} ->
            conn
        end
      end)
    else
      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def create_space(conn, workspace, params, user \\ nil)

  def create_space(conn, workspace, %{"onboarding" => _} = params, user) do
    locale = Comma.Locale.resolve(user, conn)

    case HomeOnboarding.create_space(workspace, params, locale: locale) do
      {:ok, {status, body}} ->
        layout =
          body["layout"]
          |> HomeOnboarding.refresh_ephemeral_layout(fn -> Geo.from_conn(conn) end,
            locale: locale,
            user: user,
            group_id: group_id!(workspace)
          )
          |> rewrite_layout_workspace_id(workspace["id"])

        space = rewrite_workspace_id(body["space"], workspace["id"])

        send_json(conn, if(status == :created, do: 201, else: 200), %{
          body
          | "space" => space,
            "layout" => layout
        })

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def create_space(conn, workspace, params, _user) do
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

  def create_widget(conn, workspace, params, user \\ nil) do
    group_id = group_id!(workspace)
    params = sanitize_http_widget_params(params || %{})

    with :ok <- reject_http_ownership_fields(params),
         attrs =
           params
           |> Map.take(@create_widget_allowed_keys)
           |> Map.put("placement_owner", "user"),
         {:ok, widget} <- HomeWidgets.create(group_id, attrs) do
      projected =
        HomeOnboarding.project_widget(widget, fn -> Geo.from_conn(conn) end,
          locale: Comma.Locale.resolve(user, conn),
          user: user,
          group_id: group_id
        )

      send_json(conn, 201, %{"widget" => rewrite_workspace_id(projected, workspace["id"])})
    else
      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def update_widget(conn, workspace, widget_id, params, user \\ nil) do
    locale = Comma.Locale.resolve(user, conn)
    group_id = group_id!(workspace)

    project = fn widget ->
      widget
      |> HomeOnboarding.project_widget(fn -> Geo.from_conn(conn) end,
        locale: locale,
        user: user,
        group_id: group_id
      )
      |> rewrite_workspace_id(workspace["id"])
    end

    params = sanitize_http_widget_params(params || %{})

    with :ok <- reject_http_ownership_fields(params),
         patch =
           params
           |> Map.take(@update_widget_allowed_keys)
           |> maybe_mark_http_content_patch(),
         {:ok, widget} <- HomeWidgets.update(group_id, widget_id, patch) do
      send_json(conn, 200, %{"widget" => project.(widget)})
    else
      {:error, {:conflict, latest}} ->
        send_json(conn, 409, %{
          "error" => "conflict",
          "latest" => project.(latest)
        })

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  # Ownership is authoritative on Loop/Schedule rows, never in state_json.
  # Drop any legacy `state_json._owns_source` echoed back by clients on Undo/PATCH,
  # strip server-managed `state_json._content_origin` so HTTP clients cannot spoof
  # silent-refresh provenance, and strip synthetic client-only `hwg_*` fallback ids
  # accidentally echoed as `ui_ref`.
  defp sanitize_http_widget_params(params) when is_map(params) do
    params =
      case Map.get(params, "state_json") do
        %{} = state_json ->
          cleaned =
            state_json
            |> Map.delete("_owns_source")
            |> Map.delete("_content_origin")

          Map.put(params, "state_json", cleaned)

        _ ->
          params
      end

    case Map.get(params, "ui_ref") do
      "hwg_" <> _ -> Map.delete(params, "ui_ref")
      _ -> params
    end
  end

  defp reject_http_ownership_fields(params) when is_map(params) do
    if Map.has_key?(params, "owns_source") do
      {:error, {:invalid_field, "owns_source", "owns_source cannot be set via HTTP"}}
    else
      :ok
    end
  end

  defp maybe_mark_http_content_patch(patch) when is_map(patch) do
    if Map.has_key?(patch, "ui_ref") or Map.has_key?(patch, "ui_payload") do
      Map.put(patch, "content_origin", "user_edit")
    else
      patch
    end
  end

  def upsert_widget_records(conn, user, workspace, widget_id, params) do
    group_id = group_id!(workspace)
    entries = Map.get(params || %{}, "records")
    by = (is_map(user) && user["id"]) || "user"

    case HomeWidgets.upsert_records(group_id, widget_id, entries, by) do
      {:ok, %{widget: widget, records: records}} ->
        widget =
          HomeOnboarding.project_widget(widget, fn -> Geo.from_conn(conn) end,
            locale: Comma.Locale.resolve(user, conn),
            user: user,
            group_id: group_id
          )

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

    case HomeWidgets.delete_with_meta(group_id, widget_id) do
      {:ok, payload} ->
        send_json(conn, 200, payload)

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def refresh_widget(conn, user, workspace, widget_id) do
    lazy_geo = fn -> Geo.from_conn(conn) end
    locale = Comma.Locale.resolve(user, conn)
    group_id = group_id!(workspace)

    case HomeWidgetRefresh.refresh(workspace, widget_id,
           user: user,
           lazy_geo: lazy_geo,
           locale: locale
         ) do
      {:ok, :refreshed, %{"widget" => widget} = body} ->
        projected =
          if body["mode"] == "onboarding",
            do: widget,
            else:
              HomeOnboarding.project_widget(widget, lazy_geo,
                locale: locale,
                user: user,
                group_id: group_id
              )

        send_json(
          conn,
          200,
          Map.put(body, "widget", rewrite_workspace_id(projected, workspace["id"]))
        )

      {:ok, :refreshed, body} ->
        send_json(conn, 200, body)

      {:ok, :queued, body} ->
        send_json(conn, 202, body)

      {:ok, :in_progress, body} ->
        send_json(conn, 202, body)

      {:error, :widget_still_creating} ->
        send_json(conn, 409, %{"error" => "widget_still_creating"})

      {:error, :conflict} ->
        send_json(conn, 409, %{"error" => "conflict"})

      {:error, :router_agent_unavailable} ->
        send_json(conn, 503, %{"error" => "router_agent_unavailable"})

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  def reorder_widgets(conn, workspace, params, user \\ nil) do
    group_id = group_id!(workspace)
    items = Map.get(params || %{}, "items")

    case HomeWidgets.reorder(group_id, items) do
      {:ok, widgets} ->
        layout =
          HomeOnboarding.refresh_ephemeral_layout(
            %{"widgets" => widgets},
            fn -> Geo.from_conn(conn) end,
            locale: Comma.Locale.resolve(user, conn),
            user: user,
            group_id: group_id
          )

        send_json(conn, 200, %{
          "widgets" => Enum.map(layout["widgets"], &rewrite_workspace_id(&1, workspace["id"]))
        })

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  @doc false
  def monoid_event_project_opts(event, base_opts) when is_map(event) and is_list(base_opts) do
    cond do
      is_list(event["monoid_stations"]) ->
        Keyword.put(base_opts, :stations, event["monoid_stations"])

      event["monoid_stations_unavailable"] == true ->
        Keyword.merge(base_opts, stations: [], device_owner_emails: %{})

      true ->
        base_opts
    end
  end

  defp account_locale(user) do
    Comma.Accounts.locale(user["id"], nil)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp event_loop(conn, user, session, workspace_id, group_id, lazy_geo, initial_locale) do
    receive do
      {SalixWeb.EventStream, :draining} ->
        conn

      {:EXIT, _pid, _reason} = exit_message ->
        SalixWeb.EventStream.forward_shutdown(conn, exit_message)

      {:home_layout_changed, event} when is_map(event) ->
        locale = account_locale(user) || initial_locale

        project_opts =
          monoid_event_project_opts(event, locale: locale, user: user, group_id: group_id)

        payload =
          event
          |> Map.delete("monoid_stations")
          |> Map.delete("monoid_stations_unavailable")
          |> HomeOnboarding.refresh_ephemeral_layout(lazy_geo, project_opts)
          |> project_event_widget(lazy_geo, project_opts)
          |> rewrite_event_workspace_id(workspace_id)

        case chunk(conn, sse_event("layout_changed", payload)) do
          {:ok, conn} ->
            event_loop(conn, user, session, workspace_id, group_id, lazy_geo, initial_locale)

          {:error, _} ->
            conn
        end

      :home_layout_heartbeat ->
        case chunk(conn, ": heartbeat\n\n") do
          {:ok, conn} ->
            SystemsClock.send_after(
              SystemsRuntime.Proc.self(),
              :home_layout_heartbeat,
              @heartbeat_ms
            )

            event_loop(conn, user, session, workspace_id, group_id, lazy_geo, initial_locale)

          {:error, _} ->
            conn
        end

      :home_layout_auth_recheck ->
        with {:ok, _workspace} <-
               Comma.Workspaces.authorize_capability(user, session, workspace_id, :workspace) do
          SystemsClock.send_after(
            SystemsRuntime.Proc.self(),
            :home_layout_auth_recheck,
            @auth_recheck_ms
          )

          event_loop(conn, user, session, workspace_id, group_id, lazy_geo, initial_locale)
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
    |> Map.update("revision", 0, fn
      r when is_integer(r) and r >= 0 -> r
      _ -> 0
    end)
    |> Map.update("spaces", [], fn list ->
      Enum.map(list, &rewrite_workspace_id(&1, workspace_id))
    end)
    |> Map.update("widgets", [], fn list ->
      Enum.map(list, &rewrite_workspace_id(&1, workspace_id))
    end)
  end

  defp project_event_widget(%{"widget" => widget} = event, geo, project_opts) do
    projected = HomeOnboarding.project_widget(widget, geo, project_opts)
    Map.merge(event, %{"widget" => projected, "ui_ref" => projected["ui_ref"]})
  end

  defp project_event_widget(event, _, _), do: event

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

  defp fetch_reconciled_layout(conn, workspace, group_id, user) do
    with {:ok, layout} <- HomeWidgets.get_layout(group_id) do
      lazy_geo = fn -> Geo.from_conn(conn) end
      locale = Comma.Locale.resolve(user, conn)

      project_opts = [locale: locale, user: user, group_id: group_id]

      case HomeOnboarding.reconcile_layout(workspace, layout, lazy_geo,
             user: user,
             locale: locale
           ) do
        {:seeded, _} ->
          with {:ok, seeded_layout} <- HomeWidgets.get_layout(group_id) do
            {:ok, HomeOnboarding.refresh_ephemeral_layout(seeded_layout, lazy_geo, project_opts)}
          end

        :noop ->
          {:ok, HomeOnboarding.refresh_ephemeral_layout(layout, lazy_geo, project_opts)}
      end
    end
  end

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

  defp send_error(conn, :widget_limit),
    do: send_json(conn, 422, %{"error" => "widget_limit"})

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
