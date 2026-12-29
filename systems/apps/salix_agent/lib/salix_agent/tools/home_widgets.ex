defmodule SalixAgent.Tools.HomeWidgets do
  @moduledoc """
  Router and Worker tools for Comma Home Spaces and Home Widgets.

  Router chat has full management authority over all HomeSpaces and HomeWidgets
  in the workspace (list, create, update, reorder, delete non-default spaces;
  list, pin, update, move, resize, remove, and read persistent records of widgets).
  Deleting a non-default HomeSpace moves its widgets to the default HomeSpace.
  Workers have read access plus `home.widget.pin`.
  """

  alias SalixAgent.AgentWorkspace
  alias SalixStore.{ActingPerson, Blob, HomeSpaces, HomeWidgets}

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
       "Update an existing HomeWidget's ui_ref, title, icon, phase, size, space_id (move across spaces), sort_order, col, loop_id, schedule_id, owns_source, or state_json. Supports base_view_rev for conflict-free content updates.",
       &__MODULE__.widget_update/2, wait, roles: ["router", "worker"], safety: "write"},
      {"home.widget.remove",
       "Remove a HomeWidget from Home. Atomically pauses any widget-owned Loop/Schedule (with a 10-minute Undo grace before final cleanup) while leaving shared Loops/Schedules active and reporting shared_loop_still_active.",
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
        "widget_id" => %{
          "type" => "string",
          "description" =>
            "Optional existing working placeholder HomeWidget ID to fill in place (atomically writes ui_ref/title and transitions phase to \"pinned\" while preserving locked space_id and grid placement)."
        },
        "target_widget_id" => %{
          "type" => "string",
          "description" =>
            "Alias for widget_id: existing working placeholder HomeWidget ID to fill in place."
        },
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
        "owns_source" => %{
          "type" => "boolean",
          "description" =>
            "Assert true when the bound Loop/Schedule was created with target_widget_id exclusively for this widget (verified against server-stamped owned_by_widget_id so deleting the widget pauses and reaps the source)."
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
        "loop_id" => %{
          "type" => "string",
          "description" =>
            "Bind or update a Loop ID on this widget for automatic in-place refresh."
        },
        "schedule_id" => %{
          "type" => "string",
          "description" =>
            "Bind or update a Schedule ID on this widget for automatic in-place refresh."
        },
        "owns_source" => %{
          "type" => "boolean",
          "description" =>
            "Assert true when the bound Loop/Schedule is owned exclusively by this widget (verified against server-stamped owned_by_widget_id)."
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

    with :ok <- ensure_allowed(ctx, "home.widget.pin"),
         {:ok, workspace_id} <- workspace_id(ctx) do
      origin = ActingPerson.origin!(ctx) || %{}
      source_message_id = ActingPerson.source_message_id(ctx)
      source_conversation_id = origin["conversation_id"]
      vfs_payload = resolve_vfs_ui_payload(ctx, args["ui_ref"])
      widget_id = resolve_pin_target_widget_id(workspace_id, args, ctx)

      pin_result =
        if is_binary(widget_id) do
          effective_payload = maybe_default_bound_ui_payload(vfs_payload, args)

          fill_attrs =
            args
            |> Map.take(~w(title icon phase ui_ref loop_id schedule_id owns_source state_json))
            |> Map.merge(%{
              "require_known_ui_ref" => true,
              "source_conversation_id" => source_conversation_id,
              "source_message_id" => source_message_id
            })
            |> maybe_put_ui_payload(effective_payload)

          case HomeWidgets.pin_working_placeholder(workspace_id, widget_id, fill_attrs) do
            {:ok, widget} ->
              {:ok, widget, nil}

            {:error, reason} ->
              {:error, reason}
          end
        else
          create_new_pinned_widget(
            workspace_id,
            args,
            vfs_payload,
            source_conversation_id,
            source_message_id,
            ctx
          )
        end

      case pin_result do
        {:ok, widget, created_space} ->
          result =
            %{"widget" => Map.delete(widget, "ui_payload")}
            |> then(fn map ->
              if created_space, do: Map.put(map, "created_space", created_space), else: map
            end)

          Jason.encode!(result)

        {:error, reason} ->
          encode_error(reason)
      end
    else
      {:error, reason} -> encode_error(reason)
    end
  end

  defp create_new_pinned_widget(
         workspace_id,
         args,
         vfs_payload,
         source_conversation_id,
         source_message_id,
         ctx
       ) do
    with {:ok, space_id, created_space} <- resolve_or_create_space(workspace_id, args, ctx),
         effective_payload <- maybe_default_bound_ui_payload(vfs_payload, args),
         kind <- infer_kind(args, effective_payload),
         attrs <-
           args
           |> Map.take(
             ~w(size title icon phase ui_ref loop_id schedule_id owns_source builtin_type state_json)
           )
           |> Map.merge(%{
             "space_id" => space_id,
             "kind" => kind,
             "placement_owner" => "agent",
             "source_conversation_id" => source_conversation_id,
             "source_message_id" => source_message_id
           })
           |> maybe_put_ui_payload(effective_payload),
         {:ok, widget} <- HomeWidgets.create(workspace_id, attrs) do
      {:ok, widget, created_space}
    end
  end

  defp maybe_default_bound_ui_payload(nil, args) when is_map(args) do
    has_loop? = not is_nil(present_string(args["loop_id"]))
    has_schedule? = not is_nil(present_string(args["schedule_id"]))

    if is_nil(present_string(args["ui_ref"])) and (has_loop? or has_schedule?) do
      is_schedule? = has_schedule? and not has_loop?

      title =
        present_string(args["title"]) ||
          if(is_schedule?, do: "Scheduled Summary", else: "Loop Monitor")

      {status_label, subtitle, icon} =
        if is_schedule? do
          {"Scheduled", "Waiting for the next scheduled run to populate live data.", "calendar"}
        else
          {"Monitoring", "Waiting for the next loop run to populate live data.", "bell"}
        end

      view = %{
        "type" => "surface",
        "title" => title,
        "subtitle" => subtitle,
        "icon" => icon,
        "status" => "active",
        "children" => [
          %{
            "type" => "badge",
            "label" => status_label,
            "status" => "active",
            "tone" => "info"
          },
          %{
            "type" => "text",
            "role" => "caption",
            "muted" => true,
            "text" => subtitle,
            "when" => "$size!=regular"
          }
        ]
      }

      %{
        "version" => 5,
        "view" => view,
        "state" => %{},
        "summary" => "#{title} — #{status_label}: #{subtitle}"
      }
    else
      nil
    end
  end

  defp maybe_default_bound_ui_payload(payload, _args), do: payload

  @target_widget_id_marker_re ~r/\btarget_widget_id\s*:\s*(hwg_[A-Za-z0-9_-]{16,36})(?![A-Za-z0-9_-])/i
  @widget_id_re ~r/^hwg_[A-Za-z0-9_-]{16,36}$/

  @doc false
  @spec resolve_implicit_target_widget_id(map() | nil, map() | nil) :: String.t() | nil
  def resolve_implicit_target_widget_id(args, ctx) do
    explicit_target_widget_id(args) || implicit_target_widget_id_from_ctx(ctx)
  end

  @doc false
  @spec resolve_pin_target_widget_id(String.t(), map() | nil, map() | nil) :: String.t() | nil
  def resolve_pin_target_widget_id(workspace_id, args, ctx) do
    case explicit_target_widget_id(args) do
      id when is_binary(id) ->
        id

      nil ->
        case implicit_target_widget_id_from_ctx(ctx) do
          id when is_binary(id) ->
            case HomeWidgets.get(workspace_id, id) do
              {:ok, %{"phase" => phase, "kind" => kind}}
              when phase in ["working", "pinned"] and kind != "builtin" ->
                id

              _ ->
                nil
            end

          nil ->
            nil
        end
    end
  end

  defp explicit_target_widget_id(args) when is_map(args) do
    present_string(
      Map.get(args, "widget_id") || Map.get(args, :widget_id) ||
        Map.get(args, "target_widget_id") || Map.get(args, :target_widget_id)
    )
  end

  defp explicit_target_widget_id(_args), do: nil

  defp implicit_target_widget_id_from_ctx(ctx) when is_map(ctx) do
    direct =
      valid_widget_id(
        Map.get(ctx, :target_widget_id) || Map.get(ctx, "target_widget_id") ||
          Map.get(ctx, :widget_id) || Map.get(ctx, "widget_id")
      )

    direct ||
      target_widget_id_from_origin(ActingPerson.origin(ctx)) ||
      target_widget_id_from_origin(Map.get(ctx, :origin) || Map.get(ctx, "origin")) ||
      target_widget_id_from_texts(
        List.wrap(Map.get(ctx, :attached_texts) || Map.get(ctx, "attached_texts")) ++
          [
            Map.get(ctx, :user_message) || Map.get(ctx, "user_message"),
            Map.get(ctx, :input_text) || Map.get(ctx, "input_text"),
            Map.get(ctx, :turn_text) || Map.get(ctx, "turn_text")
          ]
      ) ||
      unique_target_widget_id_from_trusted_origins(ctx)
  end

  defp implicit_target_widget_id_from_ctx(_ctx), do: nil

  defp target_widget_id_from_origin(origin) when is_map(origin) do
    valid_widget_id(origin["target_widget_id"] || origin["widget_id"] || origin["home_widget_id"]) ||
      target_widget_id_from_texts(
        List.wrap(origin["attached_texts"]) ++
          [origin["command"], origin["text"], origin["message_text"]]
      )
  end

  defp target_widget_id_from_origin(_origin), do: nil

  defp unique_target_widget_id_from_trusted_origins(ctx) when is_map(ctx) do
    raw = Map.get(ctx, :trusted_origins) || Map.get(ctx, "trusted_origins") || []
    origins = if is_map(raw), do: Map.values(raw), else: List.wrap(raw)

    ids =
      origins
      |> Enum.map(&target_widget_id_from_origin/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    case ids do
      [single] -> single
      _ -> nil
    end
  end

  defp target_widget_id_from_texts(texts) when is_list(texts) do
    Enum.find_value(texts, fn
      text when is_binary(text) ->
        case Regex.run(@target_widget_id_marker_re, text, capture: :all_but_first) do
          [id] -> valid_widget_id(id)
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp valid_widget_id(val) when is_binary(val) do
    trimmed = String.trim(val)
    if Regex.match?(@widget_id_re, trimmed), do: trimmed, else: nil
  end

  defp valid_widget_id(_), do: nil

  def widget_update(args, ctx) do
    args = args || %{}
    widget_id = Map.get(args, "widget_id")

    with :ok <- ensure_allowed(ctx, "home.widget.update"),
         {:ok, workspace_id} <- workspace_id(ctx),
         :ok <- ensure_worker_update_scope(workspace_id, widget_id, ctx),
         vfs_payload <- resolve_vfs_ui_payload(ctx, args["ui_ref"]),
         patch <-
           args
           |> Map.take(
             ~w(title icon phase size space_id sort_order col ui_ref loop_id schedule_id owns_source state_json base_view_rev expected_revision)
           )
           |> Map.put("require_known_ui_ref", true)
           |> maybe_put_ui_payload(vfs_payload),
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
         {:ok, meta} <- HomeWidgets.delete_with_meta(workspace_id, widget_id) do
      payload =
        %{"removed" => true, "widget_id" => widget_id}
        |> then(fn map ->
          if meta["shared_loop_still_active"] == true do
            map
            |> Map.put("shared_loop_still_active", true)
            |> Map.put("loop_id", meta["loop_id"])
          else
            map
          end
        end)
        |> then(fn map ->
          if meta["shared_schedule_still_active"] == true do
            map
            |> Map.put("shared_schedule_still_active", true)
            |> Map.put("schedule_id", meta["schedule_id"])
          else
            map
          end
        end)
        |> then(fn map ->
          if is_binary(meta["paused_loop_id"]),
            do: Map.put(map, "paused_loop_id", meta["paused_loop_id"]),
            else: map
        end)
        |> then(fn map ->
          if is_binary(meta["paused_schedule_id"]),
            do: Map.put(map, "paused_schedule_id", meta["paused_schedule_id"]),
            else: map
        end)

      Jason.encode!(payload)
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

  defp ensure_worker_update_scope(workspace_id, widget_id, ctx) do
    if Map.get(ctx, :role) == "worker" or Map.get(ctx, "role") == "worker" do
      implicit_target = implicit_target_widget_id_from_ctx(ctx)
      origin = ActingPerson.origin(ctx) || %{}

      worker_task_conv_id =
        present_string(
          Map.get(ctx, :task_conversation_id) || Map.get(ctx, "task_conversation_id") ||
            origin["conversation_id"]
        )

      cond do
        is_binary(implicit_target) and implicit_target == widget_id ->
          :ok

        is_binary(worker_task_conv_id) ->
          case HomeWidgets.get(workspace_id, widget_id) do
            {:ok, %{"source_conversation_id" => ^worker_task_conv_id}} -> :ok
            {:error, :not_found} -> {:error, :not_found}
            _ -> {:error, :forbidden}
          end

        true ->
          {:error, :forbidden}
      end
    else
      :ok
    end
  end

  defp ensure_allowed(ctx, tool_name) do
    if SalixAgent.GuestPolicy.allowed_tool?(ctx, tool_name) and
         SalixAgent.HomeSpaces.allowed_tool?(ctx, tool_name) do
      :ok
    else
      {:error, :forbidden}
    end
  end

  # Primary tenant-scoped UI payload resolution via the calling agent's own VFS CAS
  # manifest (`/.salix/ui/*.json`). Only blobs referenced in this agent's VFS are
  # eligible, preserving strict tenant isolation; falls back to `home_ui_views`
  # inside `HomeWidgets` when not present in the local agent's VFS (e.g. Worker -> Router).
  defp resolve_vfs_ui_payload(ctx, ui_ref) when is_map(ctx) and is_binary(ui_ref) do
    trimmed_ref = String.trim(ui_ref)
    agent_id = present_string(Map.get(ctx, :agent_id) || Map.get(ctx, "agent_id"))

    if trimmed_ref != "" and is_binary(agent_id) do
      with {:ok, %AgentWorkspace.State{vfs: vfs}} <- AgentWorkspace.read_state(agent_id),
           %{"ref" => ref} <- find_vfs_ui_entry(vfs, trimmed_ref),
           {:ok, body} <- Blob.get(agent_id, ref),
           {:ok, %{"view" => %{} = _} = payload} <- Jason.decode(body) do
        payload
      else
        _ -> nil
      end
    else
      nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp resolve_vfs_ui_payload(_ctx, _ui_ref), do: nil

  defp find_vfs_ui_entry(vfs, ui_ref) when is_map(vfs) do
    Enum.find_value(vfs, fn
      {"/.salix/ui/" <> _rest, %{"ref" => %{"uuid" => ^ui_ref}} = entry} -> entry
      _ -> nil
    end)
  end

  defp find_vfs_ui_entry(_vfs, _ui_ref), do: nil

  defp maybe_put_ui_payload(map, %{} = payload), do: Map.put(map, "ui_payload", payload)
  defp maybe_put_ui_payload(map, _), do: map

  defp present_string(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp present_string(_), do: nil

  defp workspace_id(ctx) when is_map(ctx) do
    case Map.get(ctx, :group_id) || Map.get(ctx, "group_id") do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, :missing_workspace_scope}
    end
  end

  defp workspace_id(_), do: {:error, :missing_workspace_scope}

  defp resolve_or_create_space(workspace_id, args, ctx) do
    explicit_space_id = present_string(args["space_id"])
    explicit_space_name = present_string(args["space_name"])
    fallback_space_id = implicit_marker_from_ctx(ctx, ~r/>\s*target_space_id:\s*([^\r\n]+)/i)
    fallback_space_name = implicit_marker_from_ctx(ctx, ~r/>\s*target_space_name:\s*([^\r\n]+)/i)

    cond do
      is_binary(explicit_space_id) ->
        {:ok, explicit_space_id, nil}

      is_binary(explicit_space_name) ->
        find_or_create_space_by_name(workspace_id, explicit_space_name)

      is_binary(fallback_space_id) ->
        case HomeSpaces.get(workspace_id, fallback_space_id) do
          {:ok, space} ->
            {:ok, space["id"], nil}

          _ ->
            if is_binary(fallback_space_name) do
              find_or_create_space_by_name(workspace_id, fallback_space_name)
            else
              with {:ok, default_space} <- HomeSpaces.get_default(workspace_id) do
                {:ok, default_space["id"], nil}
              end
            end
        end

      is_binary(fallback_space_name) ->
        find_or_create_space_by_name(workspace_id, fallback_space_name)

      true ->
        with {:ok, default_space} <- HomeSpaces.get_default(workspace_id) do
          {:ok, default_space["id"], nil}
        end
    end
  end

  defp find_or_create_space_by_name(workspace_id, name) do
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
  end

  defp implicit_marker_from_ctx(ctx, regex) when is_map(ctx) do
    texts =
      List.wrap(Map.get(ctx, :attached_texts) || Map.get(ctx, "attached_texts")) ++
        [
          Map.get(ctx, :user_message) || Map.get(ctx, "user_message"),
          Map.get(ctx, :input_text) || Map.get(ctx, "input_text"),
          Map.get(ctx, :turn_text) || Map.get(ctx, "turn_text")
        ]

    Enum.find_value(texts, fn
      text when is_binary(text) ->
        case Regex.run(regex, text, capture: :all_but_first) do
          [val] -> present_string(val)
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp implicit_marker_from_ctx(_ctx, _regex), do: nil

  defp infer_kind(args, effective_payload) do
    has_ui? = not is_nil(present_string(args["ui_ref"])) or is_map(effective_payload)

    case args["kind"] do
      "builtin" ->
        "builtin"

      _ when has_ui? ->
        "custom_ui"

      k when k in ~w(loop_ui schedule_ui custom_ui) ->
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
