defmodule SalixAgent.Tools.HomeWidgets do
  @moduledoc """
  Router and Worker tools for Comma Home Spaces and Home Widgets.

  Router chat has full management authority over all HomeSpaces and HomeWidgets
  in the workspace (list, create, update, reorder, delete non-default spaces;
  list, pin, update, move, resize, remove, and read persistent records of widgets).
  Deleting a non-default HomeSpace moves its widgets to the default HomeSpace.
  Workers have read access plus `home.widget.pin`.
  """

  alias SalixStore.{ActingPerson, HomeSpaces, HomeWidgets}

  def defs do
    wait = SalixAgent.Tools.AsyncPolicy.normal_tool_auto_wait_seconds()

    [
      {"home.space.list",
       "List all active HomeSpaces in this workspace (bootstrapping the default HomeSpace if none exists).",
       &__MODULE__.space_list/2, wait, roles: ["router", "worker"], safety: "read"},
      {"home.space.create",
       "Create a new HomeSpace with a name, optional icon, and optional Zan-aligned theme ({mode, points, intensity, grain}).",
       &__MODULE__.space_create/2, wait, roles: ["router"], safety: "write"},
      {"home.space.update", "Update a HomeSpace's name, icon, theme, or sort_order.",
       &__MODULE__.space_update/2, wait, roles: ["router"], safety: "write"},
      {"home.space.reorder",
       "Reorder active HomeSpaces by passing their ordered list of space_ids.",
       &__MODULE__.space_reorder/2, wait, roles: ["router"], safety: "write"},
      {"home.space.delete",
       "Delete (soft-archive) a non-default HomeSpace and move its widgets to the end of the default HomeSpace. The default HomeSpace cannot be deleted.",
       &__MODULE__.space_delete/2, wait, roles: ["router"], safety: "write"},
      {"home.widget.list",
       "List active HomeWidgets in this workspace (optionally filtered by space_id), including their id, space_id, size, sort_order, col, phase, view_rev, and state_json.",
       &__MODULE__.widget_list/2, wait, roles: ["router", "worker"], safety: "read"},
      {"home.widget.pin",
       "Pin/create a widget (from ui.create ui_ref, loop_id, schedule_id, or builtin_type) into a HomeSpace. Defaults to the default HomeSpace if space_id/space_name is omitted; if space_name does not exist, creates it first.",
       &__MODULE__.widget_pin/2, wait, roles: ["router", "worker"], safety: "write"},
      {"home.widget.update",
       "Update an existing HomeWidget's ui_ref, title, icon, phase, size, space_id (move across spaces), sort_order, col, or state_json. Supports base_view_rev for conflict-free content updates.",
       &__MODULE__.widget_update/2, wait, roles: ["router"], safety: "write"},
      {"home.widget.remove",
       "Remove a HomeWidget from Home (does not stop any bound Loop or Schedule).",
       &__MODULE__.widget_remove/2, wait, roles: ["router"], safety: "write"},
      {"home.widget.read_state",
       "Read the persistent user interaction records (Record {key, value, updated_at, by}) and state_json stored on a HomeWidget by widget_id.",
       &__MODULE__.widget_read_state/2, wait, roles: ["router", "worker"], safety: "read"}
    ]
  end

  def tool_names do
    Enum.map(defs(), &elem(&1, 0))
  end

  def schema("home.space.list") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{}
    }
  end

  def schema("home.space.create") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["name"],
      "properties" => %{
        "name" => %{"type" => "string", "description" => "Display name for the new HomeSpace."},
        "icon" => %{
          "type" => "string",
          "description" => "Optional Comma icon key (default \"home\")."
        },
        "theme" => theme_schema()
      }
    }
  end

  def schema("home.space.update") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["space_id"],
      "properties" => %{
        "space_id" => %{"type" => "string", "description" => "Target HomeSpace ID."},
        "name" => %{"type" => "string", "description" => "Updated HomeSpace name."},
        "icon" => %{"type" => "string", "description" => "Updated Comma icon key."},
        "theme" => theme_schema(),
        "sort_order" => %{"type" => "integer", "description" => "Optional updated sort order."},
        "expected_revision" => %{
          "type" => "integer",
          "description" => "Optional optimistic concurrency revision."
        }
      }
    }
  end

  def schema("home.space.reorder") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["space_ids"],
      "properties" => %{
        "space_ids" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "Ordered list of active HomeSpace IDs."
        }
      }
    }
  end

  def schema("home.space.delete") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["space_id"],
      "properties" => %{
        "space_id" => %{
          "type" => "string",
          "description" =>
            "Non-default HomeSpace ID to delete (its widgets move to the default HomeSpace)."
        }
      }
    }
  end

  def schema("home.widget.list") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "space_id" => %{"type" => "string", "description" => "Optional HomeSpace ID filter."}
      }
    }
  end

  def schema("home.widget.pin") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "space_id" => %{
          "type" => "string",
          "description" => "Target HomeSpace ID. Omit to use the default HomeSpace."
        },
        "space_name" => %{
          "type" => "string",
          "description" =>
            "Optional HomeSpace name when space_id is unknown; creates the HomeSpace if it does not exist."
        },
        "kind" => %{
          "type" => "string",
          "enum" => ["builtin", "loop_ui", "schedule_ui", "custom_ui"],
          "description" =>
            "Widget kind (inferred automatically from loop_id/schedule_id/ui_ref/builtin_type when omitted)."
        },
        "size" => %{
          "type" => "string",
          "enum" => ["regular", "large"],
          "description" =>
            "Initial card size: \"regular\" (1x1 square, 1 column) or \"large\" (full 2-column row, auto height 1-2 cells). Default \"regular\"."
        },
        "title" => %{
          "type" => "string",
          "description" => "Widget title (derived from ui.create view if omitted)."
        },
        "icon" => %{"type" => "string", "description" => "Optional Comma icon key."},
        "phase" => %{
          "type" => "string",
          "enum" => ["working", "pinned", "done"],
          "description" =>
            "Lifecycle phase: \"working\" for interactive tasks to finish, \"pinned\" for persistent cards."
        },
        "ui_ref" => %{
          "type" => "string",
          "description" => "Immutable ui_ref returned by ui.create."
        },
        "loop_id" => %{
          "type" => "string",
          "description" => "Optional Loop ID for automatic in-place refresh."
        },
        "schedule_id" => %{
          "type" => "string",
          "description" => "Optional Schedule ID for automatic in-place refresh."
        },
        "builtin_type" => %{
          "type" => "string",
          "description" => "Builtin widget identifier when kind is builtin."
        },
        "state_json" => %{
          "type" => "object",
          "description" => "Optional initial structured state JSON (<= 32 KiB)."
        }
      }
    }
  end

  def schema("home.widget.update") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["widget_id"],
      "properties" => %{
        "widget_id" => %{"type" => "string", "description" => "Target HomeWidget ID."},
        "title" => %{"type" => "string"},
        "icon" => %{"type" => "string"},
        "phase" => %{"type" => "string", "enum" => ["working", "pinned", "done"]},
        "size" => %{"type" => "string", "enum" => ["regular", "large"]},
        "space_id" => %{"type" => "string", "description" => "Move widget to another HomeSpace."},
        "sort_order" => %{"type" => "integer", "description" => "Updated row sort order."},
        "col" => %{
          "type" => "integer",
          "enum" => [0, 1],
          "description" => "Column index (0 or 1) for regular widgets."
        },
        "ui_ref" => %{
          "type" => "string",
          "description" =>
            "New immutable ui_ref from ui.create (preserves persistent user records)."
        },
        "state_json" => %{
          "type" => "object",
          "description" => "Optional state update (<= 32 KiB)."
        },
        "base_view_rev" => %{
          "type" => "integer",
          "description" => "Expected view_rev for conflict-free content updates."
        },
        "expected_revision" => %{
          "type" => "integer",
          "description" => "Optional expected revision."
        }
      }
    }
  end

  def schema("home.widget.remove") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["widget_id"],
      "properties" => %{
        "widget_id" => %{
          "type" => "string",
          "description" => "Target HomeWidget ID to remove from Home."
        }
      }
    }
  end

  def schema("home.widget.read_state") do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["widget_id"],
      "properties" => %{
        "widget_id" => %{
          "type" => "string",
          "description" => "Target HomeWidget ID whose saved user records to read."
        }
      }
    }
  end

  def space_list(_args, ctx) do
    with :ok <- ensure_allowed(ctx, "home.space.list"),
         {:ok, workspace_id} <- workspace_id(ctx),
         {:ok, spaces} <- HomeSpaces.list(workspace_id) do
      Jason.encode!(%{"spaces" => spaces})
    else
      {:error, reason} -> encode_error(reason)
    end
  end

  def space_create(args, ctx) do
    with :ok <- ensure_allowed(ctx, "home.space.create"),
         {:ok, workspace_id} <- workspace_id(ctx),
         {:ok, space} <- HomeSpaces.create(workspace_id, args || %{}) do
      Jason.encode!(%{"space" => space})
    else
      {:error, reason} -> encode_error(reason)
    end
  end

  def space_update(args, ctx) do
    space_id = Map.get(args || %{}, "space_id")

    with :ok <- ensure_allowed(ctx, "home.space.update"),
         {:ok, workspace_id} <- workspace_id(ctx),
         {:ok, space} <-
           HomeSpaces.update(workspace_id, space_id, Map.delete(args || %{}, "space_id")) do
      Jason.encode!(%{"space" => space})
    else
      {:error, reason} -> encode_error(reason)
    end
  end

  def space_reorder(args, ctx) do
    space_ids = Map.get(args || %{}, "space_ids")

    with :ok <- ensure_allowed(ctx, "home.space.reorder"),
         {:ok, workspace_id} <- workspace_id(ctx),
         {:ok, spaces} <- HomeSpaces.reorder(workspace_id, space_ids) do
      Jason.encode!(%{"spaces" => spaces})
    else
      {:error, reason} -> encode_error(reason)
    end
  end

  def space_delete(args, ctx) do
    space_id = Map.get(args || %{}, "space_id")

    with :ok <- ensure_allowed(ctx, "home.space.delete"),
         {:ok, workspace_id} <- workspace_id(ctx),
         {:ok, result} <- HomeSpaces.delete(workspace_id, space_id) do
      Jason.encode!(result)
    else
      {:error, reason} -> encode_error(reason)
    end
  end

  def widget_list(args, ctx) do
    space_id = Map.get(args || %{}, "space_id")
    opts = if is_binary(space_id) and space_id != "", do: [space_id: space_id], else: []

    with :ok <- ensure_allowed(ctx, "home.widget.list"),
         {:ok, workspace_id} <- workspace_id(ctx),
         {:ok, widgets} <- HomeWidgets.list(workspace_id, opts) do
      Jason.encode!(%{"widgets" => Enum.map(widgets, &Map.delete(&1, "ui_payload"))})
    else
      {:error, reason} -> encode_error(reason)
    end
  end

  def widget_pin(args, ctx) do
    args = args || %{}
    origin = ActingPerson.origin(ctx) || %{}
    source_message_id = ActingPerson.source_message_id(ctx)
    source_conversation_id = origin["conversation_id"]

    with :ok <- ensure_allowed(ctx, "home.widget.pin"),
         {:ok, workspace_id} <- workspace_id(ctx),
         {:ok, space_id, created_space} <- resolve_or_create_space(workspace_id, args),
         kind <- infer_kind(args),
         attrs <-
           args
           |> Map.take(
             ~w(size title icon phase ui_ref loop_id schedule_id builtin_type state_json)
           )
           |> Map.merge(%{
             "space_id" => space_id,
             "kind" => kind,
             "placement_owner" => "agent",
             "source_conversation_id" => source_conversation_id,
             "source_message_id" => source_message_id
           }),
         {:ok, widget} <- HomeWidgets.create(workspace_id, attrs) do
      result =
        %{"widget" => Map.delete(widget, "ui_payload")}
        |> then(fn map ->
          if created_space, do: Map.put(map, "created_space", created_space), else: map
        end)

      Jason.encode!(result)
    else
      {:error, reason} -> encode_error(reason)
    end
  end

  def widget_update(args, ctx) do
    args = args || %{}
    widget_id = Map.get(args, "widget_id")

    with :ok <- ensure_allowed(ctx, "home.widget.update"),
         {:ok, workspace_id} <- workspace_id(ctx),
         patch <-
           args
           |> Map.take(
             ~w(title icon phase size space_id sort_order col ui_ref state_json base_view_rev expected_revision)
           )
           |> Map.put("require_known_ui_ref", true),
         {:ok, updated} <- HomeWidgets.update(workspace_id, widget_id, patch) do
      Jason.encode!(%{"widget" => Map.delete(updated, "ui_payload")})
    else
      {:error, {:conflict, latest}} ->
        Jason.encode!(%{
          "error" => "conflict",
          "reason" => "Widget was updated concurrently; re-read latest and retry.",
          "latest" => Map.delete(latest, "ui_payload")
        })

      {:error, reason} ->
        encode_error(reason)
    end
  end

  def widget_remove(args, ctx) do
    widget_id = Map.get(args || %{}, "widget_id")

    with :ok <- ensure_allowed(ctx, "home.widget.remove"),
         {:ok, workspace_id} <- workspace_id(ctx),
         :ok <- HomeWidgets.delete(workspace_id, widget_id) do
      Jason.encode!(%{"removed" => true, "widget_id" => widget_id})
    else
      {:error, reason} -> encode_error(reason)
    end
  end

  def widget_read_state(args, ctx) do
    widget_id = Map.get(args || %{}, "widget_id")

    with :ok <- ensure_allowed(ctx, "home.widget.read_state"),
         {:ok, workspace_id} <- workspace_id(ctx),
         {:ok, widget} <- HomeWidgets.get(workspace_id, widget_id) do
      Jason.encode!(%{
        "widget_id" => widget["id"],
        "space_id" => widget["space_id"],
        "title" => widget["title"],
        "kind" => widget["kind"],
        "phase" => widget["phase"],
        "view_rev" => widget["view_rev"],
        "revision" => widget["revision"],
        "state_json" => widget["state_json"],
        "records" => widget["records"] || [],
        "updated_at" => widget["updated_at"]
      })
    else
      {:error, reason} -> encode_error(reason)
    end
  end

  defp ensure_allowed(ctx, tool_name) do
    if SalixAgent.GuestPolicy.allowed_tool?(ctx, tool_name) and
         SalixAgent.HomeSpacesPolicy.allowed_tool?(ctx, tool_name) do
      :ok
    else
      {:error, :forbidden}
    end
  end

  defp workspace_id(ctx) when is_map(ctx) do
    case Map.get(ctx, :group_id) || Map.get(ctx, "group_id") do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, :missing_workspace_scope}
    end
  end

  defp workspace_id(_), do: {:error, :missing_workspace_scope}

  defp resolve_or_create_space(workspace_id, args) do
    cond do
      is_binary(args["space_id"]) and String.trim(args["space_id"]) != "" ->
        {:ok, String.trim(args["space_id"]), nil}

      is_binary(args["space_name"]) and String.trim(args["space_name"]) != "" ->
        name = String.trim(args["space_name"])

        case HomeSpaces.find_by_name(workspace_id, name) do
          {:ok, space} ->
            {:ok, space["id"], nil}

          {:error, :not_found} ->
            with {:ok, space} <- HomeSpaces.create(workspace_id, %{"name" => name}) do
              {:ok, space["id"], space}
            end

          error ->
            error
        end

      true ->
        with {:ok, default_space} <- HomeSpaces.get_default(workspace_id) do
          {:ok, default_space["id"], nil}
        end
    end
  end

  defp infer_kind(args) do
    case args["kind"] do
      k when k in ~w(builtin loop_ui schedule_ui custom_ui) ->
        k

      _ ->
        cond do
          is_binary(args["loop_id"]) and args["loop_id"] != "" -> "loop_ui"
          is_binary(args["schedule_id"]) and args["schedule_id"] != "" -> "schedule_ui"
          is_binary(args["builtin_type"]) and args["builtin_type"] != "" -> "builtin"
          true -> "custom_ui"
        end
    end
  end

  defp theme_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "mode" => %{"type" => "string", "enum" => ["auto", "light", "dark"]},
        "points" => %{
          "type" => "array",
          "maxItems" => 3,
          "items" => %{
            "type" => "object",
            "required" => ["x", "y"],
            "properties" => %{
              "x" => %{"type" => "number"},
              "y" => %{"type" => "number"}
            }
          }
        },
        "intensity" => %{"type" => "number"},
        "grain" => %{"type" => "number"},
        "preset" => %{"type" => "string"}
      }
    }
  end

  defp encode_error({:invalid_field, field, message}) do
    Jason.encode!(%{"error" => "invalid_field", "field" => field, "reason" => message})
  end

  defp encode_error(reason) do
    Jason.encode!(%{"error" => to_string(reason)})
  end
end
